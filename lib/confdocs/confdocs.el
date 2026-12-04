;;; confdocs.el --- Man-page completion and docs for config files -*- lexical-binding: t; -*-

;; Profile-driven completion/documentation for configuration files whose
;; documentation lives in a man page.
;;
;; A profile supplies the file regexp, man page, directive parser, and optional
;; grammar/section parsers.  The generic layer handles caching, CAPF, Corfu
;; documentation buffers, and Eldoc.
;;
;; Usage:
;;   (load-file "/path/to/confdocs.el")
;;   (corfu-mode 1)
;;   (corfu-popupinfo-mode 1)
;;   (eldoc-mode 1)
;;
;; Commands:
;;   M-x confdocs-status
;;   M-x confdocs-show-grammar
;;   M-x confdocs-reload

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url)
(require 'dom)

(defgroup confdocs nil
  "Man-page driven completion and documentation for config files."
  :group 'completion)

(defcustom confdocs-man-command "man"
  "Man executable."
  :type 'string
  :group 'confdocs)

(defvar confdocs--profiles nil
  "List of registered profile plists.")

(defvar confdocs--cache (make-hash-table :test #'equal)
  "Manifest cache: profile id -> parsed data.")

(defcustom confdocs-cache-directory
  (expand-file-name "confdocs-cache" user-emacs-directory)
  "Directory for downloaded documentation caches."
  :type 'directory
  :group 'confdocs)

;; Reloading the package must not keep cache entries created by an older
;; parser version (for example, before section parsing existed).
(setq confdocs--cache (make-hash-table :test #'equal))

(defconst confdocs--cache-format 12
  "Cache format version; bump when parser output changes.")

(defcustom confdocs-cache-remote-docs 'ask
  "Whether to cache remote man pages when no local page exists.
`ask' prompts after fetching, `always' caches silently, and `never'
uses the remote page without storing it."
  :type '(choice (const :tag "Ask" ask)
                 (const :tag "Always" always)
                 (const :tag "Never" never))
  :group 'confdocs)

(defvar-local confdocs--profile nil
  "Active profile plist in this buffer.")

(defvar-local confdocs--docs nil
  "Directive -> documentation alist.")

(defvar-local confdocs--doc-sources nil
  "Directive -> man page plist entry that documents it.")

(defvar-local confdocs-nfsconf-values nil
  "nfs.conf section -> list of recognized value names.")

(defvar-local confdocs-nfsconf-docs nil
  "nfs.conf section -> alist of value name -> documentation.")

(defvar-local confdocs-nfsconf-sources nil
  "nfs.conf section -> (NAME SECTION URL) source man page.")

(defvar-local confdocs-bind-docs nil
  "named.conf directive -> BIND 9 reference documentation.")

(defvar-local confdocs-bind-blocks nil
  "named.conf block name -> list of valid directives.")

(defvar-local confdocs-sssd-options nil
  "sssd.conf section -> list of valid parameter names.")

(defvar-local confdocs-sssd-docs nil
  "sssd.conf section -> alist of parameter name -> documentation.")

(defvar-local confdocs--grammar nil
  "Grammar production name -> production text.")

(defvar-local confdocs--sections nil
  "Section name -> normalized body.")

(defvar-local confdocs--loaded nil
  "Non-nil when this buffer's documentation is loaded.")

(defvar-local confdocs--enabled nil
  "Non-nil when confdocs is active in this buffer.")

(defvar-local confdocs--url-version "latest"
  "Documentation version selected for a URL profile.")

(defvar confdocs--eww-render-state nil
  "Dynamic state for the current EWW render wait.")

(defvar-local confdocs--remote-pending nil
  "Non-nil while a remote man page is being fetched.")

(defvar confdocs--man-directory nil
  "Remote directory used while invoking man through TRAMP.")

(defun confdocs--remote-prefix ()
  "Return the TRAMP prefix for the current buffer, or nil."
  (or (and buffer-file-name (file-remote-p buffer-file-name))
      (and default-directory (file-remote-p default-directory))))

(defun confdocs--remote-buffer-p ()
  "Return non-nil when the current buffer visits a TRAMP file."
  (and (confdocs--remote-prefix) t))

;;; Generic helpers ---------------------------------------------------------

(defun confdocs--profile-id (profile)
  "Return PROFILE's id."
  (plist-get profile :id))

(defun confdocs--profile-by-id (id)
  "Return the registered profile with ID."
  (cl-find id confdocs--profiles
           :key (lambda (p) (confdocs--profile-id p)) :test #'equal))

(defun confdocs--cache-key (profile)
  "Return the in-memory cache key for PROFILE in this buffer.
Remote hosts get separate keys so docs from different hosts cannot mix."
  (let ((id (confdocs--profile-id profile))
        (remote (confdocs--remote-prefix)))
    (if remote (concat id "@" remote) id)))

(defun confdocs--dropin-regexp (profile)
  "Return a drop-in regexp for PROFILE's NAME.conf.d/*.conf files."
  (let ((id (confdocs--profile-id profile)))
    (when (string-suffix-p ".conf" id)
      (concat "/" (regexp-quote id) "\\.d/[^/]+\\.conf\\'"))))

(defun confdocs-profile-for-file (file)
  "Return the first profile matching FILE, including .conf.d drop-ins."
  (when (and file (stringp file))
    (cl-find-if
     (lambda (p)
       (let ((re (plist-get p :match))
             (dropin (confdocs--dropin-regexp p)))
         (and re
              (or (string-match-p re file)
                  (and dropin (string-match-p dropin file))))))
     confdocs--profiles)))

(defun confdocs-dropin-directory (file)
  "Return the drop-in directory corresponding to config FILE, or nil."
  (when (and file (string-suffix-p ".conf" file))
    (let ((dir (expand-file-name (concat (file-name-nondirectory file) ".d")
                                 (file-name-directory file))))
      (when (file-directory-p dir) dir))))

(defun confdocs-dropin-files (file)
  "Return available .conf drop-ins for FILE."
  (when-let* ((dir (confdocs-dropin-directory file)))
    (directory-files dir t "\\.conf\\'")))

(defun confdocs-list-dropins ()
  "Show drop-in configuration files available for the current buffer."
  (interactive)
  (let* ((file (or buffer-file-name
                   (user-error "Buffer is not visiting a file")))
         (dir (confdocs-dropin-directory file))
         (files (confdocs-dropin-files file)))
    (if files
        (message "confdocs drop-ins in %s:\n%s"
                 dir (mapconcat #'identity files "\n"))
      (message "confdocs: no .d/*.conf drop-ins for %s" file))))

(defun confdocs-register (profile)
  "Register or replace PROFILE."
  (confdocs--ensure-cache)
  (setq confdocs--profiles
        (cons profile
              (cl-remove (confdocs--profile-id profile)
                         confdocs--profiles
                         :key (lambda (p) (confdocs--profile-id p))
                         :test #'equal)))
  profile)

(defun confdocs--clean (s)
  "Strip common overstrike formatting from S."
  (save-match-data
    (let ((overstrike (concat (string #x08) "\\(.\\)\\1")))
      (setq s (replace-regexp-in-string overstrike "\\1" s)))
    (setq s (replace-regexp-in-string "[[:space:]]+\\'" "" s))
    (setq s (replace-regexp-in-string "\\`[[:space:]]+" "" s))
    s))

(defun confdocs--format-body (lines)
  "Join LINES into paragraphs, preserving blank-line separation."
  (save-match-data
    (let* ((text (string-join lines "\n"))
           (paras (split-string text "\n[ \t]*\n+" t)))
      (mapconcat
       (lambda (p)
         (let ((p (string-trim (replace-regexp-in-string "[ \t\r\n]+" " " p))))
           (replace-regexp-in-string "[ \t]+\\([.,;:!?)]\\)" "\\1" p)))
       paras "\n\n"))))

(defun confdocs--directive-base-name (name)
  "Strip =N, +, or - suffix from directive NAME."
  (if (and (stringp name)
           (string-match "\\`\\([A-Za-z0-9_.-]+\\)\\(?:[=+].*\\)?\\'" name))
      (match-string 1 name)
    name))

(defun confdocs--normalize-docs (docs)
  "Normalize DOCS directive names and deduplicate them."
  (let (out)
    (dolist (pair docs)
      (let ((name (confdocs--directive-base-name (car pair))))
        (unless (or (not (stringp name))
                    (string-empty-p name)
                    (assoc name out))
          (push (cons name (cdr pair)) out))))
    (nreverse out)))

(defun confdocs--man-page-text (page)
  "Return formatted man text for PAGE, or nil.
When `confdocs--man-directory` is remote, run man on that host."
  (with-temp-buffer
    (let ((default-directory (or confdocs--man-directory default-directory))
          (process-environment
           (cons "LC_ALL=C" (cons "LANG=C" process-environment)))
          (coding-system-for-read 'utf-8))
      (let ((status (process-file confdocs-man-command nil t nil
                                  "-P" "cat"
                                  (format "%s" (nth 1 page))
                                  (nth 0 page))))
        (when (and (integerp status) (zerop status))
          (buffer-string))))))

(defun confdocs--man-text (profile)
  "Return formatted man text for PROFILE, or nil."
  (let ((pages (or (plist-get profile :man-pages)
                   (and (plist-get profile :man) (list (plist-get profile :man))))))
    (when pages
      (let ((parts (delq nil (mapcar #'confdocs--man-page-text pages))))
        (and parts (string-join parts "\n\n"))))))


(defun confdocs--parse-man-pages (profile)
  "Parse PROFILE's :man-pages separately.
Return (DOCS . SOURCES), where SOURCES maps each directive name to the
man page entry that documented it."
  (let ((parser (plist-get profile :directive-parser))
        docs sources)
    (when parser
      (dolist (page (plist-get profile :man-pages))
        (let ((text (if (plist-get profile :man-source)
                        (confdocs--man-source-text page)
                      (confdocs--man-page-text page))))
          (when text
            (dolist (pair (confdocs--normalize-docs (funcall parser text)))
              (unless (assoc (car pair) docs)
                (push pair docs)
                (push (cons (car pair) page) sources)))))))
    (cons (nreverse docs) (nreverse sources))))

(defun confdocs--cache-fresh-p (entry)
  "Return non-nil if cache ENTRY is fresh."
  (and entry
       (plist-get entry :time)
       (< (float-time (time-since (plist-get entry :time))) 300)))

(defun confdocs--ensure-cache ()
  "Make sure the cache is a hash table, even after reloading old versions."
  (unless (hash-table-p confdocs--cache)
    (setq confdocs--cache (make-hash-table :test #'equal))))

(defun confdocs--load-data (profile &optional force)
  "Load and parse PROFILE's man page, using the cache unless FORCE."
  (confdocs--ensure-cache)
  (let ((confdocs--man-directory
         (and (confdocs--remote-buffer-p)
              (or (and default-directory
                       (file-remote-p default-directory)
                       default-directory)
                  (and buffer-file-name
                       (file-name-directory buffer-file-name))))))
    (let* ((cache-key (confdocs--cache-key profile))
           (entry (gethash cache-key confdocs--cache)))
    (unless (and (not force) (confdocs--cache-fresh-p entry))
      (if (and (plist-get profile :man-pages)
               (plist-get profile :directive-parser))
          (let* ((parsed (confdocs--parse-man-pages profile))
                 (docs (car parsed))
                 (sources (cdr parsed))
                 (full (when (or (plist-get profile :grammar-parser)
                                 (plist-get profile :section-parser))
                         (confdocs--man-text profile))))
            (when (or docs sources)
              (setq entry
                    (list :time (current-time)
                          :docs docs
                          :sources sources
                          :grammar (when-let* ((fn (plist-get profile :grammar-parser)))
                                     (funcall fn full))
                          :sections (when-let* ((fn (plist-get profile :section-parser)))
                                      (funcall fn full))))))
        (let* ((page (or (car (plist-get profile :man-pages))
                         (plist-get profile :man)))
               (text (if (and (plist-get profile :man-source) page)
                         (confdocs--man-source-text page)
                       (confdocs--man-text profile))))
          (if text
              (setq entry
                    (list :time (current-time)
                          :docs (confdocs--normalize-docs
                               (funcall (plist-get profile :directive-parser) text))
                          :grammar (when-let* ((fn (plist-get profile :grammar-parser)))
                                     (funcall fn text))
                          :sections (when-let* ((fn (plist-get profile :section-parser)))
                                      (funcall fn text))))
            (when (plist-get profile :remote-man)
              (let ((remote (confdocs--remote-cache-load profile)))
                (if remote
                    (setq entry (list :time (current-time) :docs remote))
                  (confdocs--remote-man-start profile)))))))
      (when (and entry (plist-get profile :fallback-parser)
                 (null (plist-get entry :docs))
                 (plist-get profile :man))
        (let ((formatted (confdocs--man-text profile)))
          (when formatted
            (plist-put entry :docs
                       (funcall (plist-get profile :fallback-parser) formatted)))))
      (when entry (puthash cache-key entry confdocs--cache)))
      entry)))

(defun confdocs--ensure-loaded (&optional force)
  "Ensure the active profile is parsed into this buffer."
  (when confdocs--profile
    (if (plist-get confdocs--profile :url-fetcher)
        (confdocs--ensure-url-loaded)
      (let ((entry (confdocs--load-data confdocs--profile force)))
        (setq confdocs--docs (plist-get entry :docs)
              confdocs--doc-sources (plist-get entry :sources)
              confdocs--grammar (plist-get entry :grammar)
              confdocs--sections (plist-get entry :sections)
              confdocs--loaded t))))
  confdocs--loaded)

(defun confdocs-enable (profile)
  "Enable confdocs with PROFILE in the current buffer."
  (unless (derived-mode-p 'conf-mode)
    (conf-mode))
  ;; Drop hooks left by earlier package versions; otherwise two CAPFs can
  ;; provide documentation for the same candidate.
  (dolist (f '(confdocs-capf sshd-confdocs-capf sudoers-docs-capf))
    (remove-hook 'completion-at-point-functions f t))
  (dolist (f '(confdocs-eldoc sshd-confdocs-eldoc sudoers-docs-eldoc))
    (remove-hook 'eldoc-documentation-functions f t))
  ;; Clear a stale :company-doc-buffer inherited from the pre-refactor
  ;; package; otherwise Corfu can show the same docs twice.
  (setq-local completion-extra-properties nil)
  (setq-local confdocs--profile profile
              confdocs--enabled t
              confdocs--doc-sources nil
              confdocs-nfsconf-values nil
              confdocs-nfsconf-docs nil
              confdocs-nfsconf-sources nil
              confdocs-bind-docs nil
              confdocs-bind-blocks nil
              confdocs-sssd-options nil
              confdocs-sssd-docs nil
              confdocs--loaded nil)
  (confdocs--ensure-loaded t)
  (add-hook 'completion-at-point-functions #'confdocs-capf nil t)
  (add-hook 'eldoc-documentation-functions #'confdocs-eldoc nil t))

;;; Documentation access ----------------------------------------------------

(defun confdocs--direct-doc (key)
  "Return direct documentation for KEY, allowing =/+/- suffixes."
  (when (and key (stringp key))
    (or (cdr (assoc key confdocs--docs))
        (cdr (assoc (concat key "=") confdocs--docs))
        (cdr (assoc (concat key "+") confdocs--docs))
        (cdr (assoc key confdocs--grammar)))))

(defun confdocs--doc (key)
  "Return full documentation for KEY using the active profile."
  (when (and key (stringp key))
    (let ((fn (plist-get confdocs--profile :doc-function)))
      (if fn
          (funcall fn key)
        (or (confdocs--direct-doc key)
            "No documentation found.")))))

(defun confdocs--doc-missing-p (doc)
  "Return non-nil when DOC is empty or the no-documentation placeholder."
  (or (not (stringp doc))
      (string-empty-p (string-trim doc))
      (string= (string-trim doc) "No documentation found.")))

(defun confdocs--short-doc (key)
  "Return documentation for KEY, preserving all paragraphs."
  (when (and key (stringp key))
    (let ((fn (plist-get confdocs--profile :short-doc-function)))
      (if fn
          (funcall fn key)
        (confdocs--doc key)))))

(defun confdocs--doc-source (key)
  "Return the source man page for KEY, or nil."
  (when (and key (stringp key))
    (let ((fn (plist-get confdocs--profile :doc-source-function)))
      (or (and fn (funcall fn key))
          (and-let* ((base (confdocs--directive-base-name key))
                     (sources confdocs--doc-sources))
            (cdr (assoc base sources)))))))

(defun confdocs--doc-buffer (key)
  "Return a documentation buffer for KEY."
  (let ((doc (confdocs--doc key))
        (source (confdocs--doc-source key))
        (buf (get-buffer-create (format "*confdocs: %s*" key))))
    (with-current-buffer buf
      (let ((inhibit-read-only t)
            (doc (or doc "No documentation found.")))
        (erase-buffer)
        ;; The candidate key is shown separately.  Drop a duplicated
        ;; "directive argument" signature line from the body.
        (when (string-match
               (concat "\\`" (regexp-quote key) "[[:space:]]+[^\n]*\n")
               doc)
          (setq doc (substring doc (match-end 0))))
        (insert (propertize key 'face 'bold))
        (when source
          (insert "  ")
          (insert-text-button
           (format "%s%s" (nth 0 source)
                   (if (nth 1 source) (format "(%s)" (nth 1 source)) ""))
           'follow-link t
           'help-echo "Open man page"
           'action (lambda (_button)
                     (if (nth 2 source)
                         (progn
                           (require 'eww)
                           (eww-browse-url (nth 2 source)))
                       (man (format "%s(%s)"
                                    (nth 0 source) (nth 1 source)))))))
        (insert "\n\n")
        (insert (string-trim-left doc) "\n")
        (goto-char (point-min))
        (setq buffer-read-only t)))
    buf))

;;; Remote man-page fallback ------------------------------------------------

(defun confdocs--remote-cache-file (profile)
  "Return the disk cache file for PROFILE's remote man page."
  (expand-file-name (concat (confdocs--profile-id profile) ".remote-man.v"
                    (number-to-string confdocs--cache-format) ".el")
                    confdocs-cache-directory))

(defun confdocs--remote-cache-load (profile)
  "Load cached remote-man docs for PROFILE, or nil."
  (let ((file (confdocs--remote-cache-file profile)))
    (when (file-readable-p file)
      (condition-case nil
          (with-temp-buffer
            (insert-file-contents file)
            (confdocs--normalize-docs (read (current-buffer))))
        (error nil)))))

(defun confdocs--remote-cache-save (profile docs)
  "Save remote-man DOCS for PROFILE."
  (condition-case nil
      (progn
        (make-directory confdocs-cache-directory t)
        (with-temp-file (confdocs--remote-cache-file profile)
          (prin1 docs (current-buffer))))
    (error nil)))

(defun confdocs--html-pre-text (html)
  "Extract the first <pre> block from HTML, preserving line structure."
  (with-temp-buffer
    (insert (or html ""))
    (goto-char (point-min))
    (when (re-search-forward "<pre[^>]*>" nil t)
      (let ((start (point)))
        (when (re-search-forward "</pre>" nil t)
          (let ((s (buffer-substring-no-properties start (match-beginning 0))))
            (setq s (replace-regexp-in-string "<[^>]+>" "" s))
            (setq s (replace-regexp-in-string "&nbsp;" " " s))
            (setq s (replace-regexp-in-string "&amp;" "&" s))
            (setq s (replace-regexp-in-string "&lt;" "<" s))
            (setq s (replace-regexp-in-string "&gt;" ">" s))
            (setq s (replace-regexp-in-string "&quot;" "\"" s))
            s))))))

(defun confdocs--remote-man-parse-defs (html)
  "Parse definition-style remote man HTML."
  (with-temp-buffer
    (insert (or html ""))
    (goto-char (point-min))
    (let (out)
      (while (re-search-forward "<p[^>]*>[[:space:]]*<b>\\([^<]+\\)</b>" nil t)
        (let* ((raw (match-string 1))
               (name (confdocs--html-text raw))
               (start (point))
               (next (save-excursion
                       (if (re-search-forward
                            "<p[^>]*>[[:space:]]*<b>[^<]+</b>\\|<h2[^>]*>" nil t)
                           (match-beginning 0)
                         (point-max))))
               (doc (confdocs--html-text
                     (buffer-substring-no-properties start next))))
          (when (and name (not (string-empty-p name))
                     doc (not (string-empty-p doc))
                     (not (assoc name out)))
            (push (cons name doc) out))
          (goto-char next)))
      ;; linux.die.net sometimes uses <dt><b>option</b><dd>body</dd>.
      (goto-char (point-min))
      (while (re-search-forward "<dt[^>]*>[[:space:]]*<b>\\([^<]+\\)</b>" nil t)
        (let* ((name (confdocs--html-text (match-string 1)))
               (start (point))
               (next (save-excursion
                       (if (re-search-forward "<dt[^>]*>\\|</dl>" nil t)
                           (match-beginning 0)
                         (point-max))))
               (doc (confdocs--html-text
                     (buffer-substring-no-properties start next))))
          (when (and name (not (string-empty-p name))
                     doc (not (string-empty-p doc))
                     (not (assoc name out)))
            (push (cons name doc) out))
          (goto-char next)))
      (nreverse out))))

(defun confdocs--remote-man-start (profile)
  "Fetch PROFILE's remote man page asynchronously."
  (when (and (plist-get profile :remote-man)
             (not confdocs--remote-pending))
    (setq-local confdocs--remote-pending t)
    (let* ((buffer (current-buffer))
           (remote-p (confdocs--remote-buffer-p))
           (url (plist-get profile :remote-man))
           (parser
            (or (plist-get profile :remote-man-parser)
                (cond
                 ((string-match-p "linux\\.die\\.net" url)
                  #'confdocs-remote-man-parse)
                 ((string-match-p "man7\\.org" url)
                  #'confdocs-man7-remote-parse)
                 (t #'confdocs-remote-man-parse)))))
      (message "confdocs: %s man page unavailable; fetching %s ..."
               (if remote-p "remote" "local")
               (confdocs--profile-id profile))
      (confdocs--fetch-url
       url
       (lambda (html err)
         (if err
             (message "confdocs: remote man fetch failed for %s: %s"
                      (confdocs--profile-id profile) err)
           (let ((docs (confdocs--normalize-docs (funcall parser html))))
             (when (or (eq confdocs-cache-remote-docs 'always)
                       (and (eq confdocs-cache-remote-docs 'ask)
                            (y-or-n-p
                             "Local man page unavailable. Cache remote documentation locally? ")))
               (confdocs--remote-cache-save profile docs))
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (setq-local confdocs--remote-pending nil)
                 (setq-local confdocs--docs docs)))
             (message "confdocs: loaded %d directives from remote man page for %s"
                      (length docs) (confdocs--profile-id profile)))))))))

;;; URL documentation ------------------------------------------------------

(defun confdocs--url-cache-file (profile version)
  "Return the disk cache file for PROFILE and VERSION."
  (expand-file-name
   (concat (confdocs--profile-id profile) "@" version ".v"
           (number-to-string confdocs--cache-format) ".el")
   confdocs-cache-directory))

(defun confdocs--url-cache-load (profile version)
  "Load cached URL data for PROFILE and VERSION, or nil.
Returns a plist with at least :docs; old cached alists are wrapped."
  (let ((file (confdocs--url-cache-file profile version)))
    (when (file-readable-p file)
      (condition-case nil
          (with-temp-buffer
            (insert-file-contents file)
            (let ((data (read (current-buffer))))
              (if (keywordp (car-safe data))
                  (plist-put data :docs
                             (confdocs--normalize-docs
                              (plist-get data :docs)))
                (list :docs (confdocs--normalize-docs data)))))
        (error nil)))))

(defun confdocs--url-cache-save (profile version payload)
  "Save URL PAYLOAD for PROFILE and VERSION to the disk cache."
  (condition-case nil
      (progn
        (make-directory confdocs-cache-directory t)
        (with-temp-file (confdocs--url-cache-file profile version)
          (prin1 payload (current-buffer))))
    (error nil)))

(defun confdocs--decode-html (text)
  "Return TEXT decoded as UTF-8 when it is still unibyte."
  (if (and (stringp text) (not (multibyte-string-p text)))
      (decode-coding-string text 'utf-8)
    text))

(defun confdocs--fetch-url (url callback)
  "Fetch URL asynchronously and call CALLBACK with (BODY . ERROR)."
  (url-retrieve
   url
   (lambda (status)
     (let ((buf (current-buffer)))
       (unwind-protect
           (if-let* ((err (plist-get status :error)))
               (funcall callback nil err)
             (goto-char (point-min))
             (if (re-search-forward "\r?\n\r?\n" nil t)
                 (funcall callback
                          (confdocs--decode-html
                           (buffer-substring-no-properties (point) (point-max)))
                          nil)
               (funcall callback nil "no HTTP body")))
         (kill-buffer buf))))
   nil t))

(defun confdocs--html-text (html)
  "Strip tags/entities from HTML, preserving paragraph breaks."
  (let ((s (confdocs--decode-html (or html ""))))
    (setq s (replace-regexp-in-string
             "<script\\b[^>]*>.*?</script>" "" s nil t))
    (setq s (replace-regexp-in-string
             "<style\\b[^>]*>.*?</style>" "" s nil t))
    (setq s (replace-regexp-in-string
             "</p>\\|</div>\\|</dd>\\|</li>\\|<br[^>]*>\\|</tr>" "\n\n" s nil t))
    (setq s (replace-regexp-in-string "<[^>]+>" "" s))
    (setq s (replace-regexp-in-string "&nbsp;" " " s))
    (setq s (replace-regexp-in-string "&amp;" "&" s))
    (setq s (replace-regexp-in-string "&lt;" "<" s))
    (setq s (replace-regexp-in-string "&gt;" ">" s))
    (setq s (replace-regexp-in-string "&quot;" "\"" s))
    (setq s (replace-regexp-in-string "&#39;\\|&apos;" "'" s))
    (setq s (replace-regexp-in-string "&ldquo;\\|&rdquo;\\|&lsquo;\\|&rsquo;" "" s))
    (setq s (replace-regexp-in-string "[“”‘’]" "" s))
    (string-trim (mapconcat
                  (lambda (p) (string-trim (replace-regexp-in-string "[ \t\r\n]+" " " p)))
                  (split-string s "[ \t\r]*\n[ \t\r]*\n[ \t\r\n]*" t)
                  "\n\n"))))


(defun confdocs--url-notify (profile docs version)
  "Notify that URL docs for PROFILE and VERSION are ready."
  (message "confdocs: downloaded %d directives for %s %s"
           (length docs) (confdocs--profile-id profile) version))

(defun confdocs--url-pick-version (profile)
  "Ask for the documentation version for PROFILE."
  (let* ((versions (plist-get profile :versions))
         (default (or (plist-get profile :default-version)
                      (and versions (caar versions))
                      "latest")))
    (if (not versions)
        "latest"
      (let ((choice (completing-read
                     (format "Documentation version for %s (default %s): "
                             (confdocs--profile-id profile) default)
                     (mapcar #'car versions) nil t nil nil default)))
        (or (car (assoc choice versions)) default)))))

(defun confdocs--url-start (profile callback)
  "Start asynchronous URL download for PROFILE; call CALLBACK with docs."
  (let ((fetcher (plist-get profile :url-fetcher)))
    (if fetcher
        (funcall fetcher profile callback)
      (funcall callback nil "No URL fetcher for this profile"))))

(defun confdocs--apply-url-payload (payload)
  "Install URL documentation PAYLOAD into the current buffer."
  (let ((docs (confdocs--normalize-docs (plist-get payload :docs)))
        (sections (plist-get payload :sections)))
    (setq-local confdocs--docs docs)
    (setq-local confdocs--doc-sources (plist-get payload :sources))
    (setq-local confdocs--sections sections)
    (setq-local confdocs-nfsconf-values sections)
    (setq-local confdocs-nfsconf-docs (plist-get payload :nfsconf-docs))
    (setq-local confdocs-nfsconf-sources (plist-get payload :nfsconf-sources))
    (setq-local confdocs-bind-docs (plist-get payload :bind-docs))
    (setq-local confdocs-bind-blocks (plist-get payload :bind-blocks))
    (setq-local confdocs-sssd-options (plist-get payload :sssd-options))
    (setq-local confdocs-sssd-docs (plist-get payload :sssd-docs))))

(defun confdocs--url-cached-version (profile)
  "Return a cached documentation version for PROFILE, or nil."
  (let* ((id (confdocs--profile-id profile))
         (prefix (concat id "@"))
         (suffix (concat ".v" (number-to-string confdocs--cache-format) ".el"))
         (versions nil))
    (when (file-directory-p confdocs-cache-directory)
      (dolist (file (directory-files confdocs-cache-directory))
        (when (and (string-prefix-p prefix file)
                   (string-suffix-p suffix file))
          (let ((version (substring file (length prefix)
                                    (- (length file) (length suffix)))))
            (unless (string-empty-p version)
              (push version versions))))))
    (let ((versions (delete-dups versions)))
      (or (and (member confdocs--url-version versions)
               confdocs--url-version)
          (and (member (plist-get profile :default-version) versions)
               (plist-get profile :default-version))
          (car (sort versions #'string>))))))

(defun confdocs--ensure-url-loaded (&optional force)
  "Load URL docs for the active profile.
Use an existing cache without prompting.  If no cache exists, ask
whether to download before asking which version to download."
  (when (and confdocs--profile
             (not confdocs--loaded)
             (plist-get confdocs--profile :url-fetcher))
    (setq-local confdocs--loaded t)
    (let* ((profile confdocs--profile)
           (cached-version (unless force
                             (confdocs--url-cached-version profile)))
           (cached (and cached-version
                        (confdocs--url-cache-load profile cached-version)))
           (buffer (current-buffer)))
      (if cached
          (progn
            (setq-local confdocs--url-version cached-version)
            (confdocs--apply-url-payload cached))
        (when (y-or-n-p
               (format "Download %s documentation? This may take a while. "
                       (confdocs--profile-id profile)))
          (let* ((version (confdocs--url-pick-version profile))
                 (effective (plist-put (copy-sequence profile) :url
                                       (or (cdr (assoc version
                                                       (plist-get profile :versions)))
                                           (plist-get profile :url)))))
            (setq-local confdocs--url-version version)
            (message "confdocs: downloading %s %s documentation asynchronously..."
                     (confdocs--profile-id profile) version)
            (confdocs--url-start
             effective
             (lambda (result err)
               (if err
                   (message "confdocs: download failed for %s: %s"
                            (confdocs--profile-id profile) err)
                 (let* ((payload (if (keywordp (car-safe result))
                                     result
                                   (list :docs result)))
                        (docs (confdocs--normalize-docs
                               (plist-get payload :docs))))
                   (plist-put payload :docs docs)
                   (confdocs--url-cache-save profile version payload)
                   (when (buffer-live-p buffer)
                     (with-current-buffer buffer
                       (confdocs--apply-url-payload payload)))
                   (confdocs--url-notify profile docs version)))))))))))

;;; Default key/context -----------------------------------------------------

(defconst confdocs--non-directive-words
  '("the" "this" "that" "these" "those" "if" "when" "while" "note" "see"
    "for" "a" "an" "it" "by" "in" "on" "at" "to" "as" "or" "and" "but"
    "with" "without" "example" "examples"
    "description" "synopsis" "name" "options" "files" "see also"
    "e.g." "i.e.")
  "Words that are prose, not configuration directive names.")

(defun confdocs--valid-directive-name-p (name)
  "Return non-nil if NAME looks like a directive, not prose."
  (and (stringp name)
       (not (string-empty-p name))
       (not (string-suffix-p "." name))
       (not (member (downcase name) confdocs--non-directive-words))
       (not (string-match-p "\\`[a-z]\\.g\\.\\'" name))))

(defun confdocs--default-key ()
  "Return first directive on the current line, ignoring a leading #.
Trailing =, +, or - suffixes are stripped from the name."
  (save-excursion
    (beginning-of-line)
    (when (looking-at "^[ \t]*#?[ \t]*\\([A-Za-z][A-Za-z0-9_.+-]*\\)")
      (replace-regexp-in-string "[=+]+\\'" ""
                                (match-string-no-properties 1)))))

(defun confdocs--default-context ()
  "Default CAPF context: complete a directive before =, +, or a value."
  (when (and confdocs--enabled
             (not (nth 4 (syntax-ppss))))
    (let ((pos (point)))
      (save-excursion
        (beginning-of-line)
        (skip-chars-forward " \t")
        (let ((start (point)))
          (when (looking-at "\\([A-Za-z][A-Za-z0-9_.+-]*\\)")
            (let ((end (match-end 0)))
              (when (and (>= pos start) (<= pos end))
                (list :beg start
                      :end pos
                      :candidates (mapcar #'car confdocs--docs))))))))))

(defconst confdocs-profile-sections
  '(("systemd-unit" "Unit" "Service" "Install" "Timer" "Socket" "Mount" "Automount" "Path" "Slice" "Scope")
    ("sssd.conf" "sssd" "nss" "pam" "sudo" "autofs" "ssh" "pac" "ifp" "secrets" "kcm" "session_recording")
    ("nfs.conf" "general" "exports" "exportd" "nfsd" "mountd" "statd"
     "lockd" "sm-notify" "gssd" "svcgssd" "exportfs" "nfsrahead")
    ("smb.conf" "global" "homes" "printers" "print$")
    ("journald.conf" "Journal")
    ("resolved.conf" "Resolve")
    ("logind.conf" "Login")
    ("timesyncd.conf" "Time")
    ("coredump.conf" "Coredump")
    ("oomd.conf" "OOM")
    ("idmapd.conf" "General" "Mapping" "Translation" "Static")
    ("NetworkManager.conf" "main" "logging" "connection" "device" "connectivity" "keyfile" "ifupdown")
    ("nmconnection" "connection" "ipv4" "ipv6" "wifi" "wifi-security" "ethernet" "802-1x" "vpn"))
  "Known section names for section-oriented profiles.")

(defun confdocs--profile-section-names ()
  "Return section names known for the active profile."
  (let* ((profile confdocs--profile)
         (id (and profile (confdocs--profile-id profile)))
         (names (append (mapcar #'car confdocs--sections)
                        (cdr (assoc id confdocs-profile-sections)))))
    (sort (delete-dups (copy-sequence names)) #'string<)))

(defun confdocs--section-header-context ()
  "Return CAPF context when completing a section header."
  (when (and confdocs--enabled
             (not (nth 4 (syntax-ppss))))
    (let ((pos (point)))
      (save-excursion
        (beginning-of-line)
        (skip-chars-forward " \t")
        (when (looking-at "\\[\\([A-Za-z0-9_.-]*\\)")
          (let ((beg (match-beginning 1))
                (end (match-end 1)))
            (when (and (>= pos beg) (<= pos end))
              (list :beg beg
                    :end pos
                    :candidates (confdocs--profile-section-names)))))))))

;;; CAPF / Eldoc ------------------------------------------------------------

(defun confdocs-capf ()
  "Completion-at-point using the active profile."
  (when confdocs--enabled
    (let* ((fn (plist-get confdocs--profile :capf-function))
           (ctx (or (confdocs--section-header-context)
                    (if fn (funcall fn) (confdocs--default-context)))))
      (when ctx
        (let* ((beg (plist-get ctx :beg))
               (end (plist-get ctx :end)))
          (when (and (integer-or-marker-p beg)
                     (integer-or-marker-p end)
                     (<= (point-min) beg)
                     (<= beg end)
                     (<= end (point-max)))
            (let* ((prefix (buffer-substring-no-properties beg end))
                   (candidates
                    (cl-remove-duplicates
                     (cl-remove-if-not
                      (lambda (c)
                        (and (stringp c)
                             (confdocs--valid-directive-name-p c)
                             (string-prefix-p prefix c t)))
                      (plist-get ctx :candidates))
                     :test #'equal)))
              (when candidates
                (list beg end candidates
                      :exclusive t
                      :company-doc-buffer
                      (lambda (candidate)
                        (confdocs--doc-buffer candidate)))))))))))

(defun confdocs-eldoc (_callback &rest _)
  "Eldoc documentation for the active profile."
  (when confdocs--enabled
    (condition-case nil
        (let* ((fn (or (plist-get confdocs--profile :key-function)
                       #'confdocs--default-key))
               (key (funcall fn)))
          (when (and key (stringp key))
            (let ((doc (confdocs--short-doc key)))
              ;; Don't put "No documentation found." in the echo area.
              (unless (confdocs--doc-missing-p doc)
                (if (string-match-p
                     (concat "\\`" (regexp-quote key)
                             "\\(?:[[:space:]]\\|$\\)")
                     doc)
                    doc
                  (format "%s: %s" key doc))))))
      (error nil))))

;;; SSH parser --------------------------------------------------------------

(defun confdocs-sshd-parse (text)
  "Parse sshd_config(5) TEXT into ((DIRECTIVE . DOC) ...)."
  (let ((lines (split-string text "\n"))
        (current nil)
        (body nil)
        (out nil))
    (cl-labels
        ((flush ()
           (when current
             (let ((doc (confdocs--clean
                         (confdocs--format-body (nreverse body)))))
               (when (and doc (not (string-empty-p doc)))
                 (push (cons current doc) out))))
           (setq current nil body nil)))
      (dolist (line lines)
        (cond
         ((string-match "^       \\([A-Z][A-Za-z0-9]*[a-z][A-Za-z0-9]*\\)[ \t]+[ \t]+\\(.+\\)$" line)
          (flush)
          (setq current (match-string 1 line))
          (push (match-string 2 line) body))
         ((string-match "^       \\([A-Z][A-Za-z0-9]*[a-z][A-Za-z0-9]*\\)[ \t]*$" line)
          (flush)
          (setq current (match-string 1 line)))
         ((and current (string-match "^               \\(.*\\)$" line))
          (push (match-string 1 line) body))
         ((and current (string-match "^[ \t]*$" line))
          (push "" body))
         ((and current (string-match "^       [A-Z][A-Z ]+[ \t]*$" line))
          (flush))
         ((and current (not (string-match "^[ \t]" line)))
          (flush))))
      (flush))
    (nreverse out)))

;;; Sudoers parsers ---------------------------------------------------------

(defun confdocs-sudoers-parse (text)
  "Parse sudoers(5) options from TEXT."
  (let ((lines (split-string text "\n"))
        (in-options nil)
        (current nil)
        (body nil)
        (out nil))
    (cl-labels
        ((flush ()
           (when current
             (let ((doc (confdocs--clean
                         (confdocs--format-body (nreverse body)))))
               (when (and doc (not (string-empty-p doc)))
                 (push (cons current doc) out))))
           (setq current nil body nil)))
      (dolist (line lines)
        (cond
         ((string-match "^SUDOERS OPTIONS[ \t]*$" line)
          (setq in-options t))
         ((and in-options (string-match "^[A-Z][A-Z ]+[ \t]*$" line))
          (flush) (setq in-options nil))
         ((and in-options
               (string-match "^       \\([a-z][a-z0-9_]*\\)[ \t]+[ \t]+\\(.+\\)$" line))
          (flush)
          (setq current (match-string 1 line))
          (push (match-string 2 line) body))
         ((and in-options
               (string-match "^       \\([a-z][a-z0-9_]*\\)[ \t]*$" line))
          (flush)
          (setq current (match-string 1 line)))
         ((and in-options current
               (string-match "^       [ \t]+\\(.*\\)$" line))
          (push (match-string 1 line) body))
         ((and in-options current (string-match "^[ \t]*$" line))
          (push "" body))
         ((and in-options current (string-match "^       [^ ]" line))
          (flush))))
      (flush))
    (nreverse out)))

(defun confdocs-sudoers-parse-grammar (text)
  "Extract sudoers EBNF productions from TEXT."
  (let ((lines (split-string text "\n"))
        (in-format nil)
        (current nil)
        (rhs nil)
        (out nil))
    (cl-labels
        ((flush ()
           (when current
             (push (cons current
                         (replace-regexp-in-string
                          "[[:space:]]+" " "
                          (concat current " ::= " (string-join (nreverse rhs) " "))))
                   out))
           (setq current nil rhs nil)))
      (dolist (line lines)
        (cond
         ((string-match "^SUDOERS FILE FORMAT[ \t]*$" line)
          (setq in-format t))
         ((and in-format (string-match "^SUDOERS OPTIONS[ \t]*$" line))
          (flush) (setq in-format nil))
         ((and in-format
               (string-match "^       \\([A-Za-z_][A-Za-z0-9_]*\\)[ \t]*::=\\(.*\\)$" line))
          (flush)
          (setq current (match-string 1 line))
          (push (match-string 2 line) rhs))
         ((and in-format current
               (string-match "^[ \t][ \t][ \t][ \t][ \t][ \t][ \t][ \t][ \t][ \t][ \t][ \t][ \t][ \t][ \t][ \t][ \t][ \t][ \t][ \t]+\\(.*\\)$" line))
          (push (match-string 1 line) rhs))
         ((and in-format current (string-match "^[ \t]*$" line))
          (flush))
         ((and in-format current (not (string-match "^[ \t]+" line)))
          (flush))))
      (flush))
    (nreverse out)))

(defun confdocs-sudoers-parse-sections (text)
  "Extract section bodies from sudoers TEXT."
  (let ((lines (split-string text "\n"))
        (current nil)
        (body nil)
        (out nil))
    (cl-labels
        ((flush ()
           (when current
             (push (cons current
                         (confdocs--format-body (nreverse body)))
                   out))
           (setq current nil body nil)))
      (dolist (line lines)
        (cond
         ((string-match "^[A-Z][A-Z ]+[ \t]*$" line)
          (flush))
         ((string-match "^   \\([A-Z][A-Za-z0-9 /_-]+\\)[ \t]*$" line)
          (flush)
          (setq current (match-string 1 line)))
         ((and current (string-match "^       \\(.*\\)$" line))
          (push (match-string 1 line) body))
         ((and current (string-match "^[ \t]*$" line))
          (push "" body))))
      (flush))
    (nreverse out)))

(defconst confdocs-sudoers-structural
  '("Defaults" "User_Alias" "Host_Alias" "Runas_Alias" "Cmnd_Alias" "Cmd_Alias"))

(defun confdocs-sudoers-defaults-bounds ()
  "Return (BEG . END) for a Defaults parameter at point, or nil."
  (save-excursion
    (beginning-of-line)
    (when (looking-at
           "^[ \t]*Defaults\\(?::[^ \t]+\\|@[^ \t]+\\|![^ \t]+\\|>[^ \t]+\\)?[ \t]+\\(.*,[ \t]*\\)?\\([a-z][a-z0-9_]*\\)?$")
      (cons (or (match-beginning 2) (point))
            (or (match-end 2) (point))))))

(defun confdocs-sudoers-capf ()
  "Grammar-aware CAPF context for sudoers."
  (let ((bounds (confdocs-sudoers-defaults-bounds))
        (structural nil))
    (unless bounds
      (save-excursion
        (beginning-of-line)
        (when (looking-at "^[ \t]*[A-Z][A-Za-z_]*$")
          (setq structural t))))
    (when (or bounds structural)
      (let ((beg (if bounds (car bounds)
                   (save-excursion
                     (beginning-of-line)
                     (skip-chars-forward " \t")
                     (point))))
            (end (if bounds (cdr bounds) (point))))
        (list :beg beg :end end
              :candidates (if bounds
                              (mapcar #'car confdocs--docs)
                            confdocs-sudoers-structural))))))

(defun confdocs-sudoers-key ()
  "Return the sudoers directive at point, ignoring a leading #."
  (save-excursion
    (beginning-of-line)
    (cond
     ((looking-at "^[ \t]*#?[ \t]*Defaults\\(?::[^ \t]+\\|@[^ \t]+\\|![^ \t]+\\|>[^ \t]+\\)?[ \t]+\\([a-z][a-z0-9_]*\\)")
      (match-string-no-properties 1))
     ((looking-at "^[ \t]*#?[ \t]*\\([A-Za-z][A-Za-z0-9_]*\\)")
      (match-string-no-properties 1)))))

(defun confdocs-sudoers-section-name (key)
  "Return the section documenting KEY."
  (cond
   ((member key '("User_Alias" "Runas_Alias" "Host_Alias" "Cmnd_Alias" "Cmd_Alias"))
    "Aliases")
   ((string= key "Defaults") "Defaults")))

(defun confdocs-sudoers-related (key)
  "Return grammar production names related to KEY."
  (cond
   ((member key '("User_Alias" "Runas_Alias" "Host_Alias" "Cmnd_Alias" "Cmd_Alias"))
    '("Alias" "User_Alias" "User_Alias_Spec" "Runas_Alias" "Runas_Alias_Spec"
      "Host_Alias" "Host_Alias_Spec" "Cmnd_Alias" "Cmnd_Alias_Spec"
      "NAME" "User_List" "Host_List" "Cmnd_List"))
   ((string= key "Defaults")
    '("Default_Entry" "Default_Type" "Parameter_List" "Parameter"))
   (t nil)))

(defconst confdocs-sudoers-manual
  '(("Defaults" . "Default_Entry ::= Default_Type Parameter_List. Defaults entries change sudoers defaults.")
    ("User_Alias" . "Define an alias for a list of users.")
    ("Host_Alias" . "Define an alias for a list of hosts.")
    ("Runas_Alias" . "Define an alias for a list of runas users.")
    ("Cmnd_Alias" . "Define an alias for a list of commands.")))

(defun confdocs-sudoers-doc (key)
  "Compose full sudoers documentation for KEY."
  (let* ((direct (confdocs--direct-doc key))
         (manual (cdr (assoc key confdocs-sudoers-manual)))
         (section-name (confdocs-sudoers-section-name key))
         (section (and section-name (cdr (assoc section-name confdocs--sections))))
         (related (mapcar (lambda (n) (cdr (assoc n confdocs--grammar)))
                          (confdocs-sudoers-related key)))
         (parts (delq nil (list direct manual
                                (and section (concat "Section " section-name ":\n" section))
                                (and related (concat "Related grammar:\n"
                                                     (string-join (delq nil related) "\n")))))))
    (mapconcat #'identity parts "\n\n")))

(defun confdocs-mpd-parse (text)
  "Parse mpd.conf(5) TEXT into ((DIRECTIVE . DOC) ...)."
  (let ((lines (split-string text "\n"))
        (current nil)
        (body nil)
        (out nil))
    (cl-labels
        ((flush ()
           (when current
             (let ((doc (confdocs--clean
                         (confdocs--format-body (nreverse body)))))
               (when (and doc (not (string-empty-p doc)))
                 (push (cons current doc) out))))
           (setq current nil body nil)))
      (dolist (line lines)
        (cond
         ((string-match "^       \\([a-z][a-z0-9_]*\\)[ \t]*$" line)
          (flush)
          (setq current (match-string 1 line)))
         ((and current (string-match "^           \\(.*\\)$" line))
          (unless (string-match-p "^Type\\s-+.*UNINDENT$" (match-string 1 line))
            (push (match-string 1 line) body)))
         ((and current (string-match "^[ \t]*$" line))
          (push "" body))
         ((and current (string-match "^   [A-Z][A-Za-z ]+[ \t]*$" line))
          (flush))
         ((and current (not (string-match "^[ \t]" line)))
          (flush))))
      (flush))
    (nreverse out)))

(defun confdocs-rsyncd-parse (text)
  "Parse rsyncd.conf(5) TEXT into ((PARAMETER . DOC) ...)."
  (let ((lines (split-string text "\n"))
        (current nil)
        (body nil)
        (out nil))
    (cl-labels
        ((flush ()
           (when current
             (let ((doc (confdocs--clean
                         (confdocs--format-body (nreverse body)))))
               (when (and doc (not (string-empty-p doc)))
                 (push (cons current doc) out))))
           (setq current nil body nil)))
      (dolist (line lines)
        (cond
         ;; "motd file" on its own line
         ((string-match "^       \\([a-z][a-z0-9 _-]*[a-z0-9]\\)[ \t]*$" line)
          (flush)
          (setq current (match-string 1 line)))
         ;; "port   You can override..." on one line
         ((string-match "^       \\([a-z][a-z0-9 _-]*[a-z0-9]\\)[ \t]+[ \t]+\\(.+\\)$" line)
          (flush)
          (setq current (match-string 1 line))
          (push (match-string 2 line) body))
         ((and current (string-match "^           \\(.*\\)$" line))
          (push (match-string 1 line) body))
         ((and current (string-match "^[ \t]*$" line))
          (push "" body))
         ((and current (string-match "^[A-Z][A-Z ]+[ \t]*$" line))
          (flush))
         ((and current (not (string-match "^[ \t]" line)))
          (flush))))
      (flush))
    (nreverse out)))

(defun confdocs-rsyncd-capf ()
  "CAPF context for rsyncd.conf parameter names."
  (when (and confdocs--enabled
             (not (nth 4 (syntax-ppss)))
             (save-excursion
               (beginning-of-line)
               (looking-at "^[ \t]*[a-z][a-z0-9 _-]*$")))
    (list :beg (save-excursion
                 (beginning-of-line)
                 (skip-chars-forward " \t")
                 (point))
          :end (point)
          :candidates (mapcar #'car confdocs--docs))))

(defun confdocs-rsyncd-key ()
  "Return the longest rsyncd parameter matching the current line."
  (save-excursion
    (beginning-of-line)
    (let* ((line (buffer-substring-no-properties
                  (progn (skip-chars-forward " \t") (point))
                  (line-end-position)))
           (line (replace-regexp-in-string "\\`#?[ \t]*" "" line))
           (keys (sort (mapcar #'car confdocs--docs)
                       (lambda (a b) (> (length a) (length b))))))
      (cl-find-if
       (lambda (key)
         (and (string-prefix-p key line)
              (or (= (length key) (length line))
                  (memq (aref line (length key)) '(?\s ?\t ?=)))))
       keys))))

;;; Web documentation parsers ------------------------------------------------

(defun confdocs-apache-parse (html)
  "Parse Apache quickreference HTML into ((DIRECTIVE . DOC) ...)."
  (with-temp-buffer
    (insert (or html ""))
    (goto-char (point-min))
    (let (out)
      (while (re-search-forward
              "<tr\\(?: class=\"odd\"\\)?><td><a [^>]*>" nil t)
        (let ((name-beg (point)))
          (when (search-forward "</a>" nil t)
            (let ((raw (buffer-substring-no-properties name-beg (match-beginning 0)))
                  (name nil) (doc nil))
              (setq name (car (split-string (confdocs--html-text raw)
                                            "[ \t]+" t)))
              (when (and name (not (string-empty-p name))
                         (re-search-forward "class=\"descr\"[^>]*>" nil t))
                (let ((desc-beg (point)))
                  (when (search-forward "</td>" nil t)
                    (setq doc (confdocs--html-text
                               (buffer-substring-no-properties
                                desc-beg (match-beginning 0)))))))
              (when (and name (not (string-empty-p name))
                         doc (not (string-empty-p doc))
                         (not (assoc name out)))
                (push (cons name doc) out))))))
      (nreverse out))))


(defun confdocs-apache-fetch (profile callback)
  "Fetch Apache docs for PROFILE asynchronously."
  (confdocs--fetch-url
   (plist-get profile :url)
   (lambda (html err)
     (if err
         (funcall callback nil err)
       (funcall callback (confdocs-apache-parse html) nil)))))

(defun confdocs-nginx-index-urls (html)
  "Extract unique module-page URLs from the nginx directive index HTML."
  (with-temp-buffer
    (insert (or html ""))
    (goto-char (point-min))
    (let (urls seen)
      (while (re-search-forward "<a href=\"\\([^\"]+\\.html\\)#[^\"]+\">" nil t)
        (let ((rel (match-string 1)))
          (unless (or (string-match-p "^\\.\\./" rel)
                      (member rel seen))
            (push rel seen)
            (push (url-expand-file-name rel "https://nginx.org/en/docs/") urls))))
      (nreverse urls))))

(defun confdocs-nginx-parse-page (html)
  "Parse nginx directive blocks from one module page."
  (with-temp-buffer
    (insert (or html ""))
    (goto-char (point-min))
    (let (out)
      (while (re-search-forward
              "<a name=\"\\([a-z0-9_]+\\)\"></a><div class=\"directive\">" nil t)
        (let* ((name (match-string 1))
               (block-end (save-excursion
                            (goto-char (match-end 0))
                            (when (re-search-forward "</div>" nil t)
                              (match-end 0))))
               (next (save-excursion
                       (goto-char (or block-end (match-end 0)))
                       (if (re-search-forward "<a name=\"" nil t)
                           (match-beginning 0)
                         (point-max))))
               (desc (confdocs--html-text
                      (buffer-substring-no-properties
                       (or block-end (match-end 0)) next))))
          (when (and name (not (string-empty-p desc)))
            (push (cons name desc) out))))
      (nreverse out))))

(defun confdocs-nginx-fetch-pages (urls docs n callback)
  "Fetch nginx module URLS sequentially, accumulating DOCS."
  (if (null urls)
      (funcall callback (nreverse docs) nil)
    (confdocs--fetch-url
     (car urls)
     (lambda (html err)
       (when (and html (not err))
         (setq docs (append (confdocs-nginx-parse-page html) docs)))
       (when (zerop (% n 10))
         (message "confdocs: nginx pages %d/%d" n (length urls)))
       (confdocs-nginx-fetch-pages (cdr urls) docs (1+ n) callback)))))

(defun confdocs-nginx-fetch (profile callback)
  "Fetch nginx docs for PROFILE asynchronously."
  (confdocs--fetch-url
   (plist-get profile :url)
   (lambda (html err)
     (if err
         (funcall callback nil err)
       (let ((urls (confdocs-nginx-index-urls html)))
         (message "confdocs: fetching %d nginx module pages..." (length urls))
         (confdocs-nginx-fetch-pages urls nil 0 callback))))))

(defun confdocs-web-capf ()
  "CAPF context for Apache/nginx directive names.
Complete the first word on the line even when the directive already has
arguments after point."
  (when (and confdocs--enabled
             (not (nth 4 (syntax-ppss))))
    (let ((pos (point)))
      (save-excursion
        (beginning-of-line)
        (skip-chars-forward " \t")
        (let ((start (point)))
          (when (looking-at "[A-Za-z][A-Za-z0-9_]*")
            (let ((end (match-end 0)))
              (when (and (>= pos start) (<= pos end))
                (list :beg start
                      :end pos
                      :candidates (mapcar #'car confdocs--docs))))))))))

(defun confdocs-web-key ()
  "Return the longest Apache/nginx directive matching the current line."
  (save-excursion
    (beginning-of-line)
    (let* ((line (buffer-substring-no-properties
                  (progn (skip-chars-forward " \t") (point))
                  (line-end-position)))
           (line (replace-regexp-in-string "\\`#?[ \t]*" "" line))
           (keys (sort (mapcar #'car confdocs--docs)
                       (lambda (a b) (> (length a) (length b))))))
      (cl-find-if
       (lambda (key)
         (and (string-prefix-p key line)
              (or (= (length key) (length line))
                  (memq (aref line (length key))
                        '(?\s ?\t ?= ?\; ?\{ ?>)))))
       keys))))

(defun confdocs-ceph-index-urls (html)
  "Extract configuration-page URLs from a Ceph configuration index."
  (with-temp-buffer
    (insert (or html ""))
    (goto-char (point-min))
    (let (urls seen)
      (while (re-search-forward "<a class=\"reference internal\" href=\"\\([^\"]+\\)\"" nil t)
        (let* ((rel (match-string 1))
               (url (url-expand-file-name rel "https://docs.ceph.com/en/latest/rados/configuration/")))
          (when (and (string-match-p "/rados/configuration/" url)
                     (not (string-match-p "#" rel))
                     (not (member url seen)))
            (push url seen)
            (push url urls))))
      (nreverse urls))))

(defun confdocs-ceph-parse-page (html)
  "Parse Ceph `confval-*' option definitions from HTML."
  (with-temp-buffer
    (insert (or html ""))
    (goto-char (point-min))
    (let (out)
      (while (re-search-forward
              "id=\"confval-\\([a-z0-9_]+\\)\"" nil t)
        (let ((name (match-string 1))
              (start (match-end 0)))
          (when (re-search-forward "</dd>" nil t)
            (let ((doc (confdocs--html-text
                        (buffer-substring-no-properties start (match-beginning 0)))))
              (when (and name doc (not (string-empty-p doc)))
                (unless (assoc name out)
                  (push (cons name doc) out)))))))
      (nreverse out))))

(defun confdocs-ceph-fetch-pages (urls docs n callback)
  "Fetch Ceph configuration URLS sequentially, accumulating DOCS."
  (if (null urls)
      (funcall callback (nreverse docs) nil)
    (confdocs--fetch-url
     (car urls)
     (lambda (html err)
       (when (and html (not err))
         (setq docs (append (confdocs-ceph-parse-page html) docs)))
       (when (zerop (% n 5))
         (message "confdocs: ceph pages %d/%d" n (length urls)))
       (confdocs-ceph-fetch-pages (cdr urls) docs (1+ n) callback)))))

(defun confdocs-ceph-fetch (profile callback)
  "Fetch Ceph configuration docs for PROFILE asynchronously."
  (confdocs--fetch-url
   (plist-get profile :url)
   (lambda (html err)
     (if err
         (funcall callback nil err)
       (let ((urls (confdocs-ceph-index-urls html)))
         (message "confdocs: fetching %d ceph configuration pages..." (length urls))
         (confdocs-ceph-fetch-pages urls nil 0 callback))))))

(defun confdocs-exports-parse (html)
  "Parse NFS exports(5) export options."
  (with-temp-buffer
    (insert (or html ""))
    (goto-char (point-min))
    (let (out)
      (while (re-search-forward "^       <i>\\([a-z_][a-z0-9_-]*=?\\)</i>\\(?:[ \t]+\\(.*\\)\\)?$" nil t)
        (let ((name (match-string 1))
              (body (list (or (match-string 2) ""))))
          (forward-line 1)
          (while (looking-at "^              \\(.*\\)$")
            (push (match-string 1) body)
            (forward-line 1))
          (let ((doc (confdocs--html-text
                      (confdocs--format-body (nreverse body)))))
            (when (and name doc (not (string-empty-p doc)))
              (unless (assoc name out) (push (cons name doc) out))))))
      (nreverse out))))

(defconst confdocs-nfsconf-section-sources
  '(("general" "rpc.idmapd" 8 "https://man7.org/linux/man-pages/man8/rpc.idmapd.8.html")
    ("exports" "nfs.conf" 5 "https://man7.org/linux/man-pages/man5/nfs.conf.5.html")
    ("exportd" "exportd" 8 "https://man7.org/linux/man-pages/man8/exportd.8.html")
    ("nfsd" "rpc.nfsd" 8 "https://man7.org/linux/man-pages/man8/rpc.nfsd.8.html")
    ("mountd" "rpc.mountd" 8 "https://man7.org/linux/man-pages/man8/rpc.mountd.8.html")
    ("statd" "rpc.statd" 8 "https://man7.org/linux/man-pages/man8/rpc.statd.8.html")
    ("lockd" "rpc.statd" 8 "https://man7.org/linux/man-pages/man8/rpc.statd.8.html")
    ("sm-notify" "sm-notify" 8 "https://man7.org/linux/man-pages/man8/sm-notify.8.html")
    ("gssd" "rpc.gssd" 8 "https://man7.org/linux/man-pages/man8/rpc.gssd.8.html")
    ("svcgssd" "rpc.svcgssd" 8 "https://man7.org/linux/man-pages/man8/rpc.svcgssd.8.html")
    ("exportfs" "exportfs" 8 "https://man7.org/linux/man-pages/man8/exportfs.8.html")
    ("nfsrahead" "nfsrahead" 5 "https://man7.org/linux/man-pages/man5/nfsrahead.5.html"))
  "nfs.conf section -> (NAME SECTION URL) man page documenting its values.")

(defconst confdocs-nfsconf-section-names
  '("general" "exports" "exportd" "nfsd" "mountd" "statd" "lockd"
    "sm-notify" "gssd" "svcgssd" "exportfs" "nfsrahead"))

(defconst confdocs-nfsconf-debug-sections
  '("general" "exportd" "nfsd" "mountd" "statd" "lockd" "sm-notify"
    "gssd" "svcgssd" "exportfs")
  "Sections that also accept the common debug value.")

(defconst confdocs-nfsconf-aliases
  '(("mountd" ("threads" . "num-threads"))
    ("exportd" ("threads" . "num-threads"))
    ("lockd" ("port" . "nlm-port")
             ("udp-port" . "nlm-udp-port"))
    ("sm-notify" ("retry-time" . "-m")
                 ("outgoing-port" . "-p")
                 ("outgoing-addr" . "-v")))
  "nfs.conf SECTION -> (VALUE . MAN-PAGE-SEARCH-TOKEN).")

(defun confdocs-nfsconf--chunks (text)
  "Split nfs.conf man TEXT into (SECTION . LINES) chunks."
  (let (current chunk out)
    (dolist (line (split-string (or text "") "\n"))
      (cond
       ((string-match-p "\\`FILES" line)
        (when current
          (push (cons current (nreverse chunk)) out))
        (setq current nil chunk nil))
       ((string-match "^       \\([a-z][a-z0-9-]*\\)\\(?:[ \t]\\|$\\)" line)
        (let ((name (match-string 1 line)))
          (if (member name confdocs-nfsconf-section-names)
              (progn
                (when current
                  (push (cons current (nreverse chunk)) out))
                (setq current name chunk (list line)))
            (when current (push line chunk)))))
       (current (push line chunk))))
    (when current
      (push (cons current (nreverse chunk)) out))
    (nreverse out)))

(defun confdocs-nfsconf--values (lines)
  "Return recognized value names from section LINES."
  (let* ((text (replace-regexp-in-string "-[ \t]*\n[ \t]*" "-"
                                         (mapconcat #'identity lines "\n")))
         (case-fold-search t))
    (cond
     ((string-match-p "Only debug" text)
      '("debug"))
     ((string-match "Recognized values:[ \t]*\\([^\n]*\\)" text)
      (let* ((first (match-string 1 text))
             (more (substring text (match-end 0)))
             (cont (car (split-string more "\n[ \t]*\n")))
             (all (replace-regexp-in-string
                   "[ \t\n]+" " " (concat first " " (or cont ""))))
             (all (replace-regexp-in-string "[.]?[ \t]*\\'" "" all)))
        (delq nil
              (mapcar
               (lambda (part)
                 (let ((part (string-trim part)))
                   (unless (or (string-empty-p part)
                               (string= part "and"))
                     part)))
               (split-string all ",[ \t]*\\|\\band\\b" t)))))
     (t nil))))

(defun confdocs-nfsconf--chunk-doc (lines)
  "Return a readable documentation string from section LINES."
  (let ((doc (confdocs--format-body
              (mapcar (lambda (line) (string-trim line)) lines))))
    (unless (string-empty-p doc) doc)))

(defun confdocs-nfsconf--placeholder-p (s)
  "Return non-nil when S looks like an argument placeholder."
  (let ((s (string-trim s)))
    (or (string-empty-p s)
        (string-match-p "\\`[<\\[]" s)
        (member s '("N" "num" "value" "path" "directory" "port" "hostname"
                    "seconds" "name" "ipaddr" "prog" "kind" "vers" "version"
                    "timeout" "realm" "search-path" "keytab" "retry-time")))))

(defun confdocs-nfsconf--inline (line token)
  "Return the inline description after TOKEN on LINE, if any."
  (let* ((case-fold-search t)
         (pos (string-match (regexp-quote token) line)))
    (when pos
      (let ((after (substring line (+ pos (length token)))))
        (setq after (replace-regexp-in-string "\\`[ \t]*[=,]?[ \t]*" "" after))
        (setq after (string-trim after))
        (unless (or (string-empty-p after)
                    (string-match-p "--" after)
                    (confdocs-nfsconf--placeholder-p after))
          after)))))

(defun confdocs-nfsconf--heading-p (line token)
  "Return non-nil when LINE is a definition heading for TOKEN."
  (let ((case-fold-search t))
    (or (string-match-p
         (concat "^       " (regexp-quote token) "\\(?:[ \t=,]\\|$\\)") line)
        (and (string-prefix-p "-" token)
             (string-match-p
              (concat "^       " (regexp-quote token)
                      "\\(?:[ \t,=]\\|$\\)") line))
        (string-match-p
         (concat "^       .*--" (regexp-quote token)
                 "\\(?:[ \t=,]\\|$\\)") line))))

(defun confdocs-nfsconf--extract (text token)
  "Return documentation for TOKEN from man TEXT."
  (when (and text token)
    (let* ((lines (split-string text "\n"))
           (n (length lines))
           (i 0)
           found)
      (while (and (< i n) (not found))
        (let ((line (nth i lines)))
          (when (confdocs-nfsconf--heading-p line token)
            (let* ((inline (confdocs-nfsconf--inline line token))
                   (body nil)
                   (j (1+ i)))
              (while (and (< j n)
                          (or (string-match-p "^              " (nth j lines))
                              (string-empty-p (nth j lines))))
                (let ((body-line (nth j lines)))
                  (push (if (string-match-p "^              " body-line)
                            (string-trim (substring body-line 14))
                          "")
                        body))
                (setq j (1+ j)))
              (let* ((rev-body (nreverse body))
                     (has-body (cl-some (lambda (line)
                                          (not (string-empty-p line)))
                                        rev-body))
                     (parts (delq nil (cons inline rev-body)))
                     (doc (and parts (confdocs--format-body parts))))
                (when (and has-body doc (not (string-empty-p doc)))
                  (setq found doc))))))
        (setq i (1+ i)))
      found)))

(defun confdocs-nfsconf--paragraph (text token)
  "Return a paragraph from TEXT that mentions TOKEN."
  (when (and text token)
    (let ((case-fold-search t)
          (paras (split-string text "\n[ \t]*\n+" t))
          found)
      (dolist (para paras)
        (when (and (not found)
                   (string-match-p (concat "\\_<" (regexp-quote token) "\\_>")
                                   para))
          (setq found (confdocs--format-body (split-string para "\n")))))
      found)))

(defun confdocs-nfsconf-build (profile results)
  "Build nfs.conf docs and source maps from fetched RESULTS."
  (let* ((main-url (plist-get profile :url))
         (main-html (gethash main-url results))
         (main-text (and main-html (confdocs--html-all-pre-text main-html)))
         (chunks (confdocs-nfsconf--chunks main-text))
         (docs nil)
         (sources nil)
         (section-values nil)
         (nfs-docs nil)
         (nfs-sources nil))
    (dolist (chunk chunks)
      (let* ((section (car chunk))
             (values (append (confdocs-nfsconf--values (cdr chunk))
                             (when (member section confdocs-nfsconf-debug-sections)
                               '("debug"))))
             (values (delete-dups values))
             (src (cdr (assoc section confdocs-nfsconf-section-sources)))
             (src-url (nth 2 src))
             (src-text
              (cond
               ((and src-url (not (equal src-url main-url)))
                (let ((html (gethash src-url results)))
                  (and html (confdocs--html-all-pre-text html))))
               (t main-text)))
             (section-docs nil))
        (push (cons section values) section-values)
        (push (cons section src) nfs-sources)
        (dolist (value values)
          (let* ((alias (cdr (assoc value
                                     (cdr (assoc section
                                                  confdocs-nfsconf-aliases)))))
                 (token (or alias value))
                 (doc nil)
                 (doc-src src))
            (if (equal section "exports")
                (setq doc (confdocs-nfsconf--chunk-doc (cdr chunk))
                      doc-src (list "nfs.conf" 5 main-url))
              (setq doc (confdocs-nfsconf--extract src-text token))
              (unless doc
                (setq doc (confdocs-nfsconf--paragraph src-text token)))
              (unless doc
                (setq doc (confdocs-nfsconf--chunk-doc (cdr chunk))
                      doc-src (list "nfs.conf" 5 main-url))))
            (when doc
              (push (cons value doc) section-docs)
              (push (cons (concat section "/" value) doc) docs)
              (push (cons (concat section "/" value) doc-src) sources))))
        (push (cons section (nreverse section-docs)) nfs-docs)))
    (list :docs (nreverse docs)
          :sources (nreverse sources)
          :sections (nreverse section-values)
          :nfsconf-docs (nreverse nfs-docs)
          :nfsconf-sources (nreverse nfs-sources))))

(defun confdocs-nfsconf-fetch (profile callback)
  "Fetch nfs.conf and its per-section man pages, then call CALLBACK."
  (let* ((main-url (plist-get profile :url))
         (urls (delete-dups
                (cons main-url
                      (delq nil
                            (mapcar (lambda (pair) (nth 2 (cdr pair)))
                                    confdocs-nfsconf-section-sources)))))
         (results (make-hash-table :test #'equal))
         (remaining (length urls))
         (error nil))
    (dolist (url urls)
      (confdocs--fetch-url
       url
       (lambda (html err)
         (if err
             (setq error (or error err))
           (puthash url html results))
         (setq remaining (1- remaining))
         (when (zerop remaining)
           (if (and error (null (gethash main-url results)))
               (funcall callback nil error)
             (funcall callback (confdocs-nfsconf-build profile results) nil))))))))

(defun confdocs-nfsconf-section ()
  "Return the current nfs.conf [section] name, or nil."
  (save-excursion
    (when (re-search-backward "^[ \t]*\\[\\([^]]+\\)\\]" nil t)
      (string-trim (match-string 1)))))

(defun confdocs-nfsconf-key ()
  "Return the nfs.conf value name at point."
  (save-excursion
    (beginning-of-line)
    (when (and (not (looking-at-p "^[ \t]*\\["))
               (looking-at "^[ \t]*\\([A-Za-z][A-Za-z0-9_.-]*\\)[ \t]*="))
      (match-string-no-properties 1))))

(defun confdocs-nfsconfdocs ()
  "Section-aware completion for nfs.conf."
  (when (and confdocs--enabled
             (not (nth 4 (syntax-ppss)))
             (not (looking-at-p "^[ \t]*#")))
    (let* ((bol (save-excursion (beginning-of-line) (point)))
           (before (buffer-substring-no-properties bol (point))))
      (cond
       ((string-match "^[ \t]*\\[\\([^]]*\\)$" before)
        (list :beg (+ bol (match-beginning 1))
              :end (point)
              :candidates
              (or (mapcar #'car confdocs-nfsconf-values)
                  (cdr (assoc "nfs.conf" confdocs-profile-sections)))))
       ((and (confdocs-nfsconf-section)
             (string-match "^[ \t]*\\([A-Za-z0-9_.-]*\\)$" before))
        (let ((values (cdr (assoc (confdocs-nfsconf-section)
                                  confdocs-nfsconf-values))))
          (when values
            (list :beg (+ bol (match-beginning 1))
                  :end (point)
                  :candidates values))))))))

(defun confdocs-nfsconf-doc (key)
  "Return nfs.conf documentation for KEY in the current section."
  (let* ((name (string-remove-suffix "=" key))
         (section (confdocs-nfsconf-section))
         (entry (and section (assoc section confdocs-nfsconf-docs)))
         (doc (cdr (assoc name (cdr entry)))))
    (or doc
        (cl-loop for cell in confdocs-nfsconf-docs
                 thereis (cdr (assoc name (cdr cell))))
        "No documentation found.")))

(defun confdocs-nfsconf-source (_key)
  "Return the nfs.conf source page for the current section."
  (let ((section (confdocs-nfsconf-section)))
    (cdr (assoc section confdocs-nfsconf-sources))))

(defun confdocs-bind--node-text (node)
  "Return all text under DOM NODE, including nested elements."
  (cond
   ((stringp node) node)
   ((consp node)
    (mapconcat #'confdocs-bind--node-text (dom-children node) ""))
   (t "")))

(defun confdocs-bind--clean (text)
  "Collapse whitespace in TEXT for a readable documentation string."
  (string-trim (replace-regexp-in-string "[ \t\r\n]+" " " text)))

(defun confdocs-bind--contexts (text)
  "Return the block names listed in a \"Blocks:\" metadata TEXT."
  (let* ((text (if (string-match "\\`Blocks:[ \t]*" text)
                   (substring text (match-end 0))
                 text))
         (text (replace-regexp-in-string "([^)]*)" "" text))
         out)
    (dolist (part (split-string text "," t))
      (let* ((part (string-trim part))
             (base (car (last (split-string part "\\." t)))))
        (unless (string-empty-p base)
          (push base out))))
    (delete-dups (nreverse out))))

(defun confdocs-bind-parse (html)
  "Parse the BIND 9 reference HTML into named.conf docs and block maps."
  (with-temp-buffer
    (insert (confdocs--decode-html (or html "")))
    (let* ((dom (libxml-parse-html-region (point-min) (point-max)))
           (dls (dom-by-tag dom 'dl))
           (docs nil)
           (blocks (make-hash-table :test 'equal)))
      (dolist (dl dls)
        (when (equal (dom-attr dl 'class) "namedconf statement")
          (let* ((dt (car (dom-by-tag dl 'dt)))
                 (dd (car (dom-by-tag dl 'dd)))
                 (id (and dt (dom-attr dt 'id)))
                 (name (and id
                            (string-match "\\`namedconf-statement-\\([^ ]+\\)\\'" id)
                            (match-string 1 id))))
            (when (and name dd)
              (let (contexts paras)
                (dolist (child (dom-children dd))
                  (when (and (consp child) (eq (car child) 'p))
                    (let ((txt (string-trim (confdocs-bind--node-text child))))
                      (cond
                       ((string-prefix-p "Blocks" txt)
                        (setq contexts (confdocs-bind--contexts txt)))
                       ((or (string-prefix-p "Grammar" txt)
                            (string-prefix-p "Tags" txt))
                        nil)
                       ((not (string-empty-p txt))
                        (let ((clean (confdocs-bind--clean txt)))
                          (unless (string-empty-p clean)
                            (push clean paras))))))))
                (let ((doc (string-join (nreverse paras) "\n\n")))
                  (when (and (not (string-empty-p doc))
                             (not (assoc name docs)))
                    (push (cons name doc) docs)))
                (dolist (context contexts)
                  (unless (member name (gethash context blocks))
                    (push name (gethash context blocks)))))))))
      (unless (assoc "include" docs)
        (push (cons "include"
                    "Includes another configuration file at this point.")
              docs))
      (maphash (lambda (block names)
                 (unless (member "include" names)
                   (puthash block (cons "include" names) blocks)))
               blocks)
      (let ((final (nreverse docs)))
        (list :docs final
              :bind-docs final
              :bind-blocks blocks)))))

(defun confdocs-bind-fetch (profile callback)
  "Fetch the BIND 9 reference for PROFILE and call CALLBACK."
  (confdocs--fetch-url
   (plist-get profile :url)
   (lambda (html err)
     (if err
         (funcall callback nil err)
       (funcall callback (confdocs-bind-parse html) nil)))))

(defun confdocs-bind--block-name (pos)
  "Return the statement name immediately preceding the brace at POS."
  (save-excursion
    (goto-char pos)
    (let ((end pos))
      (if (re-search-backward "[;{}]" nil t)
          (goto-char (match-end 0))
        (goto-char (point-min)))
      (let ((text (buffer-substring-no-properties (point) end)))
        (when (string-match "[A-Za-z][A-Za-z0-9_-]*" text)
          (match-string 0 text))))))

(defun confdocs-bind--enclosing-block ()
  "Return the innermost BIND block name at point, or nil at top level."
  (save-excursion
    (let ((limit (point))
          (stack nil))
      (goto-char (point-min))
      (while (re-search-forward "[{}]" limit t)
        (let ((pos (match-beginning 0)))
          (unless (save-excursion
                    (let ((ppss (syntax-ppss pos)))
                      (or (nth 3 ppss) (nth 4 ppss))))
            (if (eq (char-after pos) ?{)
                (push pos stack)
              (when stack (pop stack))))))
      (when stack
        (confdocs-bind--block-name (car stack))))))

(defun confdocs-bind-key ()
  "Return the named.conf statement name at point."
  (save-excursion
    (beginning-of-line)
    (skip-chars-forward " \t")
    (when (looking-at "[A-Za-z][A-Za-z0-9_-]*")
      (match-string-no-properties 0))))

(defun confdocs-bind-capf ()
  "Block-aware completion for named.conf."
  (when (and confdocs--enabled
             (not (nth 4 (syntax-ppss))))
    (let ((pos (point))
          (block (or (confdocs-bind--enclosing-block) "topmost")))
      (let ((names (gethash block confdocs-bind-blocks)))
        (when names
          (setq names (sort (copy-sequence names) #'string<))
          (save-excursion
            (beginning-of-line)
            (skip-chars-forward " \t")
            (let ((start (point)))
              (when (looking-at "[A-Za-z][A-Za-z0-9_-]*")
                (let ((end (match-end 0)))
                  (when (and (>= pos start) (<= pos end))
                    (list :beg start
                          :end pos
                          :candidates names)))))))))))

(defun confdocs-bind-doc (key)
  "Return BIND 9 reference documentation for KEY."
  (or (cdr (assoc key confdocs-bind-docs))
      "No documentation found."))

(defun confdocs-bind-source (_key)
  "Return the BIND 9 reference source."
  (list "BIND 9 Reference" nil
        "https://bind9.readthedocs.io/en/stable/reference.html"))

(defconst confdocs-sssd-sections
  '("sssd" "nss" "pam" "sudo" "autofs" "ssh" "pac" "ifp"
    "secrets" "kcm" "session_recording" "domain")
  "Known sssd.conf sections.")

(defconst confdocs-sssd-service-sections
  '("nss" "pam" "sudo" "autofs" "ssh" "pac" "ifp"
    "secrets" "kcm" "session_recording")
  "sssd.conf service sections that share the general service options.")

(defun confdocs-sssd--region (html start end)
  "Return the substring of HTML from START to END."
  (let ((beg (string-match (regexp-quote start) html)))
    (when beg
      (let ((end-pos (string-match (regexp-quote end) html (match-end 0))))
        (substring html beg (or end-pos (length html)))))))

(defun confdocs-sssd--parse-options (html)
  "Parse option definitions from one SSSD documentation region."
  (with-temp-buffer
    (insert (or html ""))
    (goto-char (point-min))
    (let ((case-fold-search nil)
          out)
      (while (re-search-forward
              "\\(?:<p>\\|<dt>\\)[ \t]*\\([a-z][a-z0-9_,]*\\)[ \t]*\\(?:([^)]*)\\)?" nil t)
        (let* ((raw (match-string 1))
               (heading-end (match-end 0))
               (next (save-excursion
                       (if (re-search-forward
                            "\\(?:<p>\\|<dt>\\)[ \t]*[a-z][a-z0-9_,]*[ \t]*\\(?:([^)]*)\\)?"
                            nil t)
                           (match-beginning 0)
                         (point-max))))
               (dd (save-excursion
                     (goto-char heading-end)
                     (when (re-search-forward "<dd>" next t)
                       (match-end 0)))))
          (when dd
            (let* ((doc (confdocs--html-text
                         (buffer-substring-no-properties dd next)))
                   (names (mapcar #'string-trim (split-string raw "," t))))
              (dolist (name names)
                (unless (or (string-empty-p name) (assoc name out))
                  (push (cons name doc) out)))))))
      (nreverse out))))

(defun confdocs-sssd-parse (html)
  "Parse the sssd.conf man page HTML into section-aware documentation."
  (let* ((sssd (confdocs-sssd--parse-options
                (confdocs-sssd--region
                 html "<b>The [sssd] section</b>"
                 "<h2>Services Sections</h2>")))
         (general (confdocs-sssd--parse-options
                   (confdocs-sssd--region
                    html "<b>General service configuration options</b>"
                    "<b>NSS configuration options</b>")))
         (nss (confdocs-sssd--parse-options
               (confdocs-sssd--region
                html "<b>NSS configuration options</b>"
                "<b>PAM configuration options</b>")))
         (pam (confdocs-sssd--parse-options
               (confdocs-sssd--region
                html "<b>PAM configuration options</b>"
                "<b>SUDO configuration options</b>")))
         (sudo (confdocs-sssd--parse-options
                (confdocs-sssd--region
                 html "<b>SUDO configuration options</b>"
                 "<b>AUTOFS configuration options</b>")))
         (autofs (confdocs-sssd--parse-options
                  (confdocs-sssd--region
                   html "<b>AUTOFS configuration options</b>"
                   "<b>SSH configuration options</b>")))
         (ssh (confdocs-sssd--parse-options
               (confdocs-sssd--region
                html "<b>SSH configuration options</b>"
                "<b>PAC responder configuration options</b>")))
         (pac (confdocs-sssd--parse-options
               (confdocs-sssd--region
                html "<b>PAC responder configuration options</b>"
                "<h2>Domain Sections</h2>")))
         (domain (confdocs-sssd--parse-options
                  (confdocs-sssd--region
                   html "<h2>Domain Sections</h2>"
                   "<h2>Example</h2>")))
         (specifics (list (cons "nss" nss)
                          (cons "pam" pam)
                          (cons "sudo" sudo)
                          (cons "autofs" autofs)
                          (cons "ssh" ssh)
                          (cons "pac" pac)))
         (sections nil)
         (docs nil)
         (flat nil))
    (dolist (section confdocs-sssd-sections)
      (let* ((specific (cdr (assoc section specifics)))
             (base (cond
                    ((equal section "sssd") (append sssd general))
                    ((equal section "domain") domain)
                    ((member section confdocs-sssd-service-sections)
                     (append specific general))
                    (t general)))
             (entries (confdocs--normalize-docs
                       (append (list (cons "description"
                                           "Human-readable label for this section."))
                               base))))
        (push (cons section (mapcar #'car entries)) sections)
        (push (cons section entries) docs)
        (dolist (entry entries)
          (unless (assoc (car entry) flat)
            (push entry flat)))))
    (let ((final-sections (nreverse sections))
          (final-docs (nreverse docs))
          (final-flat (nreverse flat)))
      (list :docs final-flat
            :sections final-sections
            :sssd-options final-sections
            :sssd-docs final-docs))))

(defun confdocs-sssd-fetch (profile callback)
  "Fetch the sssd.conf man page for PROFILE and call CALLBACK."
  (confdocs--fetch-url
   (plist-get profile :url)
   (lambda (html err)
     (if err
         (funcall callback nil err)
       (funcall callback (confdocs-sssd-parse html) nil)))))

(defun confdocs-sssd--section-at-point ()
  "Return the current sssd.conf [section] name, or nil."
  (save-excursion
    (when (re-search-backward "^[ \t]*\\[\\([^]]+\\)\\]" nil t)
      (string-trim (match-string 1)))))

(defun confdocs-sssd--section-key (section)
  "Return the documentation key for SECTION."
  (cond
   ((or (null section) (string-empty-p section)) nil)
   ((string-prefix-p "domain/" section) "domain")
   ((member section confdocs-sssd-sections) section)
   (t nil)))

(defun confdocs-sssd--buffer-sections ()
  "Return section headers already present in the buffer."
  (let (out)
    (save-excursion
      (goto-char (point-min))
      (while (re-search-forward "^[ \t]*\\[\\([^]]+\\)\\]" nil t)
        (push (match-string 1) out)))
    (nreverse out)))

(defun confdocs-sssd-capf ()
  "Section-aware completion for sssd.conf."
  (when (and confdocs--enabled
             (not (nth 4 (syntax-ppss)))
             (not (looking-at-p "^[ \t]*[#;]")))
    (let* ((pos (point))
           (bol (save-excursion (beginning-of-line) (point)))
           (before (buffer-substring-no-properties bol pos)))
      (cond
       ((string-match "^[ \t]*\\[\\([^]]*\\)$" before)
        (list :beg (+ bol (match-beginning 1))
              :end pos
              :candidates
              (delete-dups
               (append (list "domain/")
                       (remove "domain" (mapcar #'car confdocs-sssd-options))
                       (confdocs-sssd--buffer-sections)))))
       (t
        (let* ((section (confdocs-sssd--section-at-point))
               (key (confdocs-sssd--section-key section))
               (names (and key (cdr (assoc key confdocs-sssd-options)))))
          (when names
            (save-excursion
              (beginning-of-line)
              (skip-chars-forward " \t")
              (let ((start (point)))
                (when (looking-at "[A-Za-z][A-Za-z0-9_]*")
                  (let ((end (match-end 0)))
                    (when (and (>= pos start) (<= pos end))
                      (list :beg start
                            :end pos
                            :candidates (sort (copy-sequence names) #'string<))))))))))))))

(defun confdocs-sssd-key ()
  "Return the sssd.conf parameter name at point."
  (save-excursion
    (beginning-of-line)
    (skip-chars-forward " \t")
    (when (looking-at "\\([A-Za-z][A-Za-z0-9_]*\\)[ \t]*=")
      (match-string-no-properties 1))))

(defun confdocs-sssd-doc (key)
  "Return section-aware documentation for KEY."
  (let* ((section (confdocs-sssd--section-at-point))
         (skey (confdocs-sssd--section-key section))
         (entry (and skey (assoc skey confdocs-sssd-docs)))
         (name (string-remove-suffix "=" key))
         (doc (cdr (assoc name (cdr entry)))))
    (or doc
        (cdr (assoc name confdocs--docs))
        "No documentation found.")))

(defun confdocs-sssd-source (_key)
  "Return the sssd.conf source man page."
  (list "sssd.conf" 5 "https://linux.die.net/man/5/sssd.conf"))

(defun confdocs-samba-parse (html)
  "Parse Samba smb.conf parameters from man-html."
  (with-temp-buffer
    (insert (or html ""))
    (goto-char (point-min))
    (let (out)
      (when (re-search-forward "EXPLANATION OF EACH PARAMETER" nil t)
        (while (re-search-forward "<h3[^>]*>" nil t)
          (let ((hs (point)))
            (when (search-forward "</h3>" nil t)
              (let* ((raw (confdocs--html-text
                           (buffer-substring-no-properties hs (match-beginning 0))))
                     (name (replace-regexp-in-string
                            "[ \t]*(\\([GS]\\))[ \t]*\\'" "" raw)))
                (when (string-match "[ \t]*(\\([GS]\\))[ \t]*\\'" raw)
                  (when (re-search-forward "<dd[^>]*>" nil t)
                    (let ((ds (point)))
                      (when (search-forward "</dd>" nil t)
                        (let ((doc (confdocs--html-text
                                    (buffer-substring-no-properties ds (match-beginning 0)))))
                          (when (and name doc (not (string-empty-p doc))
                                     (not (assoc name out)))
                            (push (cons name doc) out))))))))))))
      (nreverse out))))


(defun confdocs-exports-fetch (profile callback)
  "Fetch and parse NFS exports documentation for PROFILE."
  (confdocs--fetch-url
   (plist-get profile :url)
   (lambda (html err)
     (funcall callback (and html (confdocs-exports-parse html)) err))))

(defun confdocs-samba-fetch (profile callback)
  "Fetch and parse smb.conf documentation for PROFILE."
  (confdocs--fetch-url
   (plist-get profile :url)
   (lambda (html err)
     (funcall callback (and html (confdocs-samba-parse html)) err))))

(defun confdocs-exports-capf ()
  "CAPF context for NFS export options inside parentheses."
  (when (and confdocs--enabled
             (not (nth 4 (syntax-ppss)))
             (save-excursion
               (beginning-of-line)
               (search-forward "(" (line-end-position) t)))
    (let* ((open (save-excursion
                   (beginning-of-line)
                   (when (search-forward "(" (line-end-position) t)
                     (point))))
           (start (save-excursion
                    (goto-char open)
                    (skip-chars-forward " \t,")
                    (point))))
      (when (<= start (point))
        (list :beg start :end (point)
              :candidates (mapcar #'car confdocs--docs))))))

(defun confdocs-exports-key ()
  "Return the longest export option matching the current line."
  (save-excursion
    (beginning-of-line)
    (let* ((line (buffer-substring-no-properties (point) (line-end-position)))
           (keys (sort (mapcar #'car confdocs--docs)
                       (lambda (a b) (> (length a) (length b))))))
      (cl-find-if
       (lambda (key)
         (and (string-match-p (concat "\\(?:^\\|[,( \t]\\)" (regexp-quote key)) line)
              (or (= (length key) (length (string-trim line)))
                  t)))
       keys))))

(defun confdocs-samba-capf ()
  "CAPF context for Samba parameter names."
  (when (and confdocs--enabled
             (not (nth 4 (syntax-ppss)))
             (save-excursion
               (beginning-of-line)
               (looking-at "^[ \t]*[A-Za-z][A-Za-z0-9 _-]*$")))
    (list :beg (save-excursion
                 (beginning-of-line)
                 (skip-chars-forward " \t")
                 (point))
          :end (point)
          :candidates (mapcar #'car confdocs--docs))))

(defun confdocs-samba-key ()
  "Return the longest Samba parameter matching the current line."
  (save-excursion
    (beginning-of-line)
    (let* ((line (buffer-substring-no-properties
                  (progn (skip-chars-forward " \t") (point))
                  (line-end-position)))
           (line (replace-regexp-in-string "\\`#?[ \t]*" "" line))
           (keys (sort (mapcar #'car confdocs--docs)
                       (lambda (a b) (> (length a) (length b))))))
      (cl-find-if
       (lambda (key)
         (and (string-prefix-p key line)
              (or (= (length key) (length line))
                  (memq (aref line (length key)) '(?\s ?\t ?=)))))
       keys))))

(defun confdocs--man-group-names (line)
  "Return directive names if LINE is a comma-separated group heading.
Man pages such as systemd.socket(5) document several directives under a
single heading, for example:
    ListenStream=, ListenDatagram=, ListenSequentialPacket=
The names may be followed by an argument placeholder:
    MemoryMax=bytes, StartupMemoryMax=bytes"
  (when (string-match "\\`       \\(.+\\)\\'" line)
    (let* ((s (string-trim (match-string 1 line)))
           (parts (split-string s ",[ \t]*" t))
           names)
      (when (>= (length parts) 2)
        (dolist (part parts)
          (when (string-match
                 "\\`\\([A-Za-z][A-Za-z0-9_.+-]*\\)\\(?:[=+-].*\\)?\\'" part)
            (push (match-string 1 part) names)))
        (when (= (length names) (length parts))
          (nreverse names))))))

(defun confdocs--man-group-heading-p (line)
  "Return non-nil if LINE is a directive-list heading.
Handles optional argument placeholders and wrapped group lines."
  (string-match-p
   (concat "\\`       [A-Za-z][A-Za-z0-9_.+-]*\\(?:[=+-][^,]*\\)?"
           "\\(?:,[ \t]*[A-Za-z][A-Za-z0-9_.+-]*\\(?:[=+-][^,]*\\)?\\)*,?[ \t]*\\'")
   line))

(defun confdocs--man-join-groups (lines)
  "Join directive headings split across comma-terminated LINES.
systemd man pages wrap long headings, for example:
    PathExists=, PathExistsGlob=, PathChanged=, PathModified=,
    DirectoryNotEmpty="
  (let (out)
    (while lines
      (let ((line (car lines)))
        (if (and (confdocs--man-group-heading-p line)
                 (string-match-p ",[ \t]*\\'" line))
            (let ((joined (string-trim line))
                  (rest (cdr lines))
                  (continuing t))
              (while (and continuing rest
                          (confdocs--man-group-heading-p (car rest)))
                (let ((next (string-trim (car rest))))
                  (setq joined (concat joined " " next)
                        rest (cdr rest)
                        continuing (string-match-p ",[ \t]*\\'" next))))
              (push (concat "       " joined) out)
              (setq lines rest))
          (push line out)
          (setq lines (cdr lines)))))
    (nreverse out)))

(defun confdocs-generic-man-parse (text)
  "Best-effort parser for option-style man pages."
  (let ((lines (confdocs--man-join-groups (split-string text "\n")))
        (current nil)
        (body nil)
        (out nil))
    (cl-labels
        ((flush ()
           (when current
             (let ((doc (confdocs--clean
                         (confdocs--format-body (nreverse body)))))
               (when (and doc (not (string-empty-p doc)))
                 (dolist (name (if (consp current) current (list current)))
                   (unless (assoc name out)
                     (push (cons name doc) out))))))
           (setq current nil body nil)))
      (dolist (line lines)
        (cond
         ((confdocs--man-group-names line)
          (flush)
          (setq current (confdocs--man-group-names line)))
         ((string-match "^       \\([A-Za-z_][A-Za-z0-9_]*\\)=[^ \t]+[ \t]*$" line)
          (flush)
          (setq current (match-string 1 line)))
         ((string-match "^       \\([A-Za-z0-9][A-Za-z0-9_.=+|-]*\\)[ \t]+\\(.+\\)$" line)
          (flush)
          (setq current (match-string 1 line))
          ;; Keep the full directive signature, including arguments,
          ;; as the first documentation line.  Only the first word is
          ;; the directive name.
          (push (string-trim (match-string 0 line)) body))
         ((string-match "^       \\([A-Za-z0-9][A-Za-z0-9_.=+|-]*\\)[ \t]*$" line)
          (flush)
          (setq current (match-string 1 line)))
         ((and current (string-match "^           \\(.*\\)$" line))
          (push (match-string 1 line) body))
         ((and current (string-match "^[ \t]*$" line))
          (push "" body))
         ((and current (string-match "^       [A-Z][A-Z ]+[ \t]*$" line))
          (flush))
         ((and current (not (string-match "^[ \t]" line)))
          (flush))))
      (flush))
    (nreverse out)))

(defun confdocs--roff-tag-name (line)
  "Extract a directive name from a roff tag LINE."
  (let ((s (confdocs--roff-clean line)))
    (setq s (replace-regexp-in-string "\\`\\.B[RIP]*[ \t]+" "" s))
    (setq s (string-trim s))
    (when (string-match "\\`\\([A-Za-z][A-Za-z0-9_.-]*[=+-]*\\)" s)
      (match-string 1 s))))

(defun confdocs--roff-group-names (line)
  "Extract all directive names from a roff definition heading LINE."
  (let ((pos 0)
        (re (concat (regexp-quote "\\f") "[BI]"
                    "\\([A-Za-z][A-Za-z0-9_.-]*[=+-]*\\)"
                    (regexp-quote "\\f") "[RP]"))
        names)
    (while (string-match re line pos)
      (push (match-string 1 line) names)
      (setq pos (match-end 0)))
    (nreverse names)))

(defun confdocs--roff-sentences (text)
  "Split TEXT into sentences, keeping terminal punctuation."
  (let ((start 0)
        (pos 0)
        out)
    (while (string-match "\\([.!?]\\)[[:space:]]+" text pos)
      (push (string-trim (substring text start (match-end 0))) out)
      (setq start (match-end 0)
            pos (match-end 0)))
    (when (< start (length text))
      (push (string-trim (substring text start)) out))
    (nreverse out)))

(defun confdocs--roff-paragraphs (lines)
  "Split body LINES into formatted paragraphs."
  (let (paras current)
    (dolist (line lines)
      (if (string-empty-p (string-trim line))
          (when current
            (push (confdocs--format-body (nreverse current)) paras)
            (setq current nil))
        (push line current)))
    (when current
      (push (confdocs--format-body (nreverse current)) paras))
    (nreverse paras)))

(defun confdocs--roff-macro-arg (line macro)
  "Return LINE's argument after MACRO, or nil."
  (when (string-prefix-p macro line)
    (string-trim (substring line (length macro)))))

(defun confdocs-generic-roff-parse (text)
  "Parse roff source TEXT into ((DIRECTIVE . DOC) ...).
If a definition heading names several directives, associate each one
with the body paragraph that mentions it."
  (let ((lines (split-string (or text "") "\n"))
        (depth 0)
        (pending-tp nil)
        (current nil)
        (current-group nil)
        (body nil)
        (out nil))
    (cl-labels
        ((active () (or current current-group))
         (flush ()
           (when (active)
             (let* ((body-lines (nreverse body))
                    (all (confdocs--clean (confdocs--format-body body-lines)))
                    (paras (confdocs--roff-paragraphs body-lines)))
               (if current-group
                   (dolist (name current-group)
                     (let* ((para (cl-find-if
                                   (lambda (p) (string-match-p (regexp-quote name) p))
                                   paras))
                            (doc (if para
                                     (let ((mentions
                                            (cl-count-if
                                             (lambda (n)
                                               (string-match-p (regexp-quote n) para))
                                             current-group)))
                                       (if (> mentions 1)
                                           (or (cl-find-if
                                                (lambda (s)
                                                  (string-match-p (regexp-quote name) s))
                                                (confdocs--roff-sentences para))
                                               para)
                                         para))
                                   all)))
                       (when (and doc (not (string-empty-p doc))
                                  (not (assoc name out)))
                         (push (cons name doc) out))))
                 (let ((doc (or (cl-find-if
                                 (lambda (p) (string-match-p (regexp-quote current) p))
                                 paras)
                                all)))
                   (when (and doc (not (string-empty-p doc))
                              (not (assoc current out)))
                     (push (cons current doc) out))))))
           (setq current nil current-group nil body nil)))
      (dolist (line lines)
        (cond
         ((string-prefix-p ".RS" line)
          (setq depth (1+ depth)))
         ((string-prefix-p ".RE" line)
          (setq depth (max 0 (1- depth))))
         ((string-prefix-p ".TP" line)
          (flush) (setq pending-tp t))
         ((and pending-tp (not (string-match-p "^\\.[A-Z]" line)))
          (setq current (confdocs--roff-tag-name line)
                pending-tp nil))
         ((string-prefix-p ".It " line)
          (let ((parts (split-string line "[ \t]+" t)))
            (when (and (nth 2 parts)
                       (member (nth 1 parts) '("Cm" "Fl" "Ar" "Ic")))
              (flush)
              (setq current (confdocs--roff-clean (nth 2 parts))))))
         ((or (string-prefix-p ".SH" line) (string-prefix-p ".SS" line))
          (flush))
         ((and (= depth 0)
               (or (string-prefix-p "\\fI" line)
                   (string-prefix-p "\\fB" line)))
          (let ((names (confdocs--roff-group-names line)))
            (when names
              (flush)
              (if (= (length names) 1)
                  (setq current (car names))
                (setq current-group names)))))
         ((and (active) (string-match "^\\.\\(Cm\\|Ar\\|Pa\\|Ev\\|Ql\\|Dq\\|Sq\\|Fl\\|Ic\\|Va\\|Nm\\)[ \t]" line))
          (push (confdocs--roff-clean
                 (string-trim (substring line (match-end 0)))) body))
         ((and (active) (string-prefix-p ".Xr" line))
          (let ((parts (split-string line "[ \t]+" t)))
            (when (nth 2 parts)
              (push (format "%s(%s)%s" (nth 1 parts) (nth 2 parts)
                            (mapconcat #'identity (nthcdr 3 parts) " "))
                    body))))
         ((and (active) (or (string-prefix-p ".Pp" line)
                            (string-prefix-p ".sp" line)))
          (push "" body))
         ((and (active) (string= (string-trim line) "."))
          (push "." body))
         ((and (active)
               (not (string-prefix-p "." line))
               (not (string-empty-p (string-trim line))))
          (push (confdocs--roff-clean line) body))
         ((and (active) (string-empty-p (string-trim line)))
          (push "" body))))
      (flush))
    (nreverse out)))

;;; Profiles ---------------------------------------------------------------

(confdocs-register
 '(:id "sshd_config"
   :match "/sshd_config\\(?:\\.d/.*\\.conf\\)?\\'"
   :man ("sshd_config" 5)
   :man-source t
   :remote-man "https://linux.die.net/man/5/sshd_config"
   :directive-parser confdocs-generic-roff-parse))

(confdocs-register
 '(:id "mpd.conf"
   :match "/mpd\\.conf\\'"
   :man ("mpd.conf" 5)
   :remote-man "https://linux.die.net/man/5/mpd.conf"
   :directive-parser confdocs-mpd-parse))

(confdocs-register
 '(:id "rsyncd.conf"
   :match "/rsyncd\\.conf\\'"
   :man ("rsyncd.conf" 5)
   :remote-man "https://linux.die.net/man/5/rsyncd.conf"
   :directive-parser confdocs-rsyncd-parse
   :capf-function confdocs-rsyncd-capf
   :key-function confdocs-rsyncd-key))

(confdocs-register
 '(:id "apache"
   :match "/\\(httpd\\|apache2\\)\\.conf\\'\\|/apache2/.*\\.conf\\'\\|/httpd/.*\\.conf\\'"
   :versions (("2.4" . "https://httpd.apache.org/docs/2.4/mod/quickreference.html")
              ("2.2" . "https://httpd.apache.org/docs/2.2/mod/quickreference.html")
              ("2.0" . "https://httpd.apache.org/docs/2.0/mod/quickreference.html"))
   :default-version "2.4"
   :url "https://httpd.apache.org/docs/2.4/mod/quickreference.html"
   :url-fetcher confdocs-apache-fetch
   :capf-function confdocs-web-capf
   :key-function confdocs-web-key))

(confdocs-register
 '(:id "nginx"
   :match "/nginx\\.conf\\'\\|/nginx/.*\\.conf\\'"
   :url "https://nginx.org/en/docs/dirindex.html"
   :url-fetcher confdocs-nginx-fetch
   :capf-function confdocs-web-capf
   :key-function confdocs-web-key))

(confdocs-register
 '(:id "ceph.conf"
   :match "/ceph\\.conf\\'"
   :versions (("latest" . "https://docs.ceph.com/en/latest/rados/configuration/")
              ("squid" . "https://docs.ceph.com/en/squid/rados/configuration/")
              ("reef" . "https://docs.ceph.com/en/reef/rados/configuration/")
              ("quincy" . "https://docs.ceph.com/en/quincy/rados/configuration/")
              ("pacific" . "https://docs.ceph.com/en/pacific/rados/configuration/"))
   :default-version "latest"
   :url "https://docs.ceph.com/en/latest/rados/configuration/"
   :url-fetcher confdocs-ceph-fetch
   :capf-function confdocs-web-capf
   :key-function confdocs-web-key))

(confdocs-register
 '(:id "exports"
   :match "/exports\\(?:\\.d/.*\\)?\\'"
   :url "https://man7.org/linux/man-pages/man5/exports.5.html"
   :url-fetcher confdocs-exports-fetch
   :capf-function confdocs-exports-capf
   :key-function confdocs-exports-key))

(confdocs-register
 '(:id "nfs.conf"
   :match "/nfs\\.conf\\'"
   :url "https://man7.org/linux/man-pages/man5/nfs.conf.5.html"
   :url-fetcher confdocs-nfsconf-fetch
   :capf-function confdocs-nfsconfdocs
   :key-function confdocs-nfsconf-key
   :doc-function confdocs-nfsconf-doc
   :doc-source-function confdocs-nfsconf-source))

(confdocs-register
 '(:id "smb.conf"
   :match "/smb\\.conf\\'"
   :versions (("4.22" . "https://www.samba.org/samba/docs/4.22/man-html/smb.conf.5.html")
              ("4.21" . "https://www.samba.org/samba/docs/4.21/man-html/smb.conf.5.html")
              ("4.20" . "https://www.samba.org/samba/docs/4.20/man-html/smb.conf.5.html"))
   :default-version "4.22"
   :url "https://www.samba.org/samba/docs/4.22/man-html/smb.conf.5.html"
   :url-fetcher confdocs-samba-fetch
   :capf-function confdocs-samba-capf
   :key-function confdocs-samba-key))

(confdocs-register
 '(:id "sudoers"
   :match "/sudoers\\(?:\\.d/.*\\)?\\'"
   :man ("sudoers" 5)
   :remote-man "https://linux.die.net/man/5/sudoers"
   :directive-parser confdocs-sudoers-parse
   :grammar-parser confdocs-sudoers-parse-grammar
   :section-parser confdocs-sudoers-parse-sections
   :capf-function confdocs-sudoers-capf
   :key-function confdocs-sudoers-key
   :doc-function confdocs-sudoers-doc))

;;; Additional RHEL-oriented profiles ---------------------------------------
(defun confdocs--register-simple (spec)
  "Register a simple man-page profile from SPEC.
SPEC is (ID MATCH MAN-PAGE REMOTE-MAN)."
  (let ((id (nth 0 spec))
        (match (nth 1 spec))
        (man (nth 2 spec))
        (remote (nth 3 spec)))
    (confdocs-register
     (list :id id
           :match match
           :man (and man (list man "5"))
           :man-source t
           :remote-man remote
           :directive-parser #'confdocs-generic-roff-parse
           :fallback-parser #'confdocs-generic-man-parse))))

(dolist (spec
         '(
           ;; Tier S
           ("sudo.conf" "/sudo\\.conf\\'" "sudo.conf" "https://man7.org/linux/man-pages/man5/sudo.conf.5.html")
           ("journald.conf" "/journald\\.conf\\'" "journald.conf" nil)
           ("resolved.conf" "/resolved\\.conf\\'" "resolved.conf" nil)
           ("logind.conf" "/logind\\.conf\\'" "logind.conf" nil)
           ("timesyncd.conf" "/timesyncd\\.conf\\'" "timesyncd.conf" nil)
           ("coredump.conf" "/coredump\\.conf\\'" "coredump.conf" nil)
           ("oomd.conf" "/oomd\\.conf\\'" "oomd.conf" nil)
           ("dnf.conf" "/dnf/dnf\\.conf\\'\\|/dnf\\.conf\\'" "dnf.conf" "https://man7.org/linux/man-pages/man5/dnf.conf.5.html")
           ("repo" "/yum\\.repos\\.d/.*\\.repo\\'" "yum.conf" "https://linux.die.net/man/5/yum.conf")
           ("limits.conf" "/security/limits\\.conf\\'\\|/security/limits\\.d/" "limits.conf" "https://linux.die.net/man/5/limits.conf")
           ("login.defs" "/login\\.defs\\'" "login.defs" "https://linux.die.net/man/5/login.defs")
           ("sysctl.conf" "/sysctl\\.conf\\'\\|/sysctl\\.d/.*\\.conf\\'" "sysctl.conf" "https://linux.die.net/man/5/sysctl.conf")

           ;; Tier A: network/identity/security
           ("NetworkManager.conf" "/NetworkManager/.*\\.conf\\'" "NetworkManager.conf" nil)
           ("nmconnection" "/NetworkManager/system-connections/.*\\.nmconnection\\'" "nm-settings-keyfile" nil)
           ("ifcfg" "/sysconfig/network-scripts/ifcfg-" "nm-settings-ifcfg-rh" nil)
           ("sssd.conf" "/sssd/sssd\\.conf\\'" "sssd.conf" "https://linux.die.net/man/5/sssd.conf")
           ("krb5.conf" "/krb5\\.conf\\'" "krb5.conf" "https://linux.die.net/man/5/krb5.conf")
           ("pam.d" "/pam\\.d/" "pam.conf" "https://linux.die.net/man/5/pam.conf")
           ("faillock.conf" "/security/faillock\\.conf\\'" "faillock.conf" "https://linux.die.net/man/5/faillock.conf")
           ("pwquality.conf" "/security/pwquality\\.conf\\'" "pwquality.conf" "https://linux.die.net/man/5/pwquality.conf")
           ("pam_env.conf" "/security/pam_env\\.conf\\'" "pam_env.conf" "https://linux.die.net/man/5/pam_env.conf")
           ("pam_mount.conf" "/security/pam_mount\\.conf" "pam_mount.conf" "https://linux.die.net/man/5/pam_mount.conf")
           ("subuid" "/subuid\\'" "subuid" "https://linux.die.net/man/5/subuid")
           ("subgid" "/subgid\\'" "subgid" "https://linux.die.net/man/5/subgid")

           ;; Tier A: storage
           ("nfsmount.conf" "/nfsmount\\.conf\\'" "nfsmount.conf" "https://linux.die.net/man/5/nfsmount.conf")
           ("idmapd.conf" "/idmapd\\.conf\\'" "idmapd.conf" "https://linux.die.net/man/5/idmapd.conf")
           ("auto.master" "/auto\\.master\\'" "auto.master" "https://linux.die.net/man/5/auto.master")
           ("autofs.conf" "/autofs\\.conf\\'" "autofs.conf" "https://man7.org/linux/man-pages/man5/autofs.conf.5.html")
           ("lvm.conf" "/lvm/lvm\\.conf\\'" "lvm.conf" "https://linux.die.net/man/5/lvm.conf")
           ("multipath.conf" "/multipath\\.conf\\'" "multipath.conf" "https://linux.die.net/man/5/multipath.conf")
           ("kdump.conf" "/kdump\\.conf\\'" "kdump.conf" "https://linux.die.net/man/5/kdump.conf")
           ("dracut.conf" "/dracut\\.conf\\'\\|/dracut\\.conf\\.d/" "dracut.conf" "https://linux.die.net/man/5/dracut.conf")

           ;; Tier A: logging/audit
           ("rsyslog.conf" "/rsyslog\\.conf\\'\\|/rsyslog\\.d/" "rsyslog.conf" "https://linux.die.net/man/5/rsyslog.conf")
           ("logrotate.conf" "/logrotate\\.conf\\'\\|/logrotate\\.d/" "logrotate.conf" "https://man7.org/linux/man-pages/man5/logrotate.conf.5.html")
           ("crontab" "/crontab\\'\\|/cron\\.d/" "crontab" "https://man7.org/linux/man-pages/man5/crontab.5.html")
           ("anacrontab" "/anacrontab\\'" "anacrontab" "https://linux.die.net/man/5/anacrontab")
           ("auditd.conf" "/audit/auditd\\.conf\\'" "auditd.conf" "https://man7.org/linux/man-pages/man5/auditd.conf.5.html")

           ;; Tier A: system/security
           ("firewalld.conf" "/firewalld/firewalld\\.conf\\'" "firewalld.conf" nil)
           ("selinux_config" "/selinux/config\\'" "selinux_config" "https://linux.die.net/man/5/selinux_config")
           ("udev" "/udev/rules\\.d/.*\\.rules\\'" "udev" "https://linux.die.net/man/7/udev")
           ("tuned.conf" "/tuned/.*\\.conf\\'" "tuned.conf" nil)

           ;; Tier B
           ("named.conf" "/named\\.conf\\'\\|/named/.*\\.conf\\'" "named.conf" nil)
           ("dhcpd.conf" "/dhcpd\\.conf\\'" "dhcpd.conf" "https://linux.die.net/man/5/dhcpd.conf")
           ("dovecot.conf" "/dovecot\\.conf\\'\\|/dovecot/conf\\.d/" "dovecot.conf" "https://linux.die.net/man/5/dovecot.conf")
           ("snmpd.conf" "/snmp/snmpd\\.conf\\'" "snmpd.conf" "https://linux.die.net/man/5/snmpd.conf")
           ("squid.conf" "/squid/squid\\.conf\\'" "squid.conf" "https://linux.die.net/man/5/squid.conf")
           ("vsftpd.conf" "/vsftpd\\.conf\\'" "vsftpd.conf" "https://linux.die.net/man/5/vsftpd.conf")
           ;; Tier C
           ("containers-registries" "/containers/registries\\.conf\\'" "containers-registries.conf" nil)
           ("containers-storage" "/containers/storage\\.conf\\'" "containers-storage.conf" nil)))
  (confdocs--register-simple spec))

;; named.conf has a block-oriented grammar and an HTML reference manual
;; rather than a man page; replace the simple profile above.
(confdocs-register
 '(:id "named.conf"
   :match "/named\\.conf\\'\\|/named/.*\\.conf\\'"
   :url "https://bind9.readthedocs.io/en/stable/reference.html"
   :url-fetcher confdocs-bind-fetch
   :capf-function confdocs-bind-capf
   :key-function confdocs-bind-key
   :doc-function confdocs-bind-doc
   :doc-source-function confdocs-bind-source))

(defun confdocs-nfs--flush (current body out)
  "Append BODY documentation for CURRENT option names to OUT."
  (when current
    (let ((doc (confdocs--clean
                (confdocs--format-body (nreverse body)))))
      (when (and doc (not (string-empty-p doc)))
        (dolist (name current)
          (unless (assoc name out)
            (push (cons name doc) out))))))
  out)

(defun confdocs-nfs-parse (text)
  "Parse NFS mount option definitions from formatted man TEXT.
Handles headings such as \"soft / hard\" and \"timeo=n\"."
  (let ((lines (split-string (or text "") "\n"))
        (current nil)
        (body nil)
        out)
    (dolist (line lines)
      (cond
       ((string-match
         "^       \\([a-z][a-z0-9_]*\\)\\(?:=[^ \t/]+\\)?\\(?:[ \t]*/[ \t]*\\([a-z][a-z0-9_]*\\)\\)?[ \t]*$"
         line)
        (setq out (confdocs-nfs--flush current body out))
        (setq body nil
              current (list (match-string 1 line)))
        (when (match-string 2 line)
          (push (match-string 2 line) current))
        (setq current (nreverse current)))
       ((and current (string-match "^           \\(.*\\)$" line))
        (push (match-string 1 line) body))
       ((and current (string-match "^[ \t]*$" line))
        (push "" body))
       ((and current (not (string-match "^[ \t]" line)))
        (setq out (confdocs-nfs--flush current body out))
        (setq current nil body nil))))
    (setq out (confdocs-nfs--flush current body out))
    (nreverse out)))

(defun confdocs-nfs--heading-names (heading)
  "Return option names from an NFS HTML heading fragment HEADING."
  (let ((case-fold-search nil)
        names)
    (with-temp-buffer
      (insert heading)
      (goto-char (point-min))
      (while (re-search-forward "<b>\\([^<\n]+\\)</b>" nil t)
        (let* ((text (confdocs--html-text (match-string 1)))
               (name (car (split-string text "[=/[:space:]]+" t))))
          (when (and name (string-match-p "\\`[a-z][a-z0-9_]*\\'" name))
            (push name names)))))
    (nreverse names)))

(defun confdocs-nfs-remote-parse (html)
  "Parse NFS mount options from linux.die.net nfs(5) HTML."
  (with-temp-buffer
    (insert (confdocs--decode-html (or html "")))
    (goto-char (point-min))
    (let (out)
      (while (re-search-forward "\\(?:<dt>\\|<p>\\)[ \t]*<b>[^<\n]+</b>[^\n]*" nil t)
        (let* ((heading (match-string 0))
               (start (match-end 0))
               (names (confdocs-nfs--heading-names heading))
               (next (save-excursion
                       (if (re-search-forward
                            "\\(?:<dt>\\|<p>\\)[ \t]*<b>[^<\n]+</b>[^\n]*\\|<h2"
                            nil t)
                           (match-beginning 0)
                         (point-max))))
               (doc (confdocs--html-text
                     (buffer-substring-no-properties start next))))
          (when (and names doc (not (string-empty-p doc)))
            (dolist (name names)
              (unless (assoc name out)
                (push (cons name doc) out))))))
      (nreverse out))))

(defun confdocs-faillock--options-text (text)
  "Return the OPTIONS section of faillock.conf man TEXT."
  (let ((start (string-match "^OPTIONS[ \t]*$" text)))
    (when start
      (let ((end (string-match "^[A-Z][A-Z ]+[ \t]*$" text (match-end 0))))
        (substring text start (or end (length text)))))))

(defun confdocs-faillock-parse (text)
  "Parse faillock.conf options from formatted man TEXT."
  (confdocs-generic-man-parse
   (or (confdocs-faillock--options-text text) text)))

(defun confdocs-faillock-remote-parse (html)
  "Parse faillock.conf options from remote man HTML."
  (let ((start (string-match "id=\"OPTIONS\"" (or html ""))))
    (if start
        (let* ((end (string-match "id=\"EXAMPLES\"" html start))
               (section (substring html start (or end (length html))))
               (text (confdocs--html-pre-text section)))
          (if text
              (confdocs-generic-man-parse text)
            (confdocs-faillock-parse (confdocs--html-all-pre-text html))))
      (confdocs-faillock-parse (confdocs--html-all-pre-text html)))))

(confdocs-register
 '(:id "nfsmount.conf"
   :match "/nfsmount\\.conf\\'"
   :man ("nfs" 5)
   :remote-man "https://linux.die.net/man/5/nfs"
   :remote-man-parser confdocs-nfs-remote-parse
   :directive-parser confdocs-nfs-parse))

(confdocs-register
 '(:id "faillock.conf"
   :match "/security/faillock\\.conf\\'"
   :man ("faillock.conf" 5)
   :remote-man "https://man7.org/linux/man-pages/man5/faillock.conf.5.html"
   :remote-man-parser confdocs-faillock-remote-parse
   :directive-parser confdocs-faillock-parse))

(confdocs-register
 '(:id "sssd.conf"
   :match "/sssd\\.conf\\'"
   :url "https://linux.die.net/man/5/sssd.conf"
   :url-fetcher confdocs-sssd-fetch
   :capf-function confdocs-sssd-capf
   :key-function confdocs-sssd-key
   :doc-function confdocs-sssd-doc
   :doc-source-function confdocs-sssd-source))

;; systemd unit files are a multi-page documentation family.
(confdocs-register
 '(:id "systemd-unit"
   :match "/systemd/.*\\.\\(service\\|timer\\|socket\\|mount\\|automount\\|path\\|slice\\|scope\\|target\\|swap\\|device\\)\\'"
   :man-pages (("systemd.unit" 5) ("systemd.service" 5) ("systemd.exec" 5)
               ("systemd.kill" 5) ("systemd.resource-control" 5)
               ("systemd.timer" 5) ("systemd.socket" 5) ("systemd.mount" 5)
               ("systemd.automount" 5) ("systemd.path" 5)
               ("systemd.slice" 5) ("systemd.scope" 5) ("systemd.target" 5)
               ("systemd.swap" 5) ("systemd.device" 5))
   :directive-parser confdocs-generic-man-parse))

(confdocs--register-simple
 '("postfix-main" "/postfix/main\\.cf\\'" "postconf" "https://linux.die.net/man/5/postconf"))
(confdocs--register-simple
 '("postfix-master" "/postfix/master\\.cf\\'" "master" "https://man7.org/linux/man-pages/man5/master.5.html"))
(confdocs--register-simple
 '("unbound.conf" "/unbound\\.conf\\'" "unbound.conf" "https://linux.die.net/man/5/unbound.conf"))
(confdocs--register-simple
 '("redis.conf" "/redis\\.conf\\'" "redis.conf" "https://linux.die.net/man/5/redis.conf"))
(defun confdocs-fstab-parse (text)
  "Parse fstab(5) field documentation."
  (let ((lines (split-string text "\n"))
        (current nil)
        (body nil)
        (out nil))
    (cl-labels
        ((flush ()
           (when current
             (let ((doc (confdocs--clean
                         (confdocs--format-body (nreverse body)))))
               (when (and doc (not (string-empty-p doc)))
                 (push (cons current doc) out))))
           (setq current nil body nil)))
      (dolist (line lines)
        (cond
         ((string-match "^   The \\([a-z]+\\) field (\\([a-z_]+\\))\\." line)
          (flush)
          (setq current (match-string 2 line)))
         ((and current (string-match "^       \\(.*\\)$" line))
          (push (match-string 1 line) body))
         ((and current (string-match "^[ \t]*$" line))
          (push "" body))
         ((and current (string-match "^   [A-Z].*" line))
          (flush))))
      (flush))
    (nreverse out)))

(defconst confdocs-fstab-fields
  ["fs_spec" "fs_file" "fs_vfstype" "fs_mntops" "fs_freq" "fs_passno"])

(defun confdocs-fstab--field-info ()
  "Return (INDEX START END) for the fstab field at point, or nil."
  (let ((pos (point)))
    (save-excursion
      (beginning-of-line)
      (unless (looking-at "[ \t]*#")
        (let ((line-end (line-end-position))
            (index 0)
            result)
        (while (< (point) line-end)
          (skip-chars-forward " \t" line-end)
          (unless (>= (point) line-end)
            (setq index (1+ index))
            (let ((start (point)))
              (skip-chars-forward "^ \t" line-end)
              (when (and (>= pos start) (<= pos (point)))
                  (setq result (list index start (point)))))))
          result)))))

(defun confdocs-fstab-key ()
  "Return the fstab field name at point."
  (when-let* ((info (confdocs-fstab--field-info)))
    (aref confdocs-fstab-fields (1- (nth 0 info)))))

(defconst confdocs-fstab-fs-types
  '("ext4" "ext3" "xfs" "btrfs" "vfat" "ntfs" "ntfs3" "f2fs"
    "tmpfs" "swap" "nfs" "nfs4" "cifs" "iso9660" "udf" "squashfs"
    "proc" "sysfs" "devtmpfs" "none"))

(defconst confdocs-fstab-mount-options
  '("defaults" "rw" "ro" "auto" "noauto" "user" "nouser" "owner"
    "group" "exec" "noexec" "suid" "nosuid" "dev" "nodev"
    "sync" "async" "dirsync" "atime" "noatime" "relatime"
    "strictatime" "lazytime" "nodiratime" "remount" "bind" "rbind"
    "move" "x-systemd.automount" "x-systemd.device-timeout"
    "x-systemd.requires" "x-systemd.after" "comment"))

(defun confdocs-fstab--value-bounds (start end)
  "Return comma-separated value bounds within field START..END at point."
  (let ((pos (point))
        (seg-start start)
        (seg-end end))
    (save-excursion
      (goto-char start)
      (while (search-forward "," pos t)
        (setq seg-start (point))))
    (save-excursion
      (goto-char pos)
      (when (search-forward "," end t)
        (setq seg-end (1- (point)))))
    (save-excursion
      (goto-char seg-start)
      (skip-chars-forward " \t")
      (setq seg-start (point)))
    (save-excursion
      (goto-char seg-end)
      (skip-chars-backward " \t")
      (setq seg-end (point)))
    (list seg-start seg-end)))

(defun confdocs-fstab-capf ()
  "Complete fstab filesystem types, mount options, and dump/pass values."
  (when-let* ((info (confdocs-fstab--field-info)))
    (let* ((index (nth 0 info))
           (start (nth 1 info))
           (end (nth 2 info))
           (candidates
            (pcase index
              (3 confdocs-fstab-fs-types)
              (4 confdocs-fstab-mount-options)
              (5 '("0" "1"))
              (6 '("0" "1" "2")))))
      (when candidates
        (when (= index 4)
          (let ((bounds (confdocs-fstab--value-bounds start end)))
            (setq start (nth 0 bounds)
                  end (nth 1 bounds))))
        (list :beg start :end end :candidates candidates)))))

(defun confdocs-fstab-search (key)
  "Return the man-page search string for fstab field KEY."
  (format "(%s)" key))


(confdocs-register
 '(:id "fstab"
   :match "/fstab\\'"
   :man ("fstab" 5)
   :remote-man "https://linux.die.net/man/5/fstab"
   :directive-parser confdocs-fstab-parse
   :capf-function confdocs-fstab-capf
   :key-function confdocs-fstab-key
   :search-function confdocs-fstab-search))
(defun confdocs-chrony-parse (text)
  "Parse chrony.conf(5) directives."
  (let ((lines (split-string text "\n"))
        (current nil)
        (body nil)
        (out nil))
    (cl-labels
        ((flush ()
           (when current
             (let ((doc (confdocs--clean
                         (confdocs--format-body (nreverse body)))))
               (when (and doc (not (string-empty-p doc))
                          (not (assoc current out)))
                 (push (cons current doc) out))))
           (setq current nil body nil)))
      (dolist (line lines)
        (cond
         ;; Directive at 11 spaces, optionally followed by arguments.
         ((string-match "^           \\([a-z][a-z0-9_]*\\)\\([ \t].*\\)?$" line)
          (flush)
          (setq current (match-string 1 line))
          (when (match-string 2 line)
            (push (string-trim (match-string 2 line)) body)))
         ;; Description continuation at 11 or 15 spaces.
         ((and current (string-match "^           \\{1,\\}\\(.*\\)$" line))
          (push (match-string 1 line) body))
         ((and current (string-match "^[ \t]*$" line))
          (push "" body))
         ((and current (string-match "^   [A-Z][A-Za-z ]+$" line))
          (flush))
         ((and current (string-match "^[A-Z][A-Z ]+$" line))
          (flush))))
      (flush))
    (nreverse out)))

(defun confdocs--man-source-text (page)
  "Return raw roff source for PAGE, or nil.
When `confdocs--man-directory` is remote, fetch it on that host."
  (with-temp-buffer
    (let ((default-directory (or confdocs--man-directory default-directory))
          (coding-system-for-read 'utf-8))
      (process-file confdocs-man-command nil t nil "-w"
                    (format "%s" (nth 1 page)) (nth 0 page))
      (let* ((lines (split-string (buffer-string) "\n"))
             (raw-path (cl-find-if
                        (lambda (s) (string-match-p "^/" s))
                        lines))
             (remote (file-remote-p default-directory))
             (path (and raw-path
                        (if (and remote (not (file-remote-p raw-path)))
                            (concat remote raw-path)
                          raw-path))))
        (when (and path (file-exists-p path))
          (let ((suffix (file-name-extension raw-path)))
            (with-temp-buffer
              (let ((default-directory default-directory))
                (if (member suffix '("gz" "bz2" "xz"))
                    (let ((prog (pcase suffix
                                  ("gz" "gzip") ("bz2" "bzip2") ("xz" "xz"))))
                      (process-file prog nil t nil "-dc" raw-path))
                  (insert-file-contents path)))
              (buffer-string))))))))


(defun confdocs--roff-clean (s)
  "Strip basic roff escapes from S."
  (setq s (or s ""))
  (setq s (replace-regexp-in-string "\\\\f[BPIR]" "" s))
  (setq s (replace-regexp-in-string "\\\\m\\[[^]]*\\]" "" s))
  (setq s (replace-regexp-in-string "\\\\s[-+]?[0-9]+" "" s))
  (setq s (replace-regexp-in-string "\\\\[udc]" "" s))
  (setq s (replace-regexp-in-string "\\\\[hvN]'[^']*'" "" s))
  (setq s (replace-regexp-in-string "\\\\ " " " s))
  (setq s (replace-regexp-in-string "\\\\~" " " s))
  (setq s (replace-regexp-in-string "\\\\\\(cqs\\|cq\\)" "'" s))
  (setq s (replace-regexp-in-string "\\\\\\(em\\)" "—" s))
  (setq s (replace-regexp-in-string "\\\\-" "-" s))
  (setq s (replace-regexp-in-string "\\\\&" "" s))
  s)

(defun confdocs-chrony-source-parse (text)
  "Parse chrony.conf directives from roff source TEXT."
  (let ((depth 0)
        (in-directives nil)
        (current nil)
        (body nil)
        (out nil))
    (cl-labels
        ((flush ()
           (when current
             (let ((doc (confdocs--clean
                         (confdocs--format-body (nreverse body)))))
               (when (and doc (not (string-empty-p doc))
                          (not (assoc current out)))
                 (push (cons current doc) out))))
           (setq current nil body nil)))
      (dolist (line (split-string (or text "") "\n"))
        (cond
         ((string-match "^\\.SH[ \t]+\"?DIRECTIVES\"?[ \t]*$" line)
          (setq in-directives t))
         ((string-match "^\\.SH " line)
          (flush) (setq in-directives nil))
         ((string-match "^\\.RS" line)
          (setq depth (1+ depth)))
         ((string-match "^\\.RE" line)
          (setq depth (max 0 (1- depth))))
         ((and in-directives current (string-match "^\\.sp" line))
          (push "" body))
         ((and in-directives (= depth 0)
               (string-match "^\\\\fB\\([a-z][a-z0-9_]*\\)\\\\fP\\(.*\\)$" line))
          (flush)
          (setq current (match-string 1 line))
          (let ((rest (confdocs--roff-clean (match-string 2 line))))
            (when (not (string-empty-p (string-trim rest)))
              (push rest body))))
         ((and in-directives current
               (not (string-match "^\\." line))
               (not (string-match "^[ \t]*$" line)))
          (push (confdocs--roff-clean line) body))
         ((and in-directives current (string-match "^[ \t]*$" line))
          (push "" body))))
      (flush))
    (nreverse out)))

(confdocs-register
 '(:id "chrony.conf"
   :match "/chrony\\.conf\\'"
   :man ("chrony.conf" 5)
   :man-source t
   :source-parser confdocs-chrony-source-parse
   :remote-man "https://linux.die.net/man/5/chrony.conf"
   :directive-parser confdocs-chrony-source-parse
   :fallback-parser confdocs-chrony-parse))

(defconst confdocs-limits-fields
  '(("<domain>" . "A username, a group name prefixed with @, a wildcard *, or a %group entry.")
    ("<type>" . "The limit type: soft, hard, or - for both.")
    ("<item>" . "The resource to limit, for example nofile, nproc, or memlock.")
    ("<value>" . "The limit value: a number, unlimited, infinity, or -1."))
  "limits.conf field documentation.")

(defconst confdocs-limits-items
  '(("core" . "Maximum size of core files.")
    ("data" . "Maximum data segment size.")
    ("fsize" . "Maximum file size.")
    ("memlock" . "Maximum locked-in-memory address space.")
    ("nofile" . "Maximum number of open file descriptors.")
    ("rss" . "Maximum resident set size.")
    ("stack" . "Maximum stack size.")
    ("cpu" . "Maximum CPU time in minutes.")
    ("nproc" . "Maximum number of processes.")
    ("as" . "Maximum address space.")
    ("maxlogins" . "Maximum number of logins for this user.")
    ("maxsyslogins" . "Maximum number of logins on the system.")
    ("priority" . "Priority to run user processes with.")
    ("locks" . "Maximum number of file locks.")
    ("sigpending" . "Maximum number of pending signals.")
    ("msgqueue" . "Maximum bytes in POSIX message queues.")
    ("nice" . "Maximum nice priority allowed.")
    ("rtprio" . "Maximum real-time priority."))
  "limits.conf item documentation.")

(defun confdocs-limits-docs ()
  "Return the limits.conf documentation alist."
  (append confdocs-limits-fields confdocs-limits-items
          '(("soft" . "Soft limit, enforced by the kernel.")
            ("hard" . "Hard limit, the ceiling for soft limits.")
            ("-" . "Set both the soft and hard limit.")
            ("unlimited" . "No limit.")
            ("infinity" . "No limit."))))

(defun confdocs-limits-parse (_text)
  "Return limits.conf field and item documentation."
  (confdocs-limits-docs))

(defun confdocs-limits-remote-parse (_html)
  "Return limits.conf documentation from remote man HTML."
  (confdocs-limits-docs))

(defun confdocs-limits--field-info ()
  "Return (INDEX START END) for the limits.conf field at point."
  (let ((pos (point)))
    (save-excursion
      (beginning-of-line)
      (unless (looking-at "[ \t]*#")
        (let ((line-end (line-end-position))
              (index 0)
              result)
          (while (< (point) line-end)
            (skip-chars-forward " \t" line-end)
            (unless (>= (point) line-end)
              (setq index (1+ index))
              (let ((start (point)))
                (skip-chars-forward "^ \t" line-end)
                (when (and (>= pos start) (<= pos (point)))
                  (setq result (list index start (point)))))))
          result)))))

(defun confdocs-limits-key ()
  "Return the limits.conf token at point."
  (when-let* ((info (confdocs-limits--field-info)))
    (let ((start (nth 1 info))
          (end (nth 2 info)))
      (let ((token (string-trim (buffer-substring-no-properties start end))))
        (if (string-empty-p token)
            (pcase (nth 0 info)
              (1 "<domain>") (2 "<type>") (3 "<item>") (4 "<value>"))
          token)))))

(defun confdocs-limits-capf ()
  "Complete limits.conf type, item, and value fields."
  (when-let* ((info (confdocs-limits--field-info)))
    (let* ((index (nth 0 info))
           (start (nth 1 info))
           (end (nth 2 info))
           (cands (pcase index
                    (2 '("soft" "hard" "-"))
                    (3 (mapcar #'car confdocs-limits-items))
                    (4 '("unlimited" "infinity" "-1")))))
      (when cands
        (list :beg start :end end :candidates cands)))))

(confdocs-register
 '(:id "limits.conf"
   :match "/security/limits\\.conf\\'\\|/security/limits\\.d/"
   :man ("limits.conf" 5)
   :remote-man "https://linux.die.net/man/5/limits.conf"
   :remote-man-parser confdocs-limits-remote-parse
   :directive-parser confdocs-limits-parse
   :fallback-parser confdocs-limits-parse
   :capf-function confdocs-limits-capf
   :key-function confdocs-limits-key
   :search-function identity))
(defun confdocs--sysctl-walk (dir prefix)
  "Collect sysctl keys under DIR with PREFIX."
  (let (out)
    (dolist (file (directory-files dir t "\\`[^.]"))
      (let ((name (file-name-nondirectory file)))
        (if (file-directory-p file)
            (setq out (append (confdocs--sysctl-walk
                               file (concat prefix name "."))
                              out))
          (push (cons (concat prefix name)
                      (format "Kernel sysctl parameter; see /proc/sys/%s"
                              (replace-regexp-in-string
                               "\\." "/" (concat prefix name))))
                out))))
    out))

(defun confdocs--sysctl-proc-docs (text)
  "Extract /proc/sys path descriptions from proc(5) TEXT."
  (let ((lines (split-string text "\n"))
        (current nil)
        (body nil)
        (out nil))
    (cl-labels
        ((flush ()
           (when current
             (let ((doc (confdocs--clean
                         (confdocs--format-body (nreverse body)))))
               (when (and doc (not (string-empty-p doc))
                          (not (assoc current out)))
                 (push (cons current doc) out))))
           (setq current nil body nil)))
      (dolist (line lines)
        (cond
         ((string-match "^[ \t]*\\(/proc/sys/[A-Za-z0-9_./-]+\\)" line)
          (flush)
          (setq current (replace-regexp-in-string
                         "/" "." (substring (match-string 1 line) 10))
                body nil))
         ((and current (string-match "^[ \t]+[^ \t/].*" line))
          (push (confdocs--roff-clean line) body))
         ((and current (string-match "^[ \t]*$" line))
          (push "" body))
         ((and current (string-match "^[A-Z][A-Z ]+[ \t]*$" line))
          (flush))))
      (flush))
    (nreverse out)))

(defun confdocs-sysctl-capf ()
  "CAPF for dotted sysctl keys."
  (when (and confdocs--enabled
             (not (nth 4 (syntax-ppss)))
             (save-excursion
               (beginning-of-line)
               (skip-chars-forward " \t")
               (let ((end (save-excursion
                            (skip-chars-forward "A-Za-z0-9_.-")
                            (point))))
                 (<= (point) end))))
    (list :beg (save-excursion
                 (beginning-of-line)
                 (skip-chars-forward " \t")
                 (point))
          :end (point)
          :candidates (mapcar #'car confdocs--docs))))

(defun confdocs-sysctl-key ()
  "Return the dotted sysctl key at point."
  (save-excursion
    (beginning-of-line)
    (when (looking-at "^[ \t]*\\([A-Za-z0-9_.-]+\\)")
      (match-string-no-properties 1))))

(defconst confdocs-sysctl-doc-pages
  '(("kernel" . "https://docs.kernel.org/admin-guide/sysctl/kernel.html")
    ("fs" . "https://www.kernel.org/doc/html/latest/admin-guide/sysctl/fs.html")
    ("net" . "https://docs.kernel.org/admin-guide/sysctl/net.html")
    ("net" . "https://docs.kernel.org/networking/ip-sysctl.html")
    ("vm" . "https://docs.kernel.org/admin-guide/sysctl/vm.html")
    ("user" . "https://docs.kernel.org/admin-guide/sysctl/user.html")
    ("debug" . "https://docs.kernel.org/admin-guide/sysctl/debug.html")
    ("dev" . "https://docs.kernel.org/admin-guide/sysctl/dev.html")
    ("abi" . "https://docs.kernel.org/admin-guide/sysctl/abi.html"))
  "Kernel sysctl documentation pages.")

(defun confdocs--dom-tag (node)
  (and (consp node) (car node)))
(defun confdocs--dom-children (node)
  (and (consp node) (cddr node)))
(defun confdocs--dom-text (node)
  (cond ((stringp node) node)
        ((consp node) (mapconcat #'confdocs--dom-text
                                 (confdocs--dom-children node) " "))
        (t "")))

(defun confdocs--sysctl-section-names (text page)
  "Extract lowercase sysctl components from heading TEXT for PAGE.
Headings such as \"aio-nr & aio-max-nr\" yield both names."
  (let* ((case-fold-search nil)
         (s (string-trim (replace-regexp-in-string "¶" "" text)))
         (s (replace-regexp-in-string
             "\\`[0-9]+\\(?:\\.[0-9]+\\)*\\.[ \t]+" "" s))
         (candidate
          (cond
           ((string-match (concat "/proc/sys/" (regexp-quote page)
                                  "/\\([A-Za-z0-9_.-]+\\)") s)
            (match-string 1 s))
           ((string-match
             "\\`\\([a-z0-9_.-]+\\(?:[ \t]*&[ \t]*[a-z0-9_.-]+\\)*\\)" s)
            (match-string 1 s)))))
    (when candidate
      (delete-dups
       (delq nil
             (mapcar
              (lambda (name)
                (let ((name (string-trim name)))
                  (when (string-match-p "\\`[a-z0-9_.-]+\\'" name)
                    name)))
              (split-string candidate "[ \t]*&[ \t]*" t)))))))

(defun confdocs--sysctl-dt-docs (section path)
  "Extract dt/dd sysctl entries under SECTION with PATH prefix."
  (let (out)
    (dolist (dl (confdocs--dom-children section))
      (when (eq (confdocs--dom-tag dl) 'dl)
        (let ((children (confdocs--dom-children dl)))
          (while children
            (when (eq (confdocs--dom-tag (car children)) 'dt)
              (let* ((term (confdocs--clean (confdocs--dom-text (car children))))
                     (name (car (split-string term "[ \t]+-[ \t]+" t)))
                     (dd (cadr children))
                     (doc (and dd (eq (confdocs--dom-tag dd) 'dd)
                               (confdocs--clean (confdocs--dom-text dd)))))
                (when (and name doc (not (string-empty-p name))
                           (not (string-empty-p doc)))
                  (push (cons (string-join (append path (list name)) ".") doc)
                        out))))
            (setq children (cdr children))))))
    (nreverse out)))

(defun confdocs--sysctl-direct-doc (section)
  "Return direct prose under SECTION, excluding child sections."
  (let (texts)
    (dolist (child (confdocs--dom-children section))
      (when (memq (confdocs--dom-tag child) '(p ul ol pre table dl))
        (let ((s (confdocs--clean (confdocs--dom-text child))))
          (when (and s (not (string-empty-p s)))
            (push s texts)))))
    (when texts
      (confdocs--format-body (nreverse texts)))))

(defun confdocs--sysctl-dom-walk (node path base page docs)
  "Walk DOM NODE under PATH/BASE/PAGE, accumulating DOCS."
  (if (eq (confdocs--dom-tag node) 'section)
      (let* ((heading (cl-find-if
                       (lambda (c)
                         (memq (confdocs--dom-tag c) '(h1 h2 h3)))
                       (confdocs--dom-children node)))
             (title (and heading
                         (string-trim (confdocs--dom-text heading))))
             (root (and title (string-match-p "Documentation for" title)))
             (names (and title (not root)
                         (confdocs--sysctl-section-names title page)))
             (paths (mapcar (lambda (name) (append path (list name)))
                            names))
             (new-path (or (car paths) path))
             (new-base (if (and title (string-match-p "/proc/sys/" title))
                           new-path base))
             (keys (mapcar (lambda (p) (string-join p ".")) paths))
             (doc (and keys (confdocs--sysctl-direct-doc node))))
        (dolist (key keys)
          (when (and key doc (not (string-empty-p doc))
                     (not (assoc key docs)))
            (push (cons key doc) docs)))
        (when keys
          (dolist (pair (confdocs--sysctl-dt-docs
                         node (or new-base new-path)))
            (unless (assoc (car pair) docs)
              (push pair docs))))
        (dolist (child (confdocs--dom-children node))
          (when (consp child)
            (setq docs (confdocs--sysctl-dom-walk
                        child new-path new-base page docs)))))
    (dolist (child (confdocs--dom-children node))
      (when (consp child)
        (setq docs (confdocs--sysctl-dom-walk
                    child path base page docs)))))
  docs)

(defun confdocs-sysctl-html-parse (html page)
  "Parse sysctl keys and docs from HTML for PAGE."
  (let* ((dom (with-temp-buffer
                (insert (or html ""))
                (libxml-parse-html-region (point-min) (point-max))))
         (docs (confdocs--sysctl-dom-walk dom (list page) nil page nil)))
    (nreverse docs)))

(defun confdocs-sysctl-fetch (_profile callback)
  "Fetch kernel sysctl documentation pages and merge them into /proc keys."
  (let ((docs (copy-sequence (confdocs--sysctl-walk "/proc/sys" ""))))
    (cl-labels
        ((next (pages)
           (if (null pages)
               (funcall callback docs nil)
             (let* ((page (car pages))
                    (prefix (car page))
                    (url (cdr page)))
               (confdocs--fetch-url
                url
                (lambda (html err)
                  (unless err
                    (dolist (pair (confdocs-sysctl-html-parse html prefix))
                      (setf (alist-get (car pair) docs nil nil #'string=)
                            (cdr pair))))
                  (next (cdr pages))))))))
      (next confdocs-sysctl-doc-pages))))

(defun confdocs-sysctl-parse (text)
  "Return sysctl keys from /proc/sys, enriched by proc(5) TEXT."
  (let ((keys (confdocs--sysctl-walk "/proc/sys" ""))
        (proc-docs (confdocs--sysctl-proc-docs (or text ""))))
    (mapcar
     (lambda (pair)
       (cons (car pair)
             (or (cdr (assoc (car pair) proc-docs))
                 (cdr pair))))
     keys)))

(defun confdocs-sysctl-url (key)
  "Return the kernel documentation URL for sysctl KEY."
  (let ((prefix (car (split-string key "\\."))))
    (pcase prefix
      ("net" (if (string-prefix-p "net.ipv4." key)
                 "https://docs.kernel.org/networking/ip-sysctl.html"
               "https://docs.kernel.org/admin-guide/sysctl/net.html"))
      ("fs" "https://www.kernel.org/doc/html/latest/admin-guide/sysctl/fs.html")
      ("vm" "https://docs.kernel.org/admin-guide/sysctl/vm.html")
      ("user" "https://docs.kernel.org/admin-guide/sysctl/user.html")
      ("debug" "https://docs.kernel.org/admin-guide/sysctl/debug.html")
      ("dev" "https://docs.kernel.org/admin-guide/sysctl/dev.html")
      ("abi" "https://docs.kernel.org/admin-guide/sysctl/abi.html")
      (_ "https://docs.kernel.org/admin-guide/sysctl/kernel.html"))))

(defun confdocs-sysctl-search (key)
  "Return the leaf sysctl name for KEY in kernel documentation."
  (car (last (split-string key "\\."))))


(confdocs-register
 '(:id "sysctl.conf"
   :match "/sysctl\\.conf\\'\\|/sysctl\\.d/.*\\.conf\\'"
   :url "https://docs.kernel.org/admin-guide/sysctl/kernel.html"
   :url-fetcher confdocs-sysctl-fetch
   :url-function confdocs-sysctl-url
   :capf-function confdocs-sysctl-capf
   :key-function confdocs-sysctl-key
   :search-function confdocs-sysctl-search))

(defun confdocs-nm-section-parser (text)
  "Parse NetworkManager.conf man page into SECTION -> key alist."
  (let ((lines (split-string text "\n"))
        (section nil)
        (current nil)
        (body nil)
        (out nil))
    (cl-labels
        ((flush ()
           (when (and section current)
             (let ((doc (confdocs--clean
                         (confdocs--format-body (nreverse body)))))
               (when (and doc (not (string-empty-p doc)))
                 (let ((entry (assoc section out)))
                   (if entry
                       (unless (assoc current (cdr entry))
                         (setcdr entry (cons (cons current doc) (cdr entry))))
                     (push (cons section (list (cons current doc))) out))))))
           (setq current nil body nil)))
      (dolist (line lines)
        (let* ((trim (string-trim line))
               (indent (- (length line) (length (string-trim-left line)))))
          (cond
           ((string-suffix-p " SECTION" trim)
            (flush)
            (setq section (downcase (substring trim 0 (- (length trim) 8)))))
           ((string= trim "PLUGINS")
            (flush) (setq section nil))
           ((and section (= indent 7)
                 (string-match-p "\\`[A-Za-z0-9_][A-Za-z0-9_.-]*\\'" trim))
            (flush)
            (setq current trim))
           ((and section current (>= indent 8) (not (string-empty-p trim)))
            (push trim body))
           ((and section current (string-empty-p trim))
            (push "" body)))))
      (flush))
    (nreverse out)))

(defun confdocs-nm-section-at-point ()
  "Return the NetworkManager INI section at point."
  (save-excursion
    (when (re-search-backward "^\\[\\([^]]+\\)\\]" nil t)
      (downcase (match-string 1)))))

(defun confdocs-nm-capf ()
  "Section-aware completion for NetworkManager.conf."
  (when (and confdocs--enabled
             (not (nth 4 (syntax-ppss)))
             (not (looking-at-p "^[ \t]*[#;]")))
    (let* ((bol (save-excursion (beginning-of-line) (point)))
           (before (buffer-substring-no-properties bol (point))))
      (cond
       ;; Section header.
       ((string-match "^[ \t]*\\[\\([A-Za-z0-9_.-]*\\)$" before)
        (list :beg (+ bol (match-beginning 1))
              :end (point)
              :candidates (mapcar #'car confdocs--sections)))
       ;; Key or value line.
       ((not (string-match-p "=" before))
        (let ((section (or (confdocs-nm-section-at-point) "main"))
              (start (save-excursion
                       (beginning-of-line)
                       (skip-chars-forward " \t")
                       (point))))
          (list :beg start
                :end (point)
                :candidates
                (mapcar #'car
                        (or (cdr (assoc section confdocs--sections))
                            confdocs--docs)))))))))

(confdocs-register
 '(:id "NetworkManager.conf"
   :match "/NetworkManager/\\(?:NetworkManager\\.conf\\|conf\\.d/[^/]+\\.conf\\|dispatcher\\.d/[^/]+\\.conf\\)\\'"
   :man ("NetworkManager.conf" 5)
   :directive-parser confdocs-generic-man-parse
   :section-parser confdocs-nm-section-parser
   :capf-function confdocs-nm-capf))

(defconst confdocs-nmconnection-aliases
  '(("wifi" . "802-11-wireless")
    ("wifi-security" . "802-11-wireless-security")
    ("ethernet" . "802-3-ethernet"))
  "Keyfile section -> nm-settings section aliases.")

(defun confdocs-nmconnection--docs-section (section)
  "Return the documentation setting name for keyfile SECTION."
  (or (cdr (assoc section confdocs-nmconnection-aliases)) section))

(defun confdocs-nmconnection--keyfile-section (section)
  "Return the keyfile section name for documentation SECTION."
  (or (car (rassoc section confdocs-nmconnection-aliases)) section))

(defun confdocs-nmconnection-sections ()
  "Return keyfile section names from the nm-settings docs."
  (let (sections)
    (dolist (pair confdocs--docs)
      (when (string-match "\\`\\([^.]+\\)\\." (car pair))
        (cl-pushnew (confdocs-nmconnection--keyfile-section
                     (match-string 1 (car pair)))
                    sections :test #'equal)))
    (sort sections #'string<)))

(defun confdocs-nmconnection-key ()
  "Return the bare key at point in an .nmconnection file."
  (save-excursion
    (beginning-of-line)
    (when (looking-at "^[ \t]*\\([A-Za-z0-9_][A-Za-z0-9_.-]*\\)")
      (match-string-no-properties 1))))

(defun confdocs-nmconnection-doc (key)
  "Return .nmconnection documentation for KEY in the current section."
  (let* ((section (or (confdocs-nm-section-at-point) "connection"))
         (docs-section (confdocs-nmconnection--docs-section section))
         (full (concat docs-section "." key)))
    (or (cdr (assoc full confdocs--docs))
        (cdr (assoc key confdocs--docs))
        "No documentation found.")))

(defun confdocs-nmconnection-capf ()
  "Section-aware completion for .nmconnection keyfile settings."
  (when (and confdocs--enabled
             (not (nth 4 (syntax-ppss)))
             (not (looking-at-p "^[ \t]*[#;]")))
    (let* ((bol (save-excursion (beginning-of-line) (point)))
           (before (buffer-substring-no-properties bol (point))))
      (cond
       ((string-match "^[ \t]*\\[\\([A-Za-z0-9_.-]*\\)$" before)
        (list :beg (+ bol (match-beginning 1))
              :end (point)
              :candidates (confdocs-nmconnection-sections)))
       ((not (string-match-p "=" before))
        (let* ((section (or (confdocs-nm-section-at-point) "connection"))
               (docs-section (confdocs-nmconnection--docs-section section))
               (start (save-excursion
                        (beginning-of-line)
                        (skip-chars-forward " \t")
                        (point)))
               (prefix (concat docs-section "."))
               (candidates
                (cl-loop for pair in confdocs--docs
                         for key = (car pair)
                         when (string-prefix-p prefix key)
                         collect (substring key (length prefix)))))
          (list :beg start :end (point)
                :candidates candidates)))))))

(confdocs-register
 '(:id "nmconnection"
   :match "/NetworkManager/system-connections/.*\\.\\(?:nmconnection\\|conf\\)\\'"
   :man ("nm-settings-nmcli" 5)
   :directive-parser confdocs-generic-man-parse
   :capf-function confdocs-nmconnection-capf
   :key-function confdocs-nmconnection-key
   :doc-function confdocs-nmconnection-doc
   :search-function identity))

(defconst confdocs-krb5-sections
  '("libdefaults" "realms" "domain_realm" "capaths" "appdefaults" "plugins")
  "Known krb5.conf section names.")

(defun confdocs-krb5-section-parser (text)
  "Parse krb5.conf(5) TEXT into SECTION -> relation alist."
  (let ((lines (split-string (or text "") "\n"))
        (section nil)
        (current nil)
        (body nil)
        (out nil))
    (cl-labels
        ((flush ()
           (when (and section current)
             (let ((doc (confdocs--clean (confdocs--format-body (nreverse body)))))
               (when (and doc (not (string-empty-p doc)))
                 (let ((entry (assoc section out)))
                   (if entry
                       (unless (assoc current (cdr entry))
                         (setcdr entry (cons (cons current doc) (cdr entry))))
                     (push (cons section (list (cons current doc))) out))))))
           (setq current nil body nil)))
      (dolist (line lines)
        (let* ((trim (string-trim line))
               (indent (- (length line) (length (string-trim-left line)))))
          (cond
           ((and (string-prefix-p "[" trim) (string-suffix-p "]" trim))
            (flush)
            (setq section (substring trim 1 -1)))
           ((and section (= indent 7)
                 (string-match "^       \\([a-z_][a-z0-9_]*\\)[ \t]+[ \t]+\\(.+\\)$" line))
            (flush)
            (setq current (match-string 1 line))
            (push (match-string 2 line) body))
           ((and section (= indent 7)
                 (string-match-p "\\`[a-z_][a-z0-9_]*\\'" trim))
            (flush) (setq current trim))
           ((and section current (> indent 7) (not (string-empty-p trim)))
            (push trim body))
           ((and section current (string-empty-p trim))
            (push "" body)))))
      (flush))
    (dolist (name confdocs-krb5-sections)
      (unless (assoc name out)
        (push (cons name nil) out)))
    (nreverse out)))

(defun confdocs-krb5-section ()
  "Return the current krb5.conf section name."
  (save-excursion
    (when (re-search-backward "^[ \t]*\\[\\([a-z_]+\\)\\]" nil t)
      (match-string 1))))

(defun confdocs-krb5-brace-depth ()
  "Return brace depth from the current section header to point."
  (save-excursion
    (let ((end (point)))
      (when (re-search-backward "^[ \t]*\\[[a-z_]+\\]" nil t)
        (let ((start (line-end-position)))
          (- (how-many "[{]" start end) (how-many "[}]" start end)))))))

(defun confdocs-krb5-key ()
  "Return the krb5 relation at point."
  (save-excursion
    (beginning-of-line)
    (when (looking-at "^[ \t]*\\([A-Za-z0-9_][A-Za-z0-9_.-]*\\)")
      (match-string-no-properties 1))))

(defun confdocs-krb5-doc (key)
  "Return krb5 documentation for KEY in the current section."
  (let* ((section (or (confdocs-krb5-section) "libdefaults"))
         (entry (assoc section confdocs--sections)))
    (or (cdr (assoc key (cdr entry)))
        "No documentation found.")))

(defun confdocs-krb5-capf ()
  "Section-aware completion for krb5.conf, including brace subsections."
  (when (and confdocs--enabled
             (not (nth 4 (syntax-ppss)))
             (not (looking-at-p "^[ \t]*[#;]")))
    (let* ((bol (save-excursion (beginning-of-line) (point)))
           (before (buffer-substring-no-properties bol (point))))
      (cond
       ((string-match "^[ \t]*\\[\\([a-z_]*\\)$" before)
        (list :beg (+ bol (match-beginning 1))
              :end (point)
              :candidates (mapcar #'car confdocs--sections)))
       ((not (string-match-p "=" before))
        (let ((section (or (confdocs-krb5-section) "libdefaults"))
              (depth (or (confdocs-krb5-brace-depth) 0))
              (start (save-excursion
                       (beginning-of-line)
                       (skip-chars-forward " \t")
                       (point))))
          (when (or (not (member section '("realms" "domain_realm" "capaths")))
                    (> depth 0))
            (list :beg start :end (point)
                  :candidates (mapcar #'car
                                      (cdr (assoc section confdocs--sections)))))))))))

(confdocs-register
 '(:id "krb5.conf"
   :match "/krb5\\.conf\\'\\|/krb5\\.conf\\.d/.*\\.conf\\'"
   :man ("krb5.conf" 5)
   :remote-man "https://linux.die.net/man/5/krb5.conf"
   :directive-parser confdocs-generic-man-parse
   :section-parser confdocs-krb5-section-parser
   :capf-function confdocs-krb5-capf
   :key-function confdocs-krb5-key
   :doc-function confdocs-krb5-doc
   :search-function identity))
(defconst confdocs-pam-types
  '(("auth" . "Authenticate the user.")
    ("account" . "Check account validity and permissions.")
    ("password" . "Update the user's authentication token.")
    ("session" . "Set up or tear down the user session.")
    ("-auth" . "Auth type with failure ignored.")
    ("-account" . "Account type with failure ignored.")
    ("-password" . "Password type with failure ignored.")
    ("-session" . "Session type with failure ignored."))
  "PAM management types.")

(defconst confdocs-pam-controls
  '(("required" . "Must succeed; failure is returned after all modules run.")
    ("requisite" . "Must succeed; failure is returned immediately.")
    ("sufficient" . "Success is enough if no prior required module failed.")
    ("optional" . "Failure is ignored unless no other module succeeds.")
    ("include" . "Include another PAM configuration file.")
    ("substack" . "Include another PAM configuration as a substack.")
    ("[success=" . "Bracket control: action on success.")
    ("[default=" . "Bracket control: default action.")
    ("[new_authtok_reqd=" . "Bracket control: action when a new token is required.")
    ("[ignore=" . "Bracket control: ignore a result.")
    ("[die" . "Bracket control: return immediately.")
    ("[reset" . "Bracket control: reset the return status.")
    ("[ok" . "Bracket control: continue on success."))
  "PAM control flags.")

(defun confdocs-pam-modules ()
  "Return available PAM module names."
  (let (mods)
    (dolist (dir '("/usr/lib64/security" "/usr/lib/security"
                   "/lib64/security" "/lib/security"))
      (when (file-directory-p dir)
        (dolist (file (directory-files dir nil "\\`pam_.+\\.so\\'"))
          (cl-pushnew file mods :test #'equal))))
    (sort mods #'string<)))

(defun confdocs-pam-parse (_text)
  "Return PAM type, control, and module documentation."
  (append confdocs-pam-types confdocs-pam-controls
          (mapcar (lambda (m)
                    (cons m (format "PAM module; see man %s(8)"
                                    (file-name-sans-extension m))))
                  (confdocs-pam-modules))))

(defun confdocs-pam--field-info ()
  "Return (INDEX START END) for the PAM field at point.
A bracketed control field is treated as one field."
  (let ((pos (point)))
    (save-excursion
      (beginning-of-line)
      (unless (looking-at "[ \t]*#")
        (let ((line-end (line-end-position))
              (index 0)
              result)
          (while (< (point) line-end)
            (skip-chars-forward " \t" line-end)
            (unless (>= (point) line-end)
              (setq index (1+ index))
              (let ((start (point)))
                (if (eq (char-after) ?\[)
                    (when (search-forward "]" line-end t) nil)
                  (skip-chars-forward "^ \t" line-end))
                (when (and (>= pos start) (<= pos (point)))
                  (setq result (list index start (point)))))))
          result)))))

(defun confdocs-pam-key ()
  "Return the PAM field token at point."
  (when-let* ((info (confdocs-pam--field-info)))
    (string-trim (buffer-substring-no-properties (nth 1 info) (nth 2 info)))))

(defun confdocs-pam-capf ()
  "Field-aware completion for PAM configuration files."
  (when-let* ((info (confdocs-pam--field-info)))
    (let* ((index (nth 0 info))
           (start (nth 1 info))
           (end (nth 2 info))
           (candidates
            (pcase index
              (1 (mapcar #'car confdocs-pam-types))
              (2 (mapcar #'car confdocs-pam-controls))
              (3 (confdocs-pam-modules)))))
      (when candidates
        (list :beg start :end end :candidates candidates)))))

(confdocs-register
 '(:id "pam.d"
   :match "/pam\\.d/[^/]+\\'\\|/pam\\.conf\\'"
   :man ("pam.conf" 5)
   :remote-man "https://linux.die.net/man/5/pam.conf"
   :directive-parser confdocs-pam-parse
   :capf-function confdocs-pam-capf
   :key-function confdocs-pam-key))
(confdocs-register
 '(:id "pwquality.conf"
   :match "/security/pwquality\\.conf\\'"
   :man ("pwquality.conf" 5)
   :remote-man "https://linux.die.net/man/5/pwquality.conf"
   :directive-parser confdocs-generic-man-parse
   :fallback-parser confdocs-generic-man-parse))

(defconst confdocs-idmapd-sections
  '(("General"
     ("Verbosity" . "Debugging verbosity level (default 0).")
     ("Pipefs-Directory" . "Directory where the rpc_pipefs filesystem is mounted (default /run/rpc_pipefs).")
     ("Domain" . "DNS domain used for NFSv4 ID mapping.")
     ("Local-Realms" . "Comma-separated additional Kerberos realms mapped to this domain."))
    ("Mapping"
     ("Nobody-User" . "Local user used when no mapping is available.")
     ("Nobody-Group" . "Local group used when no mapping is available."))
    ("Translation"
     ("Method" . "Translation method, normally nsswitch.")
     ("GSS-Methods" . "Translation methods used for GSS authentication."))
    ("Static"))
  "Documented idmapd.conf sections and variables.")

(defun confdocs-idmapd-docs ()
  "Return flat idmapd.conf documentation."
  (let (out)
    (dolist (section confdocs-idmapd-sections)
      (dolist (pair (cdr section))
        (push (cons (car pair) (cdr pair)) out)))
    (nreverse out)))

(defun confdocs-idmapd-parse (_text)
  "Return idmapd.conf documentation."
  (confdocs-idmapd-docs))

(defun confdocs-idmapd-remote-parse (_html)
  "Return idmapd.conf documentation from remote man HTML."
  (confdocs-idmapd-docs))

(defun confdocs-idmapd-section ()
  "Return the current idmapd.conf section."
  (save-excursion
    (when (re-search-backward "^[ \t]*\\[\\([A-Za-z]+\\)\\]" nil t)
      (match-string 1))))

(defun confdocs-idmapd-key ()
  "Return the idmapd.conf variable at point."
  (save-excursion
    (beginning-of-line)
    (when (looking-at "^[ \t]*\\([A-Za-z][A-Za-z0-9_-]*\\)")
      (match-string-no-properties 1))))

(defun confdocs-idmapd-doc (key)
  "Return idmapd.conf documentation for KEY in the current section."
  (let* ((section (or (confdocs-idmapd-section) "General"))
         (entry (assoc section confdocs-idmapd-sections)))
    (or (cdr (assoc key (cdr entry)))
        "No documentation found.")))

(defun confdocs-idmapd-capf ()
  "Section-aware completion for idmapd.conf."
  (when (and confdocs--enabled
             (not (nth 4 (syntax-ppss)))
             (not (looking-at-p "^[ \t]*[#;]")))
    (let* ((bol (save-excursion (beginning-of-line) (point)))
           (before (buffer-substring-no-properties bol (point))))
      (cond
       ((string-match "^[ \t]*\\[\\([A-Za-z]*\\)$" before)
        (list :beg (+ bol (match-beginning 1))
              :end (point)
              :candidates (mapcar #'car confdocs-idmapd-sections)))
       ((not (string-match-p "=" before))
        (let* ((section (or (confdocs-idmapd-section) "General"))
               (start (save-excursion
                        (beginning-of-line)
                        (skip-chars-forward " \t")
                        (point)))
               (candidates (mapcar #'car
                                   (cdr (assoc section confdocs-idmapd-sections)))))
          (when candidates
            (list :beg start :end (point) :candidates candidates))))))))

(confdocs-register
 '(:id "idmapd.conf"
   :match "/idmapd\\.conf\\'"
   :man ("idmapd.conf" 5)
   :remote-man "https://linux.die.net/man/5/idmapd.conf"
   :remote-man-parser confdocs-idmapd-remote-parse
   :directive-parser confdocs-idmapd-parse
   :fallback-parser confdocs-idmapd-parse
   :capf-function confdocs-idmapd-capf
   :key-function confdocs-idmapd-key
   :doc-function confdocs-idmapd-doc
   :search-function identity))
(confdocs-register
 '(:id "lvm.conf"
   :match "\\(?:/etc/lvm/\\(?:lvm\\.conf\\|lvmlocal\\.conf\\|archive/\\|backup/\\|cache/\\.cache\\|profile/\\)\\|/run/lock/lvm\\)"
   :man ("lvm.conf" 5)
   :remote-man "https://linux.die.net/man/5/lvm.conf"
   :directive-parser confdocs-generic-man-parse
   :fallback-parser confdocs-generic-man-parse))

;;; File hook / commands ----------------------------------------------------

(defun confdocs-maybe-enable ()
  "Enable confdocs when visiting a registered config file."
  (when buffer-file-name
    (when-let* ((profile (confdocs-profile-for-file buffer-file-name)))
      (confdocs-enable profile))))

(add-hook 'find-file-hook #'confdocs-maybe-enable)

(defun confdocs-setup ()
  "Enable confdocs using the profile matching this buffer's file."
  (interactive)
  (if-let* ((profile (or confdocs--profile
                         (and buffer-file-name
                              (confdocs-profile-for-file buffer-file-name)))))
      (confdocs-enable profile)
    (user-error "No confdocs profile for this buffer")))

(defun confdocs-sshd-setup ()
  "Enable confdocs for sshd_config."
  (interactive)
  (confdocs-enable (confdocs--profile-by-id "sshd_config")))

(defun confdocs-sudoers-setup ()
  "Enable confdocs for sudoers."
  (interactive)
  (confdocs-enable (confdocs--profile-by-id "sudoers")))

(defun confdocs--directive-line-p (key)
  "Return non-nil if point is on a definition line beginning with KEY."
  (save-excursion
    (beginning-of-line)
    (skip-chars-forward " \t")
    (and (looking-at (regexp-quote key))
         (let ((after (match-end 0)))
           (and (or (= after (line-end-position))
                    (memq (char-after after) '(?\s ?\t ?=)))
                (or (not (derived-mode-p 'Man-mode))
                    (<= (- (point) (line-beginning-position)) 7)))))))

(defun confdocs--goto-directive (key &optional profile)
  "Move to the definition of KEY, allowing arbitrary leading whitespace.
For profiles with :search-function, use that search string.  Otherwise
prefer the least-indented line beginning with KEY."
  (let ((origin (point)))
    (goto-char (point-min))
    (let* ((profile (or profile confdocs--profile))
           (search-fn (plist-get profile :search-function))
           (found nil))
      (if search-fn
          (let ((needle (funcall search-fn key))
                (isearch-forward t)
                (isearch-case-fold-search t)
                (start (point-min))
                (tries 0))
            (condition-case nil
                (progn
                  (isearch-mode t nil nil nil)
                  (while (and (not found) (< tries 10000)
                              (goto-char start)
                              (isearch-search-string needle nil t))
                    (setq tries (1+ tries))
                    (setq found t))
                  (isearch-done))
              (quit (isearch-done))
              (error (isearch-done))))
        (let ((re (concat "^[ \t]*" (regexp-quote key)
                          "\\(?:[ \t=,;:]\\|$\\)"))
              (best nil)
              (best-indent 100000)
              (best-face nil)
              (case-fold-search t))
          (goto-char (point-min))
          (while (re-search-forward re nil t)
            (let* ((line-start (match-beginning 0))
                   (key-pos (save-excursion
                              (goto-char line-start)
                              (skip-chars-forward " \t")
                              (point)))
                   (indent (- key-pos line-start))
                   (face (or (get-text-property key-pos 'font-lock-face)
                             (get-text-property key-pos 'face)))
                   (highlighted (and face (not (eq face 'default)))))
              (cond
               ((and highlighted (or (not best-face) (< indent best-indent)))
                (setq best-indent indent
                      best-face t
                      best (point)))
               ((and (not best-face) (< indent best-indent))
                (setq best-indent indent
                      best (point))))))
          (when best
            (goto-char best)
            (setq found t))))
      (when found
        (beginning-of-line)
        (skip-chars-forward " \t"))
      (unless found (goto-char origin))
      found)))




(defun confdocs--wait-for-man (buffer)
  "Wait until man BUFFER has been rendered."
  (when (buffer-live-p buffer)
    (let ((proc (get-buffer-process buffer))
          (limit (+ (float-time) 15)))
      (while (and proc (process-live-p proc) (< (float-time) limit))
        (accept-process-output proc 0.5)))
    (with-current-buffer buffer
      (while (and (< (buffer-size) 100)
                  (< (float-time) (+ (float-time) 5)))
        (accept-process-output nil 0.1)))))

(defun confdocs--open-local-man (profile key)
  "Open PROFILE's local man page and move to KEY.
Return the man buffer on success, nil otherwise."
  (let* ((pages (or (plist-get profile :man-pages)
                    (and (plist-get profile :man)
                         (list (plist-get profile :man)))))
         (source (and key (confdocs--doc-source key)))
         (page (or source (car pages)))
         (name (nth 0 page))
         (section (nth 1 page))
         (buffer nil))
    (when (and page (nth 1 page)
               (not (confdocs--remote-buffer-p)))
      (condition-case err
          (progn
            (setq buffer (man (format "%s(%s)" name section)))
            (when (buffer-live-p buffer)
              (confdocs--wait-for-man buffer)))
        (error
         (message "confdocs: local man page unavailable: %s"
                  (error-message-string err))
         (setq buffer nil))))
    buffer))

(defun confdocs--open-remote-man (profile key)
  "Open PROFILE's remote documentation with EWW and move to KEY."
  (require 'eww)
  (let ((url (or (and-let* ((fn (plist-get profile :url-function)))
                   (funcall fn key))
                 (plist-get profile :remote-man)
                 (plist-get profile :url))))
    (unless url
      (user-error "No man page or remote man page for %s"
                  (confdocs--profile-id profile)))
    (let ((confdocs--eww-render-state (list nil))
          (limit (+ (float-time) 20))
          (hook (lambda () (setcar confdocs--eww-render-state t))))
      (add-hook 'eww-after-render-hook hook)
      (unwind-protect
          (progn
            (eww-browse-url url)
            ;; Do not search before EWW has rendered the document.
            (while (and (not (car confdocs--eww-render-state))
                        (< (float-time) limit))
              (accept-process-output nil 0.2)))
        (remove-hook 'eww-after-render-hook hook)))
    (let ((buffer (get-buffer "*eww*")))
      (when (buffer-live-p buffer)
        ;; Do not move point here.  The caller displays the rendered
        ;; buffer first, then performs the directive search.
        buffer))))

(defun confdocs-complete-all ()
  "Show all completion candidates at point, including an empty prefix."
  (interactive)
  (unless confdocs--enabled
    (user-error "confdocs is not enabled"))
  (let* ((fn (plist-get confdocs--profile :capf-function))
         (ctx (if fn (funcall fn) (confdocs--default-context))))
    (unless ctx
      (user-error "No completion context at point"))
    (let ((beg (plist-get ctx :beg))
          (end (plist-get ctx :end))
          (cands (cl-remove-if-not #'confdocs--valid-directive-name-p
                                   (plist-get ctx :candidates))))
      (unless cands
        (user-error "No candidates"))
      (if (fboundp 'corfu-complete)
          (progn
            (goto-char end)
            (corfu-complete))
        (completion-in-region beg end cands)))))

(defun confdocs--show-profile-man (profile)
  "Open PROFILE's configured man page without searching for a directive."
  (let ((buffer (confdocs--open-local-man profile nil)))
    (unless buffer
      (setq buffer (condition-case err
                       (confdocs--open-remote-man profile nil)
                     (error
                      (message "confdocs: remote man page failed: %s"
                               (error-message-string err))
                      nil))))
    (unless buffer
      (user-error "No man page or remote documentation for %s"
                  (confdocs--profile-id profile)))
    (unless (get-buffer-window buffer t)
      (display-buffer buffer))
    (message "confdocs: opened documentation for %s"
             (confdocs--profile-id profile))
    buffer))

(defun confdocs--show-doc-key (key &optional doc-buffer)
  "Show documentation for KEY in the active profile.
EWW point search is intentionally disabled for now."
  (let ((profile confdocs--profile))
    (if doc-buffer
        (display-buffer (confdocs--doc-buffer key))
      (let ((buffer (confdocs--open-local-man profile key)))
        (unless buffer
          (let ((source (confdocs--doc-source key)))
            (if (and source (nth 2 source))
                (progn
                  (require 'eww)
                  (eww-browse-url (nth 2 source))
                  (setq buffer (get-buffer "*eww*"))
                  (message "confdocs: opened %s(%s) for %s"
                           (nth 0 source) (nth 1 source) key))
              (setq buffer (condition-case err
                               (confdocs--open-remote-man profile key)
                             (error
                              (message "confdocs: remote man page failed: %s"
                                       (error-message-string err))
                              nil))))))
        (unless buffer
          (display-buffer (confdocs--doc-buffer key)))
        (when (buffer-live-p buffer)
          (unless (get-buffer-window buffer t)
            (display-buffer buffer))
          (if (with-current-buffer buffer (derived-mode-p 'eww-mode))
              (message "confdocs: remote docs opened; EWW point search disabled")
            (let ((win (or (get-buffer-window buffer t)
                           (progn
                             (set-window-buffer (selected-window) buffer)
                             (selected-window)))))
              (with-selected-window win
                (with-current-buffer buffer
                  (if (confdocs--goto-directive key profile)
                      (recenter 0)
                    (message "confdocs: directive %s not found in %s (%s)"
                             key (buffer-name) major-mode))))))
          (message "confdocs: opened documentation for %s" key))))))

(defun confdocs-show-doc (&optional doc-buffer)
  "Show the man page for the directive at point.
Open the local man page in Emacs and move to the directive.  If the
local man page is unavailable, open the remote man page in EWW.  With
prefix argument DOC-BUFFER, show the extracted documentation instead."
  (interactive "P")
  (unless confdocs--enabled
    (user-error "confdocs is not enabled"))
  (let* ((fn (or (plist-get confdocs--profile :key-function)
                 #'confdocs--default-key))
         (key (funcall fn)))
    (if key
        (confdocs--show-doc-key key doc-buffer)
      (confdocs--show-profile-man confdocs--profile))))

(defun confdocs--corfu-candidate ()
  "Return the currently selected Corfu candidate, if any."
  (when (and (boundp 'corfu--candidates) corfu--candidates)
    (let ((index (cond
                  ((and (boundp 'corfu--index)
                        (>= corfu--index 0))
                   corfu--index)
                  ((and (boundp 'corfu--preselect)
                        (>= corfu--preselect 0))
                   corfu--preselect)
                  (t 0))))
      (when-let* ((candidate (nth index corfu--candidates)))
        (substring-no-properties candidate)))))

(defun confdocs-show-config ()
  "Show documentation for the current Corfu candidate.
Falls back to the directive at point when no Corfu popup is active."
  (interactive)
  (unless confdocs--enabled
    (user-error "confdocs is not enabled"))
  (let ((candidate (confdocs--corfu-candidate)))
    (if candidate
        (confdocs--show-doc-key candidate)
      (call-interactively #'confdocs-show-doc))))



(defun confdocs-doc-buffer ()
  "Display the extracted documentation buffer for the directive at point."
  (interactive)
  (confdocs-show-doc t))

(defun confdocs-hooks ()
  "Show the completion/Eldoc hooks active in this buffer."
  (interactive)
  (message "CAPF: %S\nEldoc: %S\nExtra: %S"
           completion-at-point-functions
           eldoc-documentation-functions
           completion-extra-properties))

(defun confdocs-load-profile (profile-id)
  "Enable a specific PROFILE in the current buffer.
This is useful for config files in arbitrary locations that do not match
their usual basename or directory."
  (interactive
   (list (completing-read
          "confdocs profile: "
          (mapcar #'confdocs--profile-id confdocs--profiles)
          nil t)))
  (let ((profile (confdocs--profile-by-id profile-id)))
    (unless profile
      (user-error "Unknown confdocs profile: %s" profile-id))
    (confdocs-enable profile)
    (message "confdocs: enabled %s in %s"
             profile-id (or buffer-file-name (buffer-name)))))

(defun confdocs-diagnose ()
  "Report profile, docs, section map, current section, and CAPF state."
  (interactive)
  (unless confdocs--profile
    (user-error "No confdocs profile active"))
  (let* ((profile confdocs--profile)
         (id (confdocs--profile-id profile))
         (section (and (fboundp 'confdocs-nm-section-at-point)
                       (confdocs-nm-section-at-point)))
         (capf (confdocs-capf)))
    (confdocs--ensure-loaded t)
    (message "%s: enabled=%S docs=%d sections=%S current-section=%S capf=%S hooks=%S"
             id confdocs--enabled (length confdocs--docs)
             (mapcar #'car confdocs--sections)
             section
             (and capf (list (nth 0 capf) (nth 1 capf)
                             (length (nth 2 capf))))
             completion-at-point-functions)))

(defun confdocs-status ()
  "Show diagnostics for the active profile."
  (interactive)
  (unless confdocs--profile
    (user-error "No confdocs profile active"))
  (confdocs--ensure-loaded t)
  (message "%s: %d directives, %d grammar rules, %d sections%s"
           (confdocs--profile-id confdocs--profile)
           (length confdocs--docs)
           (length confdocs--grammar)
           (length confdocs--sections)
           (if-let* ((file buffer-file-name)
                     (dir (confdocs-dropin-directory file)))
               (format ", drop-ins %s" dir)
             "")))

(defun confdocs-show-grammar ()
  "Show parsed grammar rules for the active profile."
  (interactive)
  (unless confdocs--profile
    (user-error "No confdocs profile active"))
  (confdocs--ensure-loaded t)
  (let ((buf (get-buffer-create "*confdocs-grammar*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (if confdocs--grammar
            (dolist (rule confdocs--grammar)
              (insert (cdr rule) "\n\n"))
          (insert "No grammar rules for this profile.\n"))
        (goto-char (point-min))
        (setq buffer-read-only t)))
    (display-buffer buf)))

(defun confdocs--url-reload ()
  "Drop cached URL docs for the active profile and fetch them again."
  (let* ((profile confdocs--profile)
         (version (or confdocs--url-version
                      (plist-get profile :default-version)
                      "latest"))
         (file (confdocs--url-cache-file profile version)))
    (when (file-exists-p file)
      (delete-file file))
    (setq-local confdocs--loaded nil)
    (setq-local confdocs--docs nil)
    (confdocs--ensure-url-loaded t)))

(defun confdocs--clear-doc-buffers ()
  "Kill generated documentation buffers so they are regenerated."
  (dolist (buffer (buffer-list))
    (when (string-prefix-p "*confdocs: " (buffer-name buffer))
      (kill-buffer buffer))))

(defun confdocs-reload ()
  "Reload the active profile's documentation.
For URL-backed profiles this discards the on-disk cache and refetches."
  (interactive)
  (unless confdocs--profile
    (user-error "No confdocs profile active"))
  (confdocs--clear-doc-buffers)
  (let ((id (confdocs--profile-id confdocs--profile)))
    (if (plist-get confdocs--profile :url-fetcher)
        (progn
          (confdocs--url-reload)
          (message "confdocs: reloading %s ..." id))
      (confdocs--ensure-loaded t)
      (message "Reloaded %s" id))))

;; Backwards-compatible wrappers for the earlier package names.
(defalias 'sudoers-docs-setup #'confdocs-sudoers-setup)
(defalias 'sudoers-docs-status #'confdocs-status)
(defalias 'sudoers-docs-show-grammar #'confdocs-show-grammar)

(with-eval-after-load 'corfu
  (when (boundp 'corfu-map)
    (keymap-set (symbol-value 'corfu-map) "C-h" #'confdocs-show-config)))
(with-eval-after-load 'corfu-popupinfo
  (when (boundp 'corfu-popupinfo-map)
    (keymap-set (symbol-value 'corfu-popupinfo-map)
                "C-h" #'confdocs-show-config)))

;;; Restored/newer profile logic --------------------------------------------
(defun confdocs--directive-base-name (name)
  "Strip argument syntax from directive NAME."
  (when (and (stringp name) (not (string-empty-p name)))
    (cond
     ((string-match "\\`\\([A-Za-z0-9_.-]+\\)[[:space:]]+\\(?:<\\|\\[\\)" name)
      (match-string 1 name))
     ((string-match "\\`\\([A-Za-z0-9_.-]+\\)\\[.*\\]\\'" name)
      (match-string 1 name))
     ((string-match "\\`\\([A-Za-z0-9_.-]+\\)\\(?:[=+].*\\)?\\'" name)
      (match-string 1 name))
     ((string-prefix-p "<" name) nil)
     (t name))))

(defun confdocs--html-pre-text (html)
  "Return the largest <pre> block from HTML, preserving line structure."
  (with-temp-buffer
    (insert (or html ""))
    (goto-char (point-min))
    (let (blocks)
      (while (re-search-forward "<pre[^>]*>" nil t)
        (let ((start (point)))
          (when (search-forward "</pre>" nil t)
            (push (buffer-substring-no-properties start (match-beginning 0)) blocks))))
      (let ((best (car (sort blocks (lambda (a b) (> (length a) (length b)))))))
        (when best
          (setq best (replace-regexp-in-string "<[^>]+>" "" best))
          (setq best (replace-regexp-in-string "&nbsp;" " " best))
          (setq best (replace-regexp-in-string "&amp;" "&" best))
          (setq best (replace-regexp-in-string "&lt;" "<" best))
          (setq best (replace-regexp-in-string "&gt;" ">" best))
          (setq best (replace-regexp-in-string "&quot;" "\"" best))
          best)))))

;; Multipath
(defconst confdocs-multipath-schema
  '(("defaults" "polling_interval" "udev_dir" "multipath_dir" "find_multipaths"
     "verbosity" "path_selector" "path_grouping_policy" "uid_attribute" "getuid_callout"
     "prio" "prio_args" "features" "path_checker" "checker" "failback" "rr_min_io"
     "rr_min_io_rq" "rr_weight" "no_path_retry" "queue_without_daemon" "flush_on_last_del"
     "user_friendly_names" "bindings_file" "wwids_file" "log_checker_err" "resume"
     "retain_attached_hw_handler" "detect_prio" "detect_checker" "hw_table" "config_dir"
     "foreign" "force_sync" "deferred_remove" "all_tg_pt" "fast_io_fail_tmo"
     "dev_loss_tmo" "eh_deadline")
    ("blacklist" "devnode" "wwid" "device" "property")
    ("blacklist_exceptions" "devnode" "wwid" "device" "property")
    ("multipaths" "multipath")
    ("devices" "device")))
(defconst confdocs-multipath-multipath-attrs
  '("wwid" "alias" "path_grouping_policy" "path_selector" "failback" "prio"
    "no_path_retry" "rr_min_io" "rr_min_io_rq" "rr_weight" "flush_on_last_del" "reservation_key"))
(defconst confdocs-multipath-device-attrs
  '("vendor" "product" "revision" "product_blacklist" "alias_prefix" "path_grouping_policy"
    "path_selector" "prio" "prio_args" "features" "path_checker" "checker" "failback"
    "rr_min_io" "rr_min_io_rq" "rr_weight" "no_path_retry" "flush_on_last_del" "reservation_key"))
(defun confdocs-multipath-parse (_text)
  (append
   (mapcar (lambda (s) (cons (car s) (format "multipath.conf %s section." (car s))))
           confdocs-multipath-schema)
   (mapcar (lambda (k) (cons k "multipath.conf attribute."))
           (delete-dups (apply #'append (mapcar #'cdr confdocs-multipath-schema))))
   (mapcar (lambda (k) (cons k "multipath attribute.")) confdocs-multipath-multipath-attrs)
   (mapcar (lambda (k) (cons k "device attribute.")) confdocs-multipath-device-attrs)))
(defun confdocs-multipath-remote-parse (html)
  (with-temp-buffer
    (insert (or html "")) (goto-char (point-min)) (let (out)
      (while (re-search-forward "\\(?:<p[^>]*>\\|<dt>\\)[[:space:]]*<b>\\([^<]+\\)</b>" nil t)
        (let* ((name (confdocs--html-text (match-string 1))) (start (point))
               (next (save-excursion (if (re-search-forward "\\(?:<p[^>]*>\\|<dt>\\)[[:space:]]*<b>[^<]+</b>\\|<h2[^>]*>" nil t)
                                           (match-beginning 0) (point-max))))
               (doc (confdocs--html-text (buffer-substring-no-properties start next))))
          (when (and name (not (string-empty-p name)) doc (not (string-empty-p doc)) (not (assoc name out)))
            (push (cons name doc) out)) (goto-char next)))
      (nreverse out))))
(defun confdocs-multipath-section ()
  (save-excursion (when (re-search-backward "^[[:space:]]*\\(defaults\\|blacklist_exceptions\\|blacklist\\|multipaths\\|devices\\)[[:space:]]*{" nil t) (match-string 1))))
(defun confdocs-multipath-depth ()
  (save-excursion (let ((end (point))) (when (re-search-backward "^[[:space:]]*\\(defaults\\|blacklist_exceptions\\|blacklist\\|multipaths\\|devices\\)[[:space:]]*{" nil t)
    (let ((start (line-beginning-position))) (- (how-many "[{]" start end) (how-many "[}]" start end)))))))
(defun confdocs-multipath-key ()
  (save-excursion (beginning-of-line) (when (looking-at "^[[:space:]]*\\([A-Za-z][A-Za-z0-9_.-]*\\)") (match-string-no-properties 1))))
(defun confdocs-multipath-attributes (section depth)
  (cond ((equal section "multipaths") (if (<= depth 1) '("multipath") confdocs-multipath-multipath-attrs))
        ((equal section "devices") (if (<= depth 1) '("device") confdocs-multipath-device-attrs))
        ((member section '("blacklist" "blacklist_exceptions"))
         (if (<= depth 1) '("devnode" "wwid" "device" "property") '("vendor" "product" "revision")))
        (t (cdr (assoc section confdocs-multipath-schema)))))
(defun confdocs-multipath-capf ()
  (when (and confdocs--enabled (not (nth 4 (syntax-ppss))) (not (looking-at-p "^[[:space:]]*#")))
    (let* ((section (confdocs-multipath-section)) (depth (or (confdocs-multipath-depth) 0))
           (start (save-excursion (beginning-of-line) (skip-chars-forward " \t") (point)))
           (candidates (if section (confdocs-multipath-attributes section depth) (mapcar #'car confdocs-multipath-schema))))
      (when candidates (list :beg start :end (point) :candidates candidates)))))
(defun confdocs-multipath-doc (key) (or (cdr (assoc key confdocs--docs)) "No documentation found."))
(confdocs-register
 '(:id "multipath.conf" :match "/multipath\\.conf\\'"
   :man ("multipath.conf" 5) :remote-man "https://linux.die.net/man/5/multipath.conf"
   :remote-man-parser confdocs-multipath-remote-parse
   :directive-parser confdocs-multipath-parse
   :capf-function confdocs-multipath-capf :key-function confdocs-multipath-key
   :doc-function confdocs-multipath-doc))

;; kdump
(defun confdocs-kdump-normalize (docs)
  (let (out)
    (dolist (pair docs)
      (let* ((raw (car pair)) (base (car (split-string raw "[[:space:]]+" t))) (doc (cdr pair)))
        (when (and base (not (string-prefix-p "<" base)) (not (member base '("NOTE:" "NOTE"))))
          (unless (assoc base out) (push (cons base doc) out))
          (when (string-match-p "\\bnfs4\\b" raw) (unless (assoc "nfs4" out) (push (cons "nfs4" doc) out)))
          (when (string-match-p "\\bnet\\b" raw) (unless (assoc "net" out) (push (cons "net" doc) out))))))
    (nreverse out)))
(defun confdocs-kdump-remote-parse (html) (confdocs-kdump-normalize (confdocs-remote-man-parse html)))
(defun confdocs-kdump-parse (text) (confdocs-kdump-normalize (confdocs-generic-man-parse text)))
(confdocs-register
 '(:id "kdump.conf" :match "/kdump\\.conf\\'" :man ("kdump.conf" 5)
   :remote-man "https://linux.die.net/man/5/kdump.conf"
   :remote-man-parser confdocs-kdump-remote-parse :directive-parser confdocs-kdump-parse))

;; auto.master pointer
(confdocs-register
 '(:id "auto.master" :match "/auto\\.master\\'" :man ("auto.master" 5)
   :url "https://man7.org/linux/man-pages/man5/auto.master.5.html" :directive-parser ignore))

;; logrotate
(defconst confdocs-logrotate-directives
  '("daily" "weekly" "monthly" "yearly" "hourly" "size" "minsize" "maxsize" "rotate"
    "create" "nocreate" "createolddir" "nocreateolddir" "olddir" "noolddir" "missingok"
    "nomissingok" "notifempty" "ifempty" "compress" "nocompress" "delaycompress"
    "nodelaycompress" "copytruncate" "nocopytruncate" "dateext" "nodateext" "dateformat"
    "dateyesterday" "datehourago" "extension" "addextension" "start" "mail" "nomail"
    "mailfirst" "maillast" "sharedscripts" "nosharedscripts" "prerotate" "postrotate"
    "firstaction" "lastaction" "endscript" "include" "tabooext" "taboopat" "su" "nosu"
    "shred" "noshred" "shredcycles" "allowhardlink" "noallowhardlink" "minage" "maxage"
    "compresscmd" "uncompresscmd" "compressext" "compressoptions" "renamecopy"))
(defun confdocs-logrotate-docs (text)
  (let ((parsed (confdocs-generic-man-parse text)))
    (mapcar (lambda (name) (cons name (or (cdr (assoc name parsed)) "logrotate directive."))) confdocs-logrotate-directives)))
(defun confdocs-logrotate-remote-parse (html)
  (let ((pre (confdocs--html-pre-text html))) (and pre (confdocs-logrotate-docs pre))))
(defun confdocs-logrotate-parse (text) (confdocs-logrotate-docs text))
(defun confdocs-logrotate-in-script-p ()
  (save-excursion (when (re-search-backward "^[[:space:]]*\\(prerotate\\|postrotate\\|firstaction\\|lastaction\\)\\b" nil t)
                    (not (re-search-forward "^[[:space:]]*endscript\\b" nil t)))))
(defun confdocs-logrotate-capf ()
  (when (and confdocs--enabled (not (nth 4 (syntax-ppss))) (not (looking-at-p "^[[:space:]]*#")) (not (confdocs-logrotate-in-script-p)))
    (let* ((bol (save-excursion (beginning-of-line) (point))) (before (buffer-substring-no-properties bol (point))))
      (when (and (not (string-match-p "[{}]" before)) (not (string-match-p "=" before))
                 (string-match "^[[:space:]]*[A-Za-z][A-Za-z0-9_-]*$" before))
        (list :beg (save-excursion (beginning-of-line) (skip-chars-forward " \t") (point))
              :end (point) :candidates confdocs-logrotate-directives)))))
(confdocs-register
 '(:id "logrotate.conf" :match "/logrotate\\.conf\\'\\|/logrotate\\.d/"
   :man ("logrotate.conf" 5) :remote-man "https://man7.org/linux/man-pages/man5/logrotate.conf.5.html"
   :remote-man-parser confdocs-logrotate-remote-parse
   :directive-parser confdocs-logrotate-parse
   :capf-function confdocs-logrotate-capf :key-function confdocs--default-key))

(defun confdocs--directive-base-name (name)
  "Strip argument syntax from directive NAME.
Handles NAME=ARG, NAME+ARG, NAME <ARG>, NAME[ARG], and
\"NAME ARG | ARG [ ARG ]\" forms while preserving genuine multi-word names."
  (when (and (stringp name) (not (string-empty-p name)))
    (let ((first (and (string-match "\\`\\([A-Za-z0-9_.-]+\\)" name)
                      (match-string 1 name))))
      (cond
       ((string-prefix-p "<" name) nil)
       ((and first (string-match-p "[[:space:]]|" name)) first)
       ((and first (string-match "\\`[^[:space:]]+[[:space:]]+\\[" name)) first)
       ((and first (string-match "\\`[^[:space:]]+[[:space:]]+<" name)) first)
       ((and first (string-match "\\`[^[:space:]]+[[:space:]]+[A-Z][A-Z0-9_|<>\\[\\]-]*" name)) first)
       ((and first (string-match "\\`\\([A-Za-z0-9_.-]+\\)\\[.*\\]\\'" name)) first)
       ((and first (string-match "\\`\\([A-Za-z0-9_.-]+\\)\\(?:[=+].*\\)?\\'" name)) first)
       (t name)))))

(confdocs-register
 '(:id "dhcpcd.conf"
   :match "/dhcpcd\\.conf\\'"
   :man ("dhcpcd.conf" 5)
   :directive-parser confdocs-generic-man-parse
   :fallback-parser confdocs-generic-man-parse))
(defun confdocs-postfix-remote-parse (html)
  "Parse postconf(5) HTML: parameter heading plus paragraph description."
  (with-temp-buffer
    (insert (or html ""))
    (goto-char (point-min))
    (let (out)
      (while (re-search-forward "<h2[^>]*>\\(.*\\)</h2>" nil t)
        (let* ((heading (confdocs--html-text (match-string 1)))
               (start (point))
               (next (save-excursion
                       (if (re-search-forward "<h2[^>]*>" nil t)
                           (match-beginning 0) (point-max))))
               (doc (confdocs--html-text
                     (buffer-substring-no-properties start next))))
          (when (string-match "\\`\\([a-z0-9_]+\\)[[:space:]]*(default:" heading)
            (let ((name (match-string 1 heading)))
              (when (and doc (not (string-empty-p doc)) (not (assoc name out)))
                (push (cons name doc) out))))
          (goto-char next)))
      (nreverse out))))

(confdocs-register
 '(:id "postfix-main"
   :match "/postfix/main\\.cf\\'"
   :man ("postconf" 5)
   :remote-man "https://linux.die.net/man/5/postconf"
   :remote-man-parser config-dcos-postfix-remote-parse
   :directive-parser confdocs-generic-man-parse
   :fallback-parser confdocs-generic-man-parse))
(defun confdocs-snmpd-remote-parse (html)
  "Parse snmpd.conf HTML: <dt> directives and <dd> descriptions."
  (with-temp-buffer
    (insert (or html ""))
    (goto-char (point-min))
    (let (out)
      (while (re-search-forward "<dt>" nil t)
        (let* ((hstart (point))
               (hend (line-end-position))
               (heading (confdocs--html-text
                         (buffer-substring-no-properties hstart hend)))
               (name (car (split-string heading "[[:space:]]+" t))))
          (goto-char hend)
          (let* ((h2 (save-excursion
                       (if (re-search-forward "<h2" nil t)
                           (match-beginning 0)
                         (point-max))))
                 (dd (save-excursion
                       (when (re-search-forward "<dd>" h2 t)
                         (match-end 0)))))
            (when dd
              (goto-char dd)
              (let* ((dstart (point))
                     (next (save-excursion
                             (if (re-search-forward "<dt>\\|<h2" nil t)
                                 (match-beginning 0)
                               (point-max))))
                     (doc (confdocs--html-text
                           (buffer-substring-no-properties dstart next))))
                (when (and name
                           (let ((case-fold-search nil))
                             (string-match-p "\\`[a-z][a-z0-9_]*\\'" name))
                           doc
                           (not (string-empty-p doc))
                           (not (assoc name out)))
                  (push (cons name doc) out))
                (goto-char next))))))
      ;; Ensure every DT heading is available even when the page has
      ;; malformed/missing DD grouping.
      (goto-char (point-min))
      (while (re-search-forward "<dt>" nil t)
        (let* ((hstart (point))
               (hend (line-end-position))
               (heading (confdocs--html-text
                         (buffer-substring-no-properties hstart hend)))
               (name (car (split-string heading "[[:space:]]+" t))))
          (when (and name
                     (let ((case-fold-search nil))
                       (string-match-p "\\`[a-z][a-z0-9_]*\\'" name))
                     (not (assoc name out)))
            (push (cons name "snmpd.conf directive.") out))))
      (nreverse out))))

(defun confdocs-refetch-remote-man ()
  "Refetch and reparse the active profile's remote man page.
Deletes the cached copy first, then starts an asynchronous download."
  (interactive)
  (unless confdocs--enabled
    (user-error "confdocs is not enabled"))
  (let ((profile confdocs--profile))
    (unless (plist-get profile :remote-man)
      (user-error "No remote man page for %s"
                  (confdocs--profile-id profile)))
    (let ((cache (confdocs--remote-cache-file profile)))
      (when (file-exists-p cache)
        (delete-file cache)))
    (setq-local confdocs--remote-pending nil)
    (setq-local confdocs--docs nil)
    (message "confdocs: refetching remote man page for %s ..."
             (confdocs--profile-id profile))
    (confdocs--remote-man-start profile)))

(require 'dom)
(defun snp--text (node)
  (cond ((stringp node) node)
        ((consp node) (mapconcat #'snp--text (dom-children node) ""))
        (t "")))
(defun snp--clean (node)
  (string-trim (replace-regexp-in-string "[[:space:]]+" " " (snp--text node))))
(defun snp--flat (node)
  (let (out)
    (cl-labels ((walk (n)
                  (when (consp n)
                    (when (memq (car n) '(dt dd)) (push n out))
                    (dolist (c (dom-children n)) (walk c)))))
      (walk node))
    (nreverse out)))
(defun confdocs-snmpd-remote-parse (html)
  "Parse snmpd.conf HTML with libxml DOM: <dt> directive, <dd> description."
  (let* ((dom (with-temp-buffer
                (insert (or html ""))
                (libxml-parse-html-region (point-min) (point-max))))
         (nodes (snp--flat dom))
         (out nil))
    (while nodes
      (when (and (consp (car nodes)) (eq (car (car nodes)) 'dt))
        (let* ((name (car (split-string (snp--clean (car nodes)) "[[:space:]]+" t)))
               (rest (cdr nodes))
               (doc nil))
          (while (and rest (not doc))
            (when (and (consp (car rest)) (eq (car (car rest)) 'dd))
              (setq doc (snp--clean (car rest))))
            (setq rest (cdr rest)))
          (when (and name doc (not (string-empty-p doc))
                     (let ((case-fold-search nil))
                       (string-match-p "\\`[a-z][a-z0-9_]*\\'" name)))
            (unless (assoc name out) (push (cons name doc) out)))))
      (setq nodes (cdr nodes)))
    ;; Keep malformed headings available as candidates.
    (dolist (dt (dom-by-tag dom 'dt))
      (let ((name (car (split-string (snp--clean dt) "[[:space:]]+" t))))
        (when (and name
                   (let ((case-fold-search nil))
                     (string-match-p "\\`[a-z][a-z0-9_]*\\'" name))
                   (not (assoc name out)))
          (push (cons name "snmpd.conf directive.") out))))
    (dolist (name '("sysLocation" "sysContact" "sysName" "sysServices"
                    "sysDescr" "sysObjectID"))
      (unless (assoc name out)
        (push (cons name "snmpd.conf directive.") out)))
    (nreverse out)))
(require 'dom)
(defun vsftpd--text (node)
  (cond ((stringp node) node)
        ((consp node) (mapconcat #'vsftpd--text (dom-children node) ""))
        (t "")))
(defun vsftpd--clean (node)
  (string-trim (replace-regexp-in-string "[[:space:]]+" " " (vsftpd--text node))))
(defun confdocs-vsftpd-remote-parse (html)
  "Parse vsftpd.conf HTML: dt directive, dd description."
  (let* ((dom (with-temp-buffer
                (insert (or html ""))
                (libxml-parse-html-region (point-min) (point-max))))
         (out nil))
    (dolist (dl (dom-by-tag dom 'dl))
      (let (current)
        (dolist (node (dom-children dl))
          (pcase (car-safe node)
            ('dt (setq current
                       (car (split-string (vsftpd--clean node)
                                          "[[:space:]]+" t))))
            ('dd
             (when (and current
                        (let ((case-fold-search nil))
                          (string-match-p "\\`[a-z][a-z0-9_]*\\'" current)))
               (let ((doc (vsftpd--clean node)))
                 (unless (string-empty-p doc)
                   (if (assoc current out)
                       (setcdr (assoc current out)
                               (concat (cdr (assoc current out)) "\n\n" doc))
                     (push (cons current doc) out))))))))))
    (nreverse out)))

(confdocs-register
 '(:id "vsftpd.conf"
   :match "/vsftpd\\.conf\\'"
   :man ("vsftpd.conf" 5)
   :remote-man "https://linux.die.net/man/5/vsftpd.conf"
   :remote-man-parser confdocs-vsftpd-remote-parse
   :directive-parser confdocs-generic-man-parse))
(defun confdocs--remote-h2-first (html)
  "Parse H2 headings followed by description text."
  (with-temp-buffer
    (insert (or html ""))
    (goto-char (point-min))
    (let (out)
      (while (re-search-forward "<h2[^>]*>\\(.*\\)</h2>" nil t)
        (let* ((heading (confdocs--html-text (match-string 1)))
               (name (car (split-string heading "[[:space:]]+" t)))
               (start (point))
               (next (save-excursion
                       (if (re-search-forward "<h2[^>]*>" nil t)
                           (match-beginning 0)
                         (point-max))))
               (doc (confdocs--html-text
                     (buffer-substring-no-properties start next))))
          (when (and name
                     (let ((case-fold-search nil))
                       (string-match-p "\\`[a-z][a-z0-9_.-]*\\'" name))
                     doc
                     (not (string-empty-p doc))
                     (not (assoc name out)))
            (push (cons name doc) out))
          (goto-char next)))
      (nreverse out))))

(defun confdocs-remote-man-parse (html)
  "Generic linux.die.net parser: H2+P, P+B, DT+DD, then PRE."
  (let ((h2 (confdocs--remote-h2-first html)))
    (if (and h2 (>= (length h2) 3))
        h2
      (let ((defs (confdocs--remote-man-parse-defs html)))
        (if (and defs (>= (length defs) 3))
            defs
          (or (confdocs--remote-pre-parse html)
              defs
              h2))))))
(defun confdocs--remote-pre-parse (html)
  "Parse largest PRE block."
  (let ((pre (confdocs--html-pre-text html)))
    (and pre (confdocs-generic-man-parse pre))))
(defun confdocs--html-all-pre-text (html)
  "Return all PRE blocks in HTML, preserving document order."
  (with-temp-buffer
    (insert (or html ""))
    (goto-char (point-min))
    (let (blocks)
      (while (re-search-forward "<pre[^>]*>" nil t)
        (let ((start (point)))
          (when (search-forward "</pre>" nil t)
            (push (buffer-substring-no-properties start (match-beginning 0))
                  blocks))))
      (let ((s (mapconcat #'identity (nreverse blocks) "\n\n")))
        (setq s (replace-regexp-in-string "<[^>]+>" "" s))
        (setq s (replace-regexp-in-string "&nbsp;" " " s))
        (setq s (replace-regexp-in-string "&amp;" "&" s))
        (setq s (replace-regexp-in-string "&lt;" "<" s))
        (setq s (replace-regexp-in-string "&gt;" ">" s))
        (setq s (replace-regexp-in-string "&quot;" "\"" s))
        (setq s (replace-regexp-in-string "&ldquo;\\|&rdquo;\\|&lsquo;\\|&rsquo;" "" s))
        (setq s (replace-regexp-in-string "[“”‘’]" "" s))
        (confdocs--decode-html s)))))

(defun confdocs-man7-remote-parse (html)
  "Parse a man7.org page by treating all PRE blocks as a man page."
  (let* ((text (confdocs--html-all-pre-text html))
         (docs (and text (confdocs-generic-man-parse text))))
    (or docs (confdocs-remote-man-parse html))))
(defun unbound--html-text (html)
  (confdocs--html-text html))
(defvar confdocs-unbound-options)

(defun confdocs-unbound-remote-parse (html)
  "Parse unbound.conf(5) HTML into clause-aware directive docs."
  (with-temp-buffer
    (insert (or html ""))
    (goto-char (point-min))
    (let ((sections '(("Server Options" . "server")
                      ("Remote Control Options" . "remote-control")
                      ("Stub Zone Options" . "stub-zone")
                      ("Forward Zone Options" . "forward-zone")
                      ("Python Module Options" . "python")))
          (docs nil)
          (opts nil))
      (dolist (pair sections)
        (goto-char (point-min))
        (let ((heading (concat "<h3>" (regexp-quote (car pair)) "</h3>")))
          (when (re-search-forward heading nil t)
            (let* ((start (point))
                   (end (save-excursion
                          (if (re-search-forward "<h3>\\|<h2" nil t)
                              (match-beginning 0) (point-max)))))
              (save-excursion
                (goto-char start)
                (while (re-search-forward "<dt>[[:space:]]*<b>\\([^<]+\\)" end t)
                  (let* ((raw (confdocs--html-text (match-string 1)))
                         (name (and (string-match "\\`\\([a-z0-9-]+\\):" raw)
                                    (match-string 1 raw)))
                         (dstart (point))
                         (dend (save-excursion
                                 (if (re-search-forward "<dt>[[:space:]]*<b>\\|</dl>" end t)
                                     (match-beginning 0) end)))
                         (doc (confdocs--html-text
                               (buffer-substring-no-properties dstart dend))))
                    (when name
                      (unless (assoc name docs)
                        (push (cons name doc) docs))
                      (let ((cell (assoc (cdr pair) opts)))
                        (if cell
                            (cl-pushnew name (cdr cell) :test #'equal)
                          (push (cons (cdr pair) (list name)) opts)))))))))))
      (dolist (cell opts)
        (dolist (name (cdr cell))
          (unless (assoc name docs)
            (push (cons name "unbound.conf option.") docs))))
      (setq confdocs-unbound-options opts)
      (nreverse docs))))

(defconst confdocs-unbound-clauses
  '("server" "remote-control" "stub-zone" "forward-zone" "python"))

(defun confdocs-unbound-clause ()
  (save-excursion
    (when (re-search-backward
           "^[ \t]*\\(server\\|remote-control\\|stub-zone\\|forward-zone\\|python\\):"
           nil t)
      (match-string 1))))

(defun confdocs-unbound-key ()
  "Return the unbound directive symbol at point."
  (save-excursion
    (skip-chars-backward "A-Za-z0-9_.-")
    (let ((beg (point)))
      (skip-chars-forward "A-Za-z0-9_.-")
      (let ((token (buffer-substring-no-properties beg (point))))
        (unless (string-empty-p token)
          (string-remove-suffix ":" token))))))

(defun confdocs-unbound-capf ()
  (when (and confdocs--enabled
             (not (nth 4 (syntax-ppss)))
             (not (looking-at-p "^[[:space:]]*#")))
    (let* ((clause (confdocs-unbound-clause))
           (options (and clause (cdr (assoc clause confdocs-unbound-options))))
           (candidates (if clause options confdocs-unbound-clauses))
           (start (save-excursion (beginning-of-line)
                                  (skip-chars-forward " \t") (point))))
      (when candidates
        (list :beg start :end (point)
              :candidates (mapcar (lambda (s) (concat s ":")) candidates))))))

(defun confdocs-unbound-doc (key)
  (let ((name (string-remove-suffix ":" key)))
    (or (cdr (assoc name confdocs--docs)) "No documentation found.")))

(confdocs-register
 '(:id "unbound.conf"
   :match "/unbound\\.conf\\'"
   :man ("unbound.conf" 5)
   :remote-man "https://linux.die.net/man/5/unbound.conf"
   :remote-man-parser confdocs-unbound-remote-parse
   :directive-parser confdocs-generic-roff-parse
   :fallback-parser confdocs-generic-man-parse
   :capf-function confdocs-unbound-capf
   :key-function confdocs-unbound-key
   :doc-function confdocs-unbound-doc))

;;; Terminal popup wrapping ------------------------------------------------
;;
;; Corfu-popupinfo and eldoc-box already soft-wrap their popup buffers, but
;; on a TTY the child frame can still be clipped: eldoc-box reserves 32 rows
;; and columns for the parent frame, and the Corfu info frame can be narrower
;; than the width used to measure the text.  Hard-wrapping the documentation
;; to the width the popup will actually use keeps every display line inside
;; the frame.  This is only done for confdocs buffers on a text terminal.

(defun confdocs--hard-wrap (text width)
  "Reflow TEXT to WIDTH columns, preserving blank-line paragraph breaks."
  (if (or (not (stringp text))
          (not (numberp width))
          (< width 20))
      text
    (with-temp-buffer
      (insert text)
      (setq-local fill-column width)
      (fill-region (point-min) (point-max))
      (buffer-string))))

(defun confdocs--corfu-info-width ()
  "Return the column width the Corfu info popup will use on a TTY."
  (let* ((frame (and (boundp 'corfu--frame)
                     (frame-live-p corfu--frame)
                     corfu--frame))
         (parent (and frame (frame-parent frame)))
         (cols (if parent (frame-pixel-width parent) (frame-width)))
         (cfx (or (and frame (nth 0 (frame-parameter frame 'corfu--geometry))) 0))
         (margin (* 2 (if (boundp 'corfu-popupinfo-margin-width)
                          (symbol-value 'corfu-popupinfo-margin-width)
                        1)))
         (max-width (if (boundp 'corfu-popupinfo-max-width)
                        (symbol-value 'corfu-popupinfo-max-width)
                      80))
         (available (max (- cfx 2) (- cols cfx 2))))
    (max 20 (min max-width (- available margin)))))

(defun confdocs--eldoc-width ()
  "Return the column width eldoc-box will use for its doc frame on a TTY."
  ;; eldoc-box clamps the width to (frame-pixel-width - 32).
  (max 20 (- (frame-width) 32)))

(defun confdocs--wrap-corfu-info (orig candidate)
  "Around advice for `corfu-popupinfo--show' on a TTY."
  (if (or (display-graphic-p)
          (not (bound-and-true-p confdocs--enabled)))
      (funcall orig candidate)
    (let* ((width (confdocs--corfu-info-width))
           (fn corfu-popupinfo--function))
      (let ((corfu-popupinfo-max-width width)
            (corfu-popupinfo--function
             (lambda (candidate)
               (when-let* ((doc (funcall fn candidate)))
                 (confdocs--hard-wrap doc width)))))
        (funcall orig candidate)))))

(defun confdocs--wrap-eldoc-box (orig str)
  "Around advice for `eldoc-box--display' on a TTY."
  (if (or (display-graphic-p)
          (not (bound-and-true-p confdocs--enabled)))
      (funcall orig str)
    (funcall orig (confdocs--hard-wrap str (confdocs--eldoc-width)))))

(with-eval-after-load 'corfu-popupinfo
  (advice-remove 'corfu-popupinfo--show #'confdocs--wrap-corfu-info)
  (advice-add 'corfu-popupinfo--show :around #'confdocs--wrap-corfu-info))

(with-eval-after-load 'eldoc-box
  (advice-remove 'eldoc-box--display #'confdocs--wrap-eldoc-box)
  (advice-add 'eldoc-box--display :around #'confdocs--wrap-eldoc-box))

(provide 'confdocs)
;;; confdocs.el ends here
