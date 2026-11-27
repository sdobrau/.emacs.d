;;; -*- lexical-binding: t -*-

;; * sort keys

(global-set-key (kbd "C-w") #'kill-region)

;; * set scroll

(setopt
 scroll-conservatively 10000
 maximum-scroll-margin 0.5
 scroll-error-top-bottom nil
 ;; Preserve screen point position when scrolling
 scroll-preserve-screen-position t
 fast-but-imprecise-scrolling t
 ;; counter emacs sluggishness when scrolling very fast
 scroll-margin 9999)

(global-unset-key (kbd "C-M-c")) ;; forgot
(global-unset-key (kbd "C-M-p")) ;; pgtk-preedit-text
(global-unset-key (kbd "M-c")) ;; upcase-word
(global-unset-key (kbd "C-z")) ;; suspend<
(global-unset-key (kbd "C-x C-z")) ;; suspend-frame
(global-unset-key (kbd "C-x C-c")) ;; save-buffers-kill-terminal
(global-unset-key (kbd "C-x C-p")) ;; mark page
(global-unset-key (kbd "C-x f")) ;; fill-column
(global-unset-key (kbd "C-h C-n")) ;; view-emacs-news
(global-unset-key (kbd "ESC [")) ;; when hovering with mouse
(global-unset-key (kbd "M-[")) ;; when hovering with mouse
(global-set-key (kbd "C-c C-f") 'ffap)
(global-unset-key (kbd "C-h t")) ;; help-with-tutorial

;; * Package setup

(defun sd/package--missing-autoloads-p ()
  "Return non-nil if any package directory lacks its `*-autoloads.el` file."
  (when (and (boundp 'package-user-dir)
             (stringp package-user-dir)
             (file-directory-p package-user-dir))
    (catch 'missing
      (dolist (dir (directory-files package-user-dir t "^[^.]" t))
        (when (file-directory-p dir)
          (let* ((base (file-name-nondirectory (directory-file-name dir)))
                 (name (if (string-match "\\`\\(.+\\)-[0-9]" base)
                           (match-string 1 base)
                         base))
                 (autoloads (expand-file-name (format "%s-autoloads.el" name) dir))
                 (main (expand-file-name (format "%s.el" name) dir)))
            (when (and (file-exists-p main)
                       (not (file-exists-p autoloads)))
              (throw 'missing t)))))
      nil)))

(defun sd/package-ensure-autoloads ()
  "Generate missing `*-autoloads.el` files under `package-user-dir`.

This is a *repair* function. We avoid doing any work unless missing autoloads
are detected, because it can require `package`/`compile` and slow down startup."
  (interactive)
  (when (sd/package--missing-autoloads-p)
    (require 'package)
    (dolist (dir (directory-files package-user-dir t "^[^.]" t))
      (when (file-directory-p dir)
        (let* ((base (file-name-nondirectory (directory-file-name dir)))
               (name (if (string-match "\\`\\(.+\\)-[0-9]" base)
                         (match-string 1 base)
                       base))
               (autoloads (expand-file-name (format "%s-autoloads.el" name) dir))
               (main (expand-file-name (format "%s.el" name) dir)))
          (when (and (file-exists-p main)
                     (not (file-exists-p autoloads)))
            (ignore-errors
              (package-generate-autoloads name dir))))))))

(eval-and-compile
  (customize-set-variable
   'package-archives
   '
   (("org" . "https://orgmode.org/elpa/")
    ("melpa" . "https://melpa.org/packages/")
    ("gnu" . "https://elpa.gnu.org/packages/")
    ("nongnu" . "https://elpa.nongnu.org/nongnu/")))

  ;; (package-initialize)

  (customize-set-variable
   'package-user-dir
   (directory-file-name (concat user-emacs-directory "packages/elpa")))

  ;; Avoid "Error loading autoloads" warnings for packages missing
  ;; `*-autoloads.el` files. This is normally a no-op.
  (when (and (fboundp 'sd/package--missing-autoloads-p)
             (sd/package--missing-autoloads-p))
    (sd/package-ensure-autoloads))

  (package-activate-all)
  (customize-set-variable
   'package-archive-priorities
   '(("melpa-stable" . 10) ("melpa" . 20) ("gnu" . 30) ("nongnu" . 40)))
  (customize-set-variable 'package-menu-hide-low-priority nil))
(defun sd/package-refresh-contents (&optional async)
  "Refresh package archive contents.

This is intentionally *not* run on every startup, because it can be slow and
performs network I/O.

With prefix argument ASYNC, refresh asynchronously."
  (interactive "P")
  (if async
      (package-refresh-contents :async)
    (package-refresh-contents)))

;; `use-package` is built-in in Emacs 29+, but require it explicitly.
(require 'use-package)

;; hard dependency, place first

;; * core packages

;;; * vertico, consult, embark, marginalia, orderless

(use-package vertico
  :ensure t
  :custom
  ((vertico-scroll-margin 0) ;; Different scroll margin
   (vertico-count 5) ;; Show more candidates
   (vertico-resize 'grow-only) ;; Grow and shrink the Vertico minibuffer
   (vertico-cycle t)) ;; Enable cycling for `vertico-next/previous'
  :config
  (unless (fboundp 'compat--seconds-to-string)
    (defalias 'compat--seconds-to-string 'seconds-to-string))
  (vertico-mode))

(setopt read-file-name-completion-ignore-case t
        read-buffer-completion-ignore-case t
        completion-ignore-case t)

;; Example configuration for Consult
(use-package consult
  :ensure t
  ;; Replace bindings. Lazily loaded by `use-package'.
  :bind (;; C-c bindings in `mode-specific-map'
         ("C-c M-x" . consult-mode-command)
         ("C-c h" . consult-history)
         ("C-c k" . consult-kmacro)
         ("C-c m" . consult-man)
         ("C-c i" . consult-info)
         ([remap Info-search] . consult-info)
         ;; C-x bindings in `ctl-x-map'
         ("C-x M-:" . consult-complex-command)     ;; orig. repeat-complex-command
         ("C-x b" . consult-buffer)                ;; orig. switch-to-buffer
         ("C-x 4 b" . consult-buffer-other-window) ;; orig. switch-to-buffer-other-window
         ("C-x 5 b" . consult-buffer-other-frame)  ;; orig. switch-to-buffer-other-frame
         ("C-x t b" . consult-buffer-other-tab)    ;; orig. switch-to-buffer-other-tab
         ("C-x r b" . consult-bookmark)            ;; orig. bookmark-jump
         ("C-x p b" . consult-project-buffer)      ;; orig. project-switch-to-buffer
         ;; Custom M-# bindings for fast register access
         ("M-#" . consult-register-load)
         ("M-'" . consult-register-store)          ;; orig. abbrev-prefix-mark (unrelated)
         ("C-M-#" . consult-register)
         ;; Other custom bindings
         ("M-y" . consult-yank-pop)                ;; orig. yank-pop
         ;; M-g bindings in `goto-map'
         ("M-g e" . consult-compile-error)
         ("M-g r" . consult-grep-match)
         ("M-g f" . consult-flymake)               ;; Alternative: consult-flycheck
         ("M-g g" . consult-goto-line)             ;; orig. goto-line
         ("M-g M-g" . consult-goto-line)           ;; orig. goto-line
         ("M-g o" . consult-outline)               ;; Alternative: consult-org-heading
         ("M-g m" . consult-mark)
         ("M-g k" . consult-global-mark)
         ("M-g i" . consult-imenu)
         ("M-g I" . consult-imenu-multi)
         ;; M-s bindings in `search-map'
         ("M-s d" . consult-find)                  ;; Alternative: consult-fd
         ("M-s c" . consult-locate)
         ("M-s g" . consult-grep)
         ("M-s G" . consult-git-grep)
         ("M-s r" . consult-ripgrep)
         ("M-s l" . consult-line)
         ("M-s L" . consult-line-multi)
         ("M-s k" . consult-keep-lines)
         ("M-s u" . consult-focus-lines)
         ;; Isearch integration
         ("M-s e" . consult-isearch-history)
         :map isearch-mode-map
         ("M-e" . consult-isearch-history)         ;; orig. isearch-edit-string
         ("M-s e" . consult-isearch-history)       ;; orig. isearch-edit-string
         ("M-s l" . consult-line)                  ;; needed by consult-line to detect isearch
         ("M-s L" . consult-line-multi)            ;; needed by consult-line to detect isearch
         ;; Minibuffer history
         :map minibuffer-local-map
         ("M-s" . consult-history)                 ;; orig. next-matching-history-element
         ("M-r" . consult-history))                ;; orig. previous-matching-history-element

  ;; The :init configuration is always executed (Not lazy)
  :init

  ;; Tweak the register preview for `consult-register-load',
  ;; `consult-register-store' and the built-in commands.  This improves the
  ;; register formatting, adds thin separator lines, register sorting and hides
  ;; the window mode line.
  (advice-add #'register-preview :override #'consult-register-window)
  (setq register-preview-delay 0.5)

  ;; Use Consult to select xref locations with preview
  (setq xref-show-xrefs-function #'consult-xref
        xref-show-definitions-function #'consult-xref)

  ;; Configure other variables and modes in the :config section,
  ;; after lazily loading the package.
  :config

  ;; Optionally configure preview. The default value
  ;; is 'any, such that any key triggers the preview.
  ;; (setq consult-preview-key 'any)
  ;; (setq consult-preview-key "M-.")
  ;; (setq consult-preview-key '("S-<down>" "S-<up>"))
  ;; For some commands and buffer sources it is useful to configure the
  ;; :preview-key on a per-command basis using the `consult-customize' macro.
  (consult-customize
   consult-theme :preview-key '(:debounce 0.2 any)
   consult-ripgrep consult-git-grep consult-grep consult-man
   consult-bookmark consult-recent-file consult-xref
   consult-source-bookmark consult-source-file-register
   consult-source-recent-file consult-source-project-recent-file
   ;; :preview-key "M-."
   :preview-key '(:debounce 0.4 any))

  ;; Optionally configure the narrowing key.
  ;; Both < and C-+ work reasonably well.
  (setq consult-narrow-key "<") ;; "C-+"

  ;; Optionally make narrowing help available in the minibuffer.
  ;; You may want to use `embark-prefix-help-command' or which-key instead.
  ;; (keymap-set consult-narrow-map (concat consult-narrow-key " ?") #'consult-narrow-help)
  )

(use-package embark
  :ensure t

  :bind
  (("C-." . embark-act)         ;; pick some comfortable binding
   ("C-;" . embark-dwim)        ;; good alternative: M-.
   ("C-h B" . embark-bindings)
   ("C-c e" . embark-export)) ;; alternative for `describe-bindings'

  :init

  ;; Optionally replace the key help with a completing-read interface
  (setopt prefix-help-command #'embark-prefix-help-command)

  :config

  ;; Hide the mode line of the Embark live/completions buffers
  (add-to-list 'display-buffer-alist
               '("\\`\\*Embark Collect \\(Live\\|Completions\\)\\*"
                 nil
                 (window-parameters (mode-line-format . none)))))

;; Consult users will also want the embark-consult package.
(use-package embark-consult
  :ensure t ; only need to install it, embark loads it after consult if found
  :hook
  (embark-collect-mode . consult-preview-at-point-mode))

(use-package marginalia
  :ensure t
  ;; Bind `marginalia-cycle' locally in the minibuffer.  To make the binding
  ;; available in the *Completions* buffer, add it to the
  ;; `completion-list-mode-map'.
  :bind (:map minibuffer-local-map
              ("M-A" . marginalia-cycle))

  ;; The :init section is always executed.
  :init

  ;; Marginalia must be activated in the :init section of use-package such that
  ;; the mode gets enabled right away. Note that this forces loading the
  ;; package.
  (marginalia-mode))

;; Optionally use the `orderless' completion style.
(use-package orderless
  :ensure t
  :custom
  ((orderless-matching-styles '(orderless-flex orderless-prefixes))
   (completion-styles '(orderless basic))
   (completion-category-overrides '((file (styles partial-completion))))
   (completion-category-defaults nil) ;; Disable defaults, use our settings
   (completion-pcm-leading-wildcard t))) ;; Emacs 31: partial-completion behaves like substring
;; Persist history over Emacs restarts. Vertico sorts by history position.
;; (use-package savehist
;;   :init
;;   (savehist-mode))

;; Emacs minibuffer configurations.
(use-package emacs
  :custom
  ;; Enable context menu. `vertico-multiform-mode' adds a menu in the minibuffer
  ;; to switch display modes.
  (context-menu-mode t)
  ;; Support opening new minibuffers from inside existing minibuffers.
  (enable-recursive-minibuffers t)
  ;; Hide commands in M-x which do not work in the current mode.  Vertico
  ;; commands are hidden in normal buffers. This setting is useful beyond
  ;; Vertico.
  (read-extended-command-predicate #'command-completion-default-include-p)
  ;; Do not allow the cursor in the minibuffer prompt
  (minibuffer-prompt-properties
   '(read-only t cursor-intangible t face minibuffer-prompt)))

;;; * corfu

(use-package corfu
  :ensure t
  :init (global-corfu-mode)
  :bind (:map corfu-map
              ("TAB" . corfu-next)
              ([tab] . corfu-next)
              ("C-<tab>" . corfu-previous)
              ("M-d" . corfu-show-documentation)
              ("M-l" . corfu-show-location)
              ;; for eshell and etc
              ("C-n" . corfu-next)
              ("RET" . corfu-insert)
              ("C-p" . corfu-previous)
              ("M-RET" . corfu-insert)
              ("M-n" . corfu-popupinfo-scroll-up)
              ("M-p" . corfu-popupinfo-scroll-down)
              ([backtab] . corfu-previous)
              :map corfu-popupinfo-map :package corfu-popupinfo
              ("M-n" . corfu-popupinfo-scroll-up)
              ("M-p" . corfu-popupinfo-scroll-down))
  :custom
  (corfu-auto nil) ; popup auto on delay
  (corfu-preselect-first t)
  (corfu-min-width 40)
  (corfu-max-width 80)
  (corfu-auto-prefix 1)
  (corfu-separator ?\s) ; for orderless comp, use spc?
  (corfu-quit-at-boundary nil)
  (corfu-quit-no-match 'separator)
  (corfu-echo-documentation t)
  (corfu-auto-delay 0.05)
  (corfu-scroll-margin 5)
  (corfu-count 15)
  (corfu-sort-override-function #'corfu-sort-alpha)
  (corfu-popupinfo-delay 0.5)
  (corfu-popupinfo-max-height 50)
  (corfu-popupinfo-max-width 100)
  :config

  (defun corfu-sort-alpha (cands)
    "Sort CANDS alphabetically, case-insensitively."
    (sort cands (lambda (x y) (string-collate-lessp x y nil t))))

  ;; TODO: consider minibuffer completion for corfu
  ;; (add-to-list 'corfu--frame-parameters `(font . ,my-font))
  (add-hook 'corfu-mode-hook #'corfu-popupinfo-mode))

(use-package corfu-candidate-overlay
  :ensure t
  :hook (corfu-mode-hook . corfu-candidate-overlay-mode))

;;; * core window management

(use-package zoom
  :ensure t
  :init (zoom-mode 1)
  :custom (zoom-minibuffer-preserve-layout t))

(use-package
  winner
  :init (winner-mode)
  :bind ("M-o u" . winner-undo)
  :custom ((winner-ring-size 999) (winner-dont-bind-my-keys t)))

(use-package winum
  :ensure t
  :demand t
  :bind
  (("M-o" . nil) ;; kill-region
   ("M-o 1" . winum-select-window-1)
   ("M-o 2" . winum-select-window-2)
   ("M-o 3" . winum-select-window-3)
   ("M-o 4" . winum-select-window-4)
   ("M-o 5" . winum-select-window-5)
   ("M-o 6" . winum-select-window-6)
   ("M-o 7" . winum-select-window-7)
   ("M-o 8" . winum-select-window-8)
   ("M-o 9" . winum-select-window-9))
  :config (winum-mode)
  :custom
  ((winum-scope 'frame-local)
   (winum-reverse-frame-list nil)
   (winum-auto-assign-0-to-minibuffer nil)
   (winum-auto-setup-mode-line t)))

;;; * magit

(use-package magit
  :ensure t
  :preface
  ;; Signed-off if emacs.signOff true
  ;; https://emacs.stackexchange.com/questions/85157/automatically-adding-signed-off-by-trailers-to-git-commits

  :bind ("C-x M-g" . magit-dispatch))

;; * shell

(setopt confirm-kill-processes nil)
(setopt kill-buffer-query-functions nil)
(setopt shell-command-switch "-c")

(setopt async-shell-command-display-buffer nil)

;; * mail

(setopt
 mm-encrypt-option nil
 mm-sign-option nil
 mml-secure-openpgp-encrypt-to-self t
 mml-secure-openpgp-sign-with-sender t
 mml-secure-smime-encrypt-to-self t
 mml-secure-smime-sign-with-sender t
 ;; composition
 mail-host-address "archlinux"
 mail-user-agent 'message-user-agent
 compose-mail-user-agent-warnings nil
 message-ignored-cited-headers ""
 message-confirm-send t
 message-kill-buffer-on-exit t
 message-forward-as-mime t
 message-wide-reply-confirm-recipients t
 ;; sendmail / smtpmail
 send-mail-function #'smtpmail-send-it
 smtpmail-smtp-server "smtp.gmail.com"
 smtpmail-smtp-service 465
 smtpmail-stream-type 'ssl)

;; * histories and save place

(save-place-mode 1)

;; * Disable the mouse.
(setopt x-mouse-click-focus-ignore-position t)

;; * clipboard
;; Expectable behaviour of clipboard. Cut and paste uses the clipboard
;; and primary selection. When killing text outside Emacs, append it
;; to the clipboard as well.

(setopt
 select-enable-clipboard t
 select-enable-primary t
 save-interprogram-paste-before-kill t)

;; * ai

(use-package agent-shell
  :ensure t
  :custom ((agent-shell-show-cost-indicator t)
           (agent-shell-inhibit-system-sleep nil))
  :config
  ;; With function
  (setq agent-shell-anthropic-authentication
        (agent-shell-anthropic-make-authentication
         :api-key (lambda () (auth-source-pass-get 'secret "claude"))))
  (setq agent-shell-deepseek-authentication
        (agent-shell-deepseek-make-authentication :api-key (lambda ()
                                                             (auth-source-pass-get
                                                              'secret "deepseek"))))
  ;; for mobile
  (setq agent-shell-deepseek-acp-command
        '("acp-multiplex" "dsh" "--profile" "acp")))

(use-package agent-recall
  :ensure t
  :custom ((agent-recall-search-paths '("~/projects"))
           (agent-shell-show-welcome-message nil)))

(use-package agent-shell-consult
  :ensure t
  :bind ("C-x C-b" . agent-shell-consult))

(use-package agent-shell-org-transcript
  :vc (:url "https://github.com/lllShamanlll/agent-shell-org-transcript")
  :custom (agent-shell-org-transcript-directory "~/org/agent-shell/"))

;; ** the mans and unix

(use-package man
  :custom
  ((Man-notify-method 'pushy) ;; in pop-up frame
   (Man-width nil))
  :bind (:map Man-mode-map ("g" . nil) ("g" . consult-imenu)))

;; ** epub

(use-package
  nov
  :ensure t
  :preface
  (defun sd/nov-mode-hook ()
    (turn-on-visual-line-mode))
  :hook (nov-mode-hook . sd/nov-mode-hook)
  :bind
  (
   (:map nov-mode-map ("C-M-a" . backward-paragraph)
         ("C-M-e" . forward-paragraph)
         ("M-n" . nov-next-document)
         ("M-p" . nov-previous-document)
         ;; TODO: forward/back word C-M-f C-M-b org
         ("l" . nov-history-back)
         (";" . nov-history-forward)
         ("M-g i" . consult-imenu)))
  :custom (nov-text-width 80)
  :mode ("\\.epub\\'" . nov-mode)
  :config
  (setopt
   nov-unzip-program (executable-find "bsdtar")
   nov-unzip-args '("-xC" directory "-f" filename))
  (setopt
   nov-shr-rendering-functions
   (append nov-shr-rendering-functions shr-external-rendering-functions)
   nov-header-line-format ""))

;; * buffer

(global-set-key (kbd "C-c h") #'previous-buffer)
(global-set-key (kbd "C-c l") #'next-buffer)

;; Don't ask for confirmation when reverting a buffer
(setopt
 revert-without-query '(".*")
 whitespace-line-column 120
 require-final-newline t)

(setopt large-file-warning-threshold 500000000)

;; * utilities

(lossage-size 5000)

;; Some useful keybindings

(use-package
  recentf
  :ensure t
  :custom
  ((recentf-max-menu-items 200)
   (recentf-max-saved-items 6000)
   (recentf-auto-cleanup t))

  :config
  (setopt recentf-exclude
          `
          (,tramp-file-name-regexp
           "recentf"
           "/elpa/"
           "/elisps/"
           "\\`/tmp/"
           "/\\.git/"
           "/\\.cask/"
           "/tmp/gomi/"
           ".loaddefs.el"
           "/\\.cpanm/"
           "\\.mime-example"
           "\\.ido.last"
           "woman_cache.el"
           "\\`/proc/"
           "\\`/sys/"
           "/ssh\\(x\\)?:"
           "/su\\(do\\)?:"
           "^/usr/include/"
           "/TAGS\\'"
           "COMMIT_EDITMSG\\'"
           "CMakeCache.txt"
           "/bookmarks"
           "\\.gz$"
           "COMMIT_EDITMSG"
           "MERGE_MSG"
           "git-rebase-todo"))
  (recentf-load-list)
  (recentf-mode 1))

;; Automatically append to kill-ring when selecting by mouse
(setopt mouse-drag-copy-region t)

;;;;; * search

(use-package isearch
  :custom
  ((search-highlight t)
   (search-whitespace-regexp ".*?")
   (isearch-lax-whitespace t)
   (isearch-regexp-lax-whitespace nil)
   ;; would be stuck in search otherwise
   (search-nonincremental-instead nil)
   (isearch-lazy-highlight t)
   (isearch-lazy-count t) ;; show match numbers in prompt
   (lazy-highlight-initial-delay 6)
   (lazy-highlight-interval 1)
   (lazy-highlight-no-delay-length 10)
   (lazy-count-prefix-format nil)
   (isearch-lazy-count-suffix-format " (%s/%s)")
   (isearch-yank-on-move 'shift) ;; motion keys yank txt to srch str
   (isearch-allow-scroll 'unlimited) ;; allow scrolling when isearchin
   (isearch-repeat-on-direction-change t)
   (isearch-wrap-pause t))
  :bind
  (
   (:map isearch-mode-map ("C-g" . isearch-cancel)
         ("C-d" . isearch-forward-symbol-at-point) ;; instead of isearch-abort
         ("M-/" . isearch-complete))
   (:map minibuffer-local-isearch-map ("M-/" . isearch-complete-edit) ("C-M-p" . isearch-delete-wrong))))

;; * project

(use-package
  bookmark-in-project
  :ensure t
  :bind
  (("C-x p C-n" . bookmark-in-project-jump-next)
   ("C-x p C-p" . bookmark-in-project-jump-previous)
   ("C-x p m" . bookmark-in-project-toggle)
   ("C-x p RET" . bookmark-in-project-jump)))

;;;;; * undo

(setopt set-mark-command-repeat-pop t)

;; 2. bookmark for bookmark-wide - alt
;; TODO: replace with harpoon?
;; https://github.com/otavioschwanck/harpoon.el

(use-package bookmark
  :custom ((bookmark-fontify nil)
           ;; save bookmark file whenever bookmarks are modified
           (bookmark-save-flag 1)
           (bookmark-version-control t)
           (bookmark-automatically-show-annotations t)))

(use-package
  ring
  :custom
  ((global-mark-ring-max 15000)
   (mark-ring-max 1500)
   (kill-ring-max 1500)
   (kill-do-not-save-duplicates t)))

;;; ** org main

(use-package
  org
  :ensure nil ;; already covered from org-plus-contrib install
  :preface

  (defun sd/org-paste-as-child-subtree (&optional arg)
    "Paste kill as child subtree of tree at point."
    (interactive "P")
    (org-paste-subtree (+ (org-outline-level) 1)))

  (defun sd/org-mode-hook (&optional arg)
    (interactive "P")
    (auto-fill-mode)
    (setq-local fill-column 80)
    (if (display-graphic-p)
        (org-variable-pitch-minor-mode))
    (display-fill-column-indicator-mode)
    (turn-on-visual-line-mode))

  :hook
  (org-mode-hook . sd/org-mode-hook)
  :bind
  ((:map org-mode-map
         ( ;; list
          ("C-c C-x i" . sd/org-paste-as-child-subtree)
          ("C-M-a" . backward-paragraph)
          ("C-M-e" . forward-paragraph)
          ("M-n" . org-next-item)
          ("M-p" . org-previous-item)
          ("M-J" . org-move-subtree-down)
          ("M-K" . org-move-subtree-up)
          ;; don't need archive
          ;; because bookmark
          ("C-c !" . nil) ;; org-timestamp-inactive
          ("M-<up>" . nil)
          ("M-<down>" . nil)
          ("M-<left>" . nil)
          ("M-<right>" . nil)
          ("C-c M-<up>" . org-metaup)
          ("C-c M-<down>" . org-metadown)
          ("C-c M-<left>" . org-metaleft)
          ("C-c M-<right>" . org-metaright)
          ("C-c C-x C-a" . nil)
          ("C-c l" . org-open-at-point-global)
          ("C-c q" . org-set-tags-command)
          ("C-c M-l" . org-store-link)
          ("C-c i" . org-insert-last-stored-link)
          ("C-M-q" . org-fill-paragraph)
          ("C-c a" . org-agenda)
          ("C-," . nil) ;; org-cycle-agenda-files
          ("M-h" . mark-paragraph)
          ("C-M-l" . org-metaright)
          ("C-M-h" . org-metaleft)
          ("C-M-j" . org-metadown)
          ("C-M-k" . org-metaup)
          ("M-L" . org-shiftmetaright)
          ("M-H" . org-shiftmetaleft)
          ("s-<return>" . org-insert-item)
          ("C-c c" . org-capture)
          ("C-c C-l" . nil) ;; org clip link
          ("C-c C-o" . org-open-at-point-global)
          ("C-M-f" . org-forward-heading-same-level)
          ("C-M-b" . org-backward-heading-same-level)
          ("C-M-n" . org-next-visible-heading)
          ("C-M-p" . org-previous-visible-heading)
          ("C-M-u" . outline-up-heading)
          ("C-M-d" . org-down-element)
          ("C-c M-o" . nil)
          ("M-s-n" . org-forward-element)
          ("M-s-p" . org-backward-element)
          ("M-s-u" . org-up-element)
          ("M-s-d" . org-down-element)
          ("C-c '" . org-edit-special)
          ("C-<" . org-babel-previous-src-block)
          ("C->" . org-babel-next-src-block)
          ("C-c C-v w" . org-babel-mark-block)))
   ;; mark-ring
   ("C-c M-a" . org-mark-ring-push)
   ("C-c M-g" . org-mark-ring-goto)
   (:map org-src-mode-map ("C-c C-c" . org-edit-src-exit)))

  :custom
  ((org-ellipsis " ") ;; nothing
   ;; (org-src--allow-write-back nil)
   ;; add id always
   (org-id-link-to-org-use-id nil)
   ;; hide leading stars
   (org-hide-leading-stars t)
   (org-pretty-entities t)
   ;; refile
   (org-refile-targets '((nil (:maxlevel 15))))
   ;; ;; A\B\NewC -> NewC appended to B
   (org-refile-allow-creating-parent-nodes t)
   (org-refile-use-cache nil)
   (org-refile-use-outline-path 'file)
   (org-outline-path-complete-in-steps nil)
   ;; ;; linking
   (org-return-follows-link t)
   (org-tab-follows-link t)
   ;; (org-link-keep-stored-after-insertion nil)
   (org-link-file-path-type 'absolute)

   ;; folding
   (org-startup-folded nil)
   ;; show point when editing invisible region
   (org-catch-invisible-edits 'show)
   (org-M-RET-may-split-line nil)
   ;; ;; when motioning in lists, cycle/circular
   (org-list-use-circular-motion t)
   ;; show headline, ancestors and entries+children in all org views
   (org-show-context-detail t)
   (org-startup-indented nil)
   (org-adapt-indentation nil)
   ;; properties are inherited
   (org-use-property-inheritance t)
   ;; org-use-property-inheritance ("property" "property" ...)
   ;; properties to inherit
   ;; dont display date prompt interpretation
   (org-read-date-display-live nil)
   ;; org clock+occur highlights not removed if
   ;; editing, c-c c-c to remove highlights
   (org-remove-highlights-with-change nil)
   ;; get image width from #+attr keyword in org file,
   ;; otherwise default
   (org-image-actual-width 100)
   ;; depth of org headers parsing for imenu
   (org-element-use-cache nil)
   (org-element-cache-persistent nil)
   (org-imenu-depth 9)
   (org-src-fontify-natively nil)
   (org-fontify-quote-and-verse-blocks t)
   (org-fontify-whole-heading-line t)
   ;; ;; don't ask for confirmation when evaluating with babel
   (org-confirm-babel-evaluate nil)
   (org-link-elisp-confirm-function nil)
   (org-edit-src-auto-save-idle-delay 2)
   (org-edit-src-persistent-message nil)
   (org-edit-src-turn-on-auto-save t)
   (org-hide-block-startup nil)
   (org-cycle-hide-block-startup nil)
   (org-src-ask-before-returning-to-edit-buffer nil)
   (org-src-strip-leading-and-trailing-blank-lines t)
   ;; show dedicated buffer in current window
   (org-src-window-setup 'current-window)
   ;; don’t preserve leading whitespace characters
   (org-src-preserve-indentation nil)
   (org-edit-src-content-indentation 0)
   (org-src-tab-acts-natively t)
   (org-babel-load-languages '
    ((emacs-lisp t)
     (scheme t) (ruby t) (python t)
     ;; (sh t) todo get ob-sh
     ;;(c t)
     (lisp t) (shell t))))

  :config
  (set-face-attribute 'org-link nil :inherit 'org-archived))
;; ** org utilities

(use-package
  org-bookmark-heading
  :ensure t
  :commands
  org-mode
  bookmark-jump
  :custom (org-bookmark-jump-indirect t))

(use-package org-variable-pitch
  :ensure t)

;; * flymake and flycheck
;; make flymake backends work with flycheck

(use-package flymake
  :ensure t
  :bind
  (:map flymake-mode-map ("C-<left>" . flymake-goto-next-error)
        ("C-<right>" . flymake-goto-prev-error)
        ("M-g M-f" . flymake-show-project-diagnostics)))

(use-package flymake-flycheck
  :ensure t
  :hook (flymake-mode-hook . flymake-flycheck-auto))

(use-package flycheck
  :ensure t
  ;; make it fast
  :custom
  ((flycheck-idle-change-delay 5)
   (flycheck-idle-buffer-switch-delay 3)
   (flycheck-indication-mode 'left-fringe)
   (flycheck-deferred-syntax-check nil)
   (flycheck-display-errors-delay 2)
   (flycheck-highlighting-mode 'symbols)
   ;; use load path of current emacs session for checking
   (flycheck-emacs-lisp-load-path 'inherit)
   (flycheck-relevant-error-other-file-show nil)
   ;; when saving
   (flycheck-check-syntax-automatically '(save new-line))
   ;; navigate compilation errors, not standard errors with error
   ;; navigation keys
   (flycheck-standard-error-navigation nil)))

(use-package quick-peek
  :ensure t)

(use-package flycheck-inline
  :after quick-peek
  :ensure t
  :hook (flycheck-mode-hook . flycheck-inline-mode)
  ;; use quick-peek for nice box display
  :config

  (setq flycheck-inline-display-function
        (lambda (msg pos err)
          (let* ((ov (quick-peek-overlay-ensure-at pos))
                 (contents (quick-peek-overlay-contents ov)))
            (setf (quick-peek-overlay-contents ov)
                  (concat contents (when contents "\n") msg))
            (quick-peek-update ov)))
        flycheck-inline-clear-function #'quick-peek-hide))

;; * terminal

(use-package ghostel
  :vc (:url "https://github.com/dakra/ghostel"
            :lisp-dir "lisp"
            :rev :newest)
  :bind (("C-c v v" . ghostel)
         ("C-c v b" . ghostel-list-buffers)
         (:map ghostel-mode-map
               (("M-o" . nil)
                ("M-o 1" . winum-select-window-1)
                ("M-o 2" . winum-select-window-2)
                ("M-o 3" . winum-select-window-3)
                ("M-o 4" . winum-select-window-4)
                ("M-o 5" . winum-select-window-5)
                ("M-o 6" . winum-select-window-6)
                ("M-o 7" . winum-select-window-7)
                ("M-o 8" . winum-select-window-8)
                ("M-o 9" . winum-select-window-9))))
  :custom ((ghostel-keymap-exceptions '("C-g" "C-c" "C-x" "C-u" "C-h" "M-x" "M-:" "C-\\" "M-o"))
           (ghostel-eval-cmds
            '(("find-file" find-file)
              ("find-file-other-window" find-file-other-window)
              ("dired" dired)
              ("magit-status-setup-buffer" magit-status-setup-buffer)
              ("dired-other-window" dired-other-window)
              ("message" message)))
           (ghostel-tramp-shell-integration t)
           (ghostel-module-auto-install 'download)
           (ghostel-max-scrollback 20971520)
           (ghostel-timer-delay 0.005))
  :config
  ;; Use ghostel buffers for *compilation* buffers
  (require 'ghostel-compile)
  (ghostel-compile-global-mode 1)
  ;; Use ghostel for visual commands
  ;; Or use 'ghostel'
  (require 'ghostel-eshell)
  (add-hook 'eshell-load-hook #'ghostel-eshell-visual-command-mode)
  (add-to-list 'project-switch-commands '(ghostel-project "Ghostel") t))

(defun sd/ghostel-mode-hook ()
  (interactive "P")
  (which-key-mode 0)
  (eldoc-mode 0))

(add-hook 'ghostel-mode-hook #'sd/ghostel-mode-hook)

;; ** lsp

(use-package eglot
  :bind ("C-c ." . eglot-code-actions)
  :custom ((eglot-autoshutdown t)
           (eglot-confirm-server-edits nil)
           (eglot-extend-to-xref t)
           (eglot-advertise-cancellation t)))

;; ** js mode

(use-package js-mode
  :hook ((js-mode-hook . js-ts-mode)
         (js-ts-mode-hook . eglot-ensure)))

;; ** eldoc

(use-package eldoc
  :ensure t
  :custom ((eldoc-echo-area-use-multiline-p nil)
           (eldoc-documentation-strategy #'eldoc-documentation-compose)
           (eldoc-idle-delay 0.5))
  :config (global-eldoc-mode))

(use-package eldoc-box :ensure t
  :hook (eldoc-mode-hook . eldoc-box-hover-at-point-mode))

;; ** prog mode

(use-package hl-column
  :ensure t)

(use-package exercism
  :if (not (getenv "IN_DOCKER"))
  :ensure t)

(defun infer-indentation-style ()
  ;; if our source file uses tabs, we use tabs, if spaces spaces, and if
  ;; neither, we use the current indent-tabs-mode
  (let
      (
       (space-count (how-many "^  " (point-min) (point-max)))
       (tab-count (how-many "^\t" (point-min) (point-max))))
    (if (> space-count tab-count)
        (setq indent-tabs-mode nil))
    (if (> tab-count space-count)
        (setq indent-tabs-mode t))))

(defun sd/prog-mode-hook (&optional arg)
  "My setup for `prog-mode'."
  (interactive "P")
  ;; things to disable
  (ispell-minor-mode -1)
  (add-hook 'before-save-hook #'whitespace-cleanup nil t)
  (hl-column-mode)
  ;; global in after-init
  (eldoc-mode)
  ;; visual
  (column-number-mode)
  (visual-line-mode)
  (push '("<=" . ?≤) prettify-symbols-alist)
  (push '(">=" . ?≥) prettify-symbols-alist)
  (setq-local fill-column 80)
  (display-fill-column-indicator-mode)
  (display-line-numbers-mode)
  (which-function-mode)
  (outline-minor-mode)
  (hs-minor-mode)
  (goto-address-prog-mode)
  (show-paren-mode)
  (auto-fill-mode)
  (setq-local indent-tabs-mode nil)
  (infer-indentation-style)
  (electric-indent-local-mode))
(add-hook 'prog-mode-hook #'sd/prog-mode-hook)

;; ** completion

;; ** Parentheses

(use-package paren
  :ensure nil
  :custom
  ((show-paren-style 'parenthesis) ; show matchin paren
   (show-paren-when-point-in-periphery t) ; show when near paren
   (show-paren-delay 0.4)
   (show-paren-when-point-inside-paren t))) ; don’t show when inside paren

;; ** Whitespace

(setopt backward-delete-char-untabify-method 'hungry)

;; ** Indent

(setopt
 indent-tabs-mode nil
 c-basic-offset 2
 sh-basic-offset 2
 ;; tab-stop positions are (2 4 6 8 ...)
 tab-stop-list (number-sequence 2 200 2)
 tab-width 8)

;;; * tree-sitter

;; TODO: get working

(setopt treesit-language-source-alist
        '
        ((awk "https://github.com/Beaglefoot/tree-sitter-awk")
         (bash "https://github.com/tree-sitter/tree-sitter-bash")
         (cmake "https://github.com/uyha/tree-sitter-cmake")
         (css "https://github.com/tree-sitter/tree-sitter-css")
         (elisp "https://github.com/Wilfred/tree-sitter-elisp")
         (go "https://github.com/tree-sitter/tree-sitter-go")
         (html "https://github.com/tree-sitter/tree-sitter-html")
         ;; hyprland
         (hyprlang "https://github.com/tree-sitter-grammars/tree-sitter-hyprlang")
         (javascript
          "https://github.com/tree-sitter/tree-sitter-javascript"
          "master"
          "src")
         (json "https://github.com/tree-sitter/tree-sitter-json")
         (jq "https://github.com/nverno/tree-sitter-jq" nil nil nil)
         (make "https://github.com/alemuller/tree-sitter-make")
         (markdown "https://github.com/ikatyang/tree-sitter-markdown")
         (python "https://github.com/tree-sitter/tree-sitter-python")
         (toml "https://github.com/tree-sitter/tree-sitter-toml")
         (tsx
          "https://github.com/tree-sitter/tree-sitter-typescript"
          "master"
          "tsx/src")
         (typescript
          "https://github.com/tree-sitter/tree-sitter-typescript"
          "master"
          "typescript/src")
         (yaml "https://github.com/ikatyang/tree-sitter-yaml")))

;; just handle everything else
(use-package
  treesit-auto
  :ensure t
  :demand t
  :custom
  ((treesit-auto-install t)
   (treesit-auto-langs '(python bash yaml))
   (treesit-auto-add-to-auto-mode-alist 'all))
  :config
  (treesit-auto-add-to-auto-mode-alist 'all)) ;; all from treesit-auto-langs


;; * dired

(use-package
  dired
  ;; TODO: lazy ?
  :hook
  ((dired-mode-hook . dired-hide-details-mode))
  ;;(dired-mode-hook . dired-async-mode))
  :bind
  ((:map dired-mode-map
         :package dired
         (("w" . dired-copy-filename-as-kill)
          ("e" . wdired-change-to-wdired-mode)
          ("C-c M-s" . dired-do-isearch)
          ("$" . eshell)
          ;; previous eww-open-file but it prompts
          ("w" . browse-url-of-dired-file)
          ("l" . dired-up-directory)
          (";" . dired-next-subdir)))) ;; dired-do-redisplay
  :custom
  (
   (dired-listing-switches "-iafxhlvs --group-directories-first --time-style=long-iso")
   (dired-free-space-args "-ph")
   ;; which files not to display
   (dired-omit-files "^\\.\\|^#.*#$")
   ;; which directories to track
   (dirtrack-list '("^[^:]*:\\(?:\e\\[[0-9]+m\\)?\\([^$#\e]+\\)" 1))
   (ls-lisp-ignore-case t)
   (ls-lisp-dirs-first t)
   (dired-dwim-target t)
   ;; use system's trash can
   (delete-by-moving-to-trash t)
   ;; don’t delete excess backup versions silently
   (delete-old-versions t)
   ;; don't hide symbolic link targets
   (wdired-allow-to-change-permissions nil)
   (wdired-create-parent-directories t)
   (dired-auto-revert-buffer #'dired-directory-changed-p)
   (dired-recursive-deletes 'always)
   (dired-always-read-filesystem t)
   (dired-vc-rename-file t)
   (dired-copy-preserve-time t)
   (dired-clean-confirm-killing-deleted-buffers nil)
   (dired-kill-when-opening-new-dired-buffer t)
   (dired-hide-details-hide-symlink-targets nil)
   (dired-omit-verbose nil) ;; don't show messages when omitting files
   (dired-recursive-copies 'always) ;; always copy recursively
   (find-ls-option '("-print0 | xargs -P4 -0 ls -ldn" . "-ldn"))
   (find-ls-subdir-switches "-ldn")))

;; * look

(use-package kaolin-themes
  :ensure t
  :demand t
  :init

  ;;COMMIT: remove my-toggle
  ;;(my-mode-line-font-small)
  :config
  (load-theme 'kaolin-mono-dark t nil)
  :custom ((kaolin-themes-hl-line-colored nil)
           (kaolin-themes-bold nil)
           (kaolin-themes-italic nil)))

(blink-cursor-mode 0)

(setopt x-stretch-cursor nil
        cursor-in-non-selected-windows nil)

(use-package default-text-scale
  :ensure t
  :bind
  (("C-x C--" . nil) ;; text-scale-adjust
   ("C-x C--" . default-text-scale-decrease)
   ("C-x C-=" . nil) ;; text-scale-adjust
   ("C-x C-=" . default-text-scale-increase))
  :custom ((default-text-scale-amount 5) (text-scale-mode-step 1.1)))

;; * completion and config for yaml using yaml-pro and lang serv

;; * terraform

(use-package consult-flycheck
  :ensure t
  :bind ("M-g f" . consult-flycheck))

(use-package imenu
  :custom (imenu-auto-rescan t))

;; ** global

(use-package jinx
  :ensure t
  :init (global-jinx-mode)
  :custom (jinx-languages "en_GB"))

(use-package exec-path-from-shell
  :ensure t
  :config
  (exec-path-from-shell-copy-envs '("PATH")))
(put 'list-timers 'disabled nil)

(add-to-list 'load-path
             (expand-file-name "lib/emacs-anki" user-emacs-directory))

(use-package emacs-anki
  :custom ((emacs-anki-deck "work::everything")
           (emacs-anki-interval 1)
           (emacs-anki-side 'bottom)))

(use-package
  crux
  :ensure t
  :bind
  ((:map prog-mode-map
         ("C-a" . crux-move-beginning-of-line)
         ("C-c C-j" . crux-top-join-line))
   (:map text-mode-map
         ("C-a" . crux-move-beginning-of-line)
         ("C-o" . crux-smart-open-line-above))))

(use-package
  movement-extras
  :bind
  (
   (:map prog-mode-map ([remap next-line] . zk-phi-next-line)
         ([remap previous-line] . zk-phi-previous-line))
   (:map text-mode-map ([remap next-line] . zk-phi-next-line)
         ([remap previous-line] . zk-phi-previous-line))
   ;; 'python-mode-map' void error when loading this
   ;; do i have to?
   ;; (:map python-mode-map
   ;;  (([remap next-line] . zk-phi-next-line)
   ;;   ([remap previous-line] . zk-phi-previous-line)))
   ;; only forward, backward is default.
   ("M-f" . koek-mtn/next-word)
   ("M-b" . koek-mtn/previous-word)))


(use-package config-docs
  :hook (conf-mode-hook . eldoc-box-hover-at-point-mode)
  :bind (:map conf-mode-map
              ("C-h C-c" . config-docs-show-doc)))

;; Configure Tempel
(use-package tempel
  :bind (("M-+" . tempel-complete) ;; Alternative tempel-expand
         ("M-*" . tempel-insert))

  :init

  ;; Setup completion at point
  (defun tempel-setup-capf ()
    ;; Add the Tempel Capf to `completion-at-point-functions'.  `tempel-expand'
    ;; only triggers on exact matches. We add `tempel-expand' *before* the main
    ;; programming mode Capf, such that it will be tried first.
    (setq-local completion-at-point-functions
                (cons #'tempel-expand completion-at-point-functions))

    ;; Alternatively use `tempel-complete' if you want to see all matches.  Use
    ;; a trigger prefix character in order to prevent Tempel from triggering
    ;; unexpectly.
    ;; (setq-local corfu-auto-trigger "/"
    ;;             completion-at-point-functions
    ;;             (cons (cape-capf-trigger #'tempel-complete ?/)
    ;;                   completion-at-point-functions))
    )

  (add-hook 'conf-mode-hook 'tempel-setup-capf)
  (add-hook 'prog-mode-hook 'tempel-setup-capf)
  (add-hook 'text-mode-hook 'tempel-setup-capf)

  ;; Optionally make the Tempel templates available to Abbrev,
  ;; either locally or globally. `expand-abbrev' is bound to C-x '.
  ;; (add-hook 'prog-mode-hook #'tempel-abbrev-mode)
  ;; (global-tempel-abbrev-mode)
  )

;; Optional: Use the Corfu completion UI
(use-package corfu
  :init
  (global-corfu-mode))

(defun my/ghostel-normal-completion ()
  "Use prefix completion, not Orderless/flex, in Ghostel buffers."
  (setq-local completion-styles '(basic))
  (setq-local completion-category-defaults nil)
  (setq-local completion-category-overrides nil))

(add-hook 'ghostel-mode-hook #'my/ghostel-normal-completion)

(global-auto-revert-mode 1)

(setq-default max-lisp-eval-depth (* 4 65536))
