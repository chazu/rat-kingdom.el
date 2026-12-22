;;; rat-kingdom-reload-test.el --- Tests for reloading -*- lexical-binding: t; -*-

;;; Commentary:

;; Reloading loads every source file again, as `rat-kingdom-reload'
;; does, with the state it touches bound so that other tests are not
;; affected.  It checks that stale defaults are replaced, that nothing
;; is registered twice and that live runs are kept.

;;; Code:

(require 'ert)
(require 'rat-kingdom-test-helper)
(require 'cl-lib)
(require 'rat-kingdom)

(defun rat-kingdom-reload-test--once-each (list)
  "Return non-nil if no element of LIST occurs twice."
  (equal (length list) (length (cl-remove-duplicates list :test #'equal))))

(defmacro rat-kingdom-reload-test--isolated (&rest body)
  "Run BODY with the state reloading changes bound to copies."
  (declare (indent 0) (debug t))
  `(let ((rat-kingdom-run-backend nil)
         (rat-kingdom-story-event-functions rat-kingdom-story-event-functions)
         (rat-kingdom-space-change-functions rat-kingdom-space-change-functions)
         (rat-kingdom-run-idle-functions rat-kingdom-run-idle-functions)
         (kill-emacs-hook kill-emacs-hook)
         (rat-kingdom-reaction--registry
          (copy-sequence rat-kingdom-reaction--registry))
         (rat-kingdom-workflow--table
          (copy-alist rat-kingdom-workflow--table))
         (rat-kingdom-mcp--tools (copy-sequence rat-kingdom-mcp--tools))
         (rat-kingdom-agent-shell--defined-agents
          (copy-alist rat-kingdom-agent-shell--defined-agents))
         (rat-kingdom-run--handles (make-hash-table :test #'equal))
         (rat-kingdom-mode nil)
         (inhibit-message t))
     ,@body))

;; Every source file is in `rat-kingdom--files', the optional ones too.
(ert-deftest rat-kingdom-reload-test-lists-every-file ()
  (let ((directory (rat-kingdom--directory)))
    (should (file-exists-p (expand-file-name "rat-kingdom.el" directory)))
    (should (equal (sort (mapcar #'file-name-base
                                 (directory-files directory nil
                                                  "\\`rat-kingdom.*\\.el\\'"))
                         #'string<)
                   (sort (copy-sequence rat-kingdom--files) #'string<)))
    (dolist (name rat-kingdom--optional-files)
      (should (member name rat-kingdom--files)))))

(defconst rat-kingdom-reload-test--view-files
  '("rat-kingdom-agent-view-store" "rat-kingdom-agent-view")
  "The agent view's files, which rat-kingdom.el does not load.")

(defun rat-kingdom-reload-test--loaded-names (files)
  "Return the base names of FILES, as `rat-kingdom--load-files' returns."
  (mapcar #'file-name-base files))

(defmacro rat-kingdom-reload-test--without-features (hidden &rest body)
  "Run BODY with `featurep' false for each feature in HIDDEN.
Binding `features' does not do this: in Emacs 32, `featurep' ignores a
let-binding of `features'."
  (declare (indent 1) (debug t))
  (let ((original (make-symbol "original")))
    `(let ((,original (symbol-function 'featurep)))
       (cl-letf (((symbol-function 'featurep)
                  (lambda (feature &optional subfeature)
                    (and (not (memq feature ,hidden))
                         (funcall ,original feature subfeature)))))
         ,@body))))

(ert-deftest rat-kingdom-reload-test-leaves-the-view-unloaded ()
  ;; As in an Emacs that has loaded rat-kingdom and never used the view.
  (rat-kingdom-reload-test--isolated
    (rat-kingdom-reload-test--without-features
        '(rat-kingdom-agent-view rat-kingdom-agent-view-store)
      (let ((names (rat-kingdom-reload-test--loaded-names
                    (rat-kingdom--load-files (rat-kingdom--directory)))))
        (should (member "rat-kingdom" names))
        (dolist (name rat-kingdom-reload-test--view-files)
          (should-not (member name names)))))))

(ert-deftest rat-kingdom-reload-test-loads-no-view-in-a-fresh-emacs ()
  ;; Loading rat-kingdom, and then every one of its files again, loads
  ;; neither the view nor vui.  A fresh Emacs checks this, since this
  ;; one may have loaded them for other tests.
  (let* ((directory (rat-kingdom--directory))
         (form `(progn
                  (require 'rat-kingdom)
                  (let ((inhibit-message t))
                    (rat-kingdom--load-files ,directory))
                  (prin1 (list (featurep 'rat-kingdom-agent-view)
                               (featurep 'rat-kingdom-agent-view-store)
                               (featurep 'vui)))))
         (output
          (with-temp-buffer
            (should (eql 0 (call-process
                            (expand-file-name invocation-name
                                              invocation-directory)
                            nil '(t nil) nil
                            "-Q" "--batch" "-L" directory
                            "-L" (rat-kingdom-test-naur-directory)
                            "--eval" (prin1-to-string form))))
            (buffer-string))))
    (should (equal (car (last (split-string output "\n" t)))
                   "(nil nil nil)"))))

(ert-deftest rat-kingdom-reload-test-reloads-the-loaded-view ()
  (require 'rat-kingdom-agent-view)
  (rat-kingdom-reload-test--isolated
    (let ((refresh (symbol-function 'rat-kingdom-agent-view-refresh))
          (track (symbol-function 'rat-kingdom-agent-view-store-track))
          (sessions rat-kingdom-agent-view--sessions)
          (map rat-kingdom-agent-view-mode-map))
      (unwind-protect
          (progn
            ;; What an Emacs that loaded an older version holds.
            (fset 'rat-kingdom-agent-view-refresh #'ignore)
            (fset 'rat-kingdom-agent-view-store-track #'ignore)
            (let ((names (rat-kingdom-reload-test--loaded-names
                          (rat-kingdom--load-files (rat-kingdom--directory)))))
              (dolist (name rat-kingdom-reload-test--view-files)
                (should (member name names)))
              ;; The store comes before the view, which requires it.
              (should (< (seq-position names "rat-kingdom-agent-view-store")
                         (seq-position names "rat-kingdom-agent-view"))))
            (should-not (eq (symbol-function 'rat-kingdom-agent-view-refresh)
                            #'ignore))
            (should-not (eq (symbol-function
                             'rat-kingdom-agent-view-store-track)
                            #'ignore))
            ;; The view's keymap is made again; the tracked sessions stay.
            (should (keymapp rat-kingdom-agent-view-mode-map))
            (should-not (eq rat-kingdom-agent-view-mode-map map))
            (should (eq rat-kingdom-agent-view--sessions sessions)))
        (fset 'rat-kingdom-agent-view-refresh refresh)
        (fset 'rat-kingdom-agent-view-store-track track)))))

(ert-deftest rat-kingdom-reload-test-reloads-only-the-loaded-store ()
  ;; `rat-kingdom-agent-view-tracking-mode' loads the store alone.
  (require 'rat-kingdom-agent-view-store)
  (rat-kingdom-reload-test--isolated
    (rat-kingdom-reload-test--without-features '(rat-kingdom-agent-view)
      (let ((names (rat-kingdom-reload-test--loaded-names
                    (rat-kingdom--load-files (rat-kingdom--directory)))))
        (should (member "rat-kingdom-agent-view-store" names))
        (should-not (member "rat-kingdom-agent-view" names))))))

(ert-deftest rat-kingdom-reload-test-autoloads-the-view ()
  ;; The view's commands are autoloaded from their own files.
  (let* ((temp (make-temp-file "rat-kingdom-loaddefs-" t))
         ;; `loaddefs-generate' writes nothing to a file that exists, so
         ;; the output is a new file in a temporary directory.
         (output (expand-file-name "loaddefs.el" temp))
         (forms nil))
    (unwind-protect
        (progn
          (let ((inhibit-message t))
            (loaddefs-generate (rat-kingdom--directory) output))
          (with-temp-buffer
            (insert-file-contents output)
            (condition-case nil
                (while t (push (read (current-buffer)) forms))
              (end-of-file nil))))
      (delete-directory temp t))
    (let ((autoloads
           (delq nil (mapcar (lambda (form)
                               (when (eq (car-safe form) 'autoload)
                                 ;; The file is named relative to the
                                 ;; output's directory.
                                 (cons (cadr (cadr form))
                                       (file-name-nondirectory
                                        (nth 2 form)))))
                             forms))))
      (pcase-dolist (`(,command . ,file)
                     '((rat-kingdom-agent-view . "rat-kingdom-agent-view")
                       (rat-kingdom-agent-view-new . "rat-kingdom-agent-view")
                       (rat-kingdom-agent-view-tracking-mode
                        . "rat-kingdom-agent-view-store")))
        (should (equal (alist-get command autoloads) file))))))

(ert-deftest rat-kingdom-reload-test-replaces-stale-defaults ()
  (rat-kingdom-reload-test--isolated
    ;; What an Emacs that loaded an older version holds.
    (setq rat-kingdom-run-backend
          (list :start #'rat-kingdom-agent-shell-start
                :stop #'rat-kingdom-agent-shell-stop)
          rat-kingdom-story-event-functions nil)
    (puthash "S-1.1" 'handle rat-kingdom-run--handles)
    (let ((handles rat-kingdom-run--handles)
          (reactions (length rat-kingdom-reaction--registry))
          (workflows (length rat-kingdom-workflow--table))
          (tools (length rat-kingdom-mcp--tools)))
      (rat-kingdom-reload)
      (rat-kingdom-reload)
      (should-not rat-kingdom-run-backend)
      (should (eq (rat-kingdom-run--backend :send)
                  #'rat-kingdom-agent-shell-send))
      (dolist (function '(rat-kingdom-story--announce
                          rat-kingdom-task-story-event
                          rat-kingdom-king--news))
        (should (eql (cl-count function rat-kingdom-story-event-functions)
                     1)))
      (dolist (hook (list rat-kingdom-story-event-functions
                          rat-kingdom-space-change-functions
                          rat-kingdom-run-idle-functions
                          kill-emacs-hook))
        (should (rat-kingdom-reload-test--once-each hook)))
      (should (memq #'rat-kingdom-run--note-dying kill-emacs-hook))
      (should (rat-kingdom-reload-test--once-each
               (mapcar #'rat-kingdom-reaction-name
                       rat-kingdom-reaction--registry)))
      (should (rat-kingdom-reload-test--once-each
               (mapcar #'car rat-kingdom-workflow--table)))
      ;; A name may be defined for several roles, but no role is
      ;; offered it twice.
      (dolist (role '(king rat foreman))
        (should (rat-kingdom-reload-test--once-each
                 (rat-kingdom-mcp-tool-names role))))
      (should (eql (length rat-kingdom-reaction--registry) reactions))
      (should (eql (length rat-kingdom-workflow--table) workflows))
      (should (eql (length rat-kingdom-mcp--tools) tools))
      (should (eq rat-kingdom-run--handles handles))
      (should (eq (rat-kingdom-run-handle "S-1.1") 'handle)))))

(ert-deftest rat-kingdom-reload-test-keeps-agent-kinds ()
  (rat-kingdom-reload-test--isolated
    (setq rat-kingdom-agent-shell--defined-agents nil)
    (rat-kingdom-agent-shell-define-agent 'other #'ignore)
    (rat-kingdom-agent-shell-define-agent 'other #'identity)
    (rat-kingdom-reload)
    (rat-kingdom-reload)
    ;; The built-in kinds are there once each, and so is one defined
    ;; before the reload, as last defined.
    (should (equal (rat-kingdom-agent-names) '("other" "claude" "codex")))
    (should (eq (alist-get 'other (rat-kingdom-agent-shell-agents))
                #'identity))
    (should (eq (alist-get 'codex (rat-kingdom-agent-shell-agents))
                'rat-kingdom-agent-shell-codex-config))
    ;; Loading the package does not load Codex's or Claude's adapter.
    (should-not (featurep 'agent-shell-openai))
    (should (equal (rat-kingdom-agent-name nil) "claude"))))

(ert-deftest rat-kingdom-reload-test-says-what-happened-to-the-king ()
  (rat-kingdom-reload-test--isolated
    (let (said)
      (cl-letf (((symbol-function 'rat-kingdom--load-files) #'ignore)
                ((symbol-function 'rat-kingdom-space-default) #'ignore)
                ((symbol-function 'message)
                 (lambda (format &rest args)
                   (setq said (apply #'format format args)))))
        ;; No king running: refresh is not even asked.
        (cl-letf (((symbol-function 'rat-kingdom-king-refresh)
                   (lambda (_space) (error "Not expected"))))
          (rat-kingdom-reload)
          (should (string-prefix-p "rat-kingdom: reloaded" said))
          (should-not (string-search "the king" said)))
        (puthash "king" 'handle rat-kingdom-run--handles)
        (dolist (case '((nil . nil)
                        (restarted . "its session was restarted in place")
                        (deferred . "will be restarted in place when it \
next ends a turn")
                        (changed . "M-x rat-kingdom-king-restart gives them")))
          (cl-letf (((symbol-function 'rat-kingdom-king-refresh)
                     (lambda (_space) (car case))))
            (rat-kingdom-reload)
            (if (cdr case)
                (should (string-search (cdr case) said))
              (should-not (string-search "the king" said)))))))))

(ert-deftest rat-kingdom-reload-test-keeps-a-custom-backend ()
  (rat-kingdom-reload-test--isolated
    (setq rat-kingdom-run-backend (list :start #'ignore :stop #'ignore))
    (rat-kingdom--load-files (rat-kingdom--directory))
    (should (eq (rat-kingdom-run--backend :start) #'ignore))))

(ert-deftest rat-kingdom-reload-test-redefining-keeps-reaction-state ()
  (rat-kingdom-reload-test--isolated
    (setq rat-kingdom-reaction--registry nil)
    (rat-kingdom-defreaction rat-kingdom-reload-test-eat :take (available) nil)
    (let ((reaction (rat-kingdom-reaction-get 'rat-kingdom-reload-test-eat)))
      (setf (rat-kingdom-reaction-enabled reaction) nil
            (rat-kingdom-reaction-fired reaction) 3))
    (rat-kingdom-defreaction rat-kingdom-reload-test-eat :take (story) nil)
    (let ((reaction (rat-kingdom-reaction-get 'rat-kingdom-reload-test-eat)))
      (should (equal (rat-kingdom-reaction-take reaction) '((story))))
      (should-not (rat-kingdom-reaction-enabled reaction))
      (should (eql (rat-kingdom-reaction-fired reaction) 3)))))

(ert-deftest rat-kingdom-reload-test-send-without-send-warns-once ()
  (rat-kingdom-reload-test--isolated
    (let ((rat-kingdom-run-backend (list :start #'ignore :stop #'ignore))
          (rat-kingdom-run--warned-no-send nil)
          (warnings 0))
      (puthash "S-1.1" 'handle rat-kingdom-run--handles)
      (cl-letf (((symbol-function 'display-warning)
                 (lambda (&rest _) (cl-incf warnings))))
        (should-not (rat-kingdom-run-send "S-1.1" "hello"))
        (should-not (rat-kingdom-run-send "S-1.1" "hello")))
      (should (eql warnings 1)))))

(ert-deftest rat-kingdom-reload-test-categories ()
  (should (eq (rat-kingdom-space-category-modality 'story) 'linear))
  (should-not (rat-kingdom-space-category-modality 'no-such-category))
  (let ((rat-kingdom-space-categories nil))
    (rat-kingdom-space-define-category 'tick 'affine)
    (should (eq (rat-kingdom-space-category-modality 'tick) 'affine))
    (should (eq (rat-kingdom-space-category-modality 'story) 'linear))))

(provide 'rat-kingdom-reload-test)
;;; rat-kingdom-reload-test.el ends here
