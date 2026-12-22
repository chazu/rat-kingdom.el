;;; rat-kingdom-agent-view-test.el --- Tests for the agent view -*- lexical-binding: t; -*-

;;; Commentary:

;; Batch tests for the agent view, the dashboard built on vui.  vui is
;; a dependency of rat-kingdom, and Eldev gets it from MELPA, so these
;; tests always run.
;;
;; They run without agent-shell.  A fake shell is a buffer with a
;; buffer-local `agent-shell--state' alist and a live pipe process; the
;; helpers that make one are in rat-kingdom-agent-view-store-test.el.
;; A fake run buffer is a fake shell marked with a run's id, as the
;; agent-shell backend marks its buffers, and the runs are recorded in
;; the space of the fixture of rat-kingdom-story-test.el.

;;; Code:

(require 'ert)
(require 'rat-kingdom-test-helper)
(require 'cl-lib)
(require 'vui)
(require 'rat-kingdom-agent-view)
(require 'rat-kingdom-agent-view-store-test)
(require 'rat-kingdom)
(require 'rat-kingdom-story-test)
(require 'rat-kingdom-buffer-run-test)

(defvar agent-shell--state)
(defvar agent-shell-cwd-function)

(vui-defcomponent rat-kingdom-agent-view-test--greeting (name)
  "A component that greets NAME."
  :render (vui-text (format "Hello, %s" name)))

(ert-deftest rat-kingdom-agent-view-test-vui-renders ()
  (with-temp-buffer
    (vui-render (vui-component 'rat-kingdom-agent-view-test--greeting
                               :name "rat")
                (current-buffer))
    (should (equal (buffer-substring-no-properties (point-min) (point-max))
                   "Hello, rat"))))

;;;; Helpers

(defun rat-kingdom-agent-view-test--state ()
  "Return a fake agent-shell state alist."
  (rat-kingdom-agent-view-store-test--state))

(defun rat-kingdom-agent-view-test--emit (buffer event &rest data)
  "Feed EVENT with DATA (a plist) to BUFFER's session."
  (apply #'rat-kingdom-agent-view-store-test--emit buffer event data))

(defmacro rat-kingdom-agent-view-test--with-shell (binding &rest body)
  "Run BODY with (VAR STATE) BINDING bound to a tracked fake shell buffer."
  (declare (indent 1))
  `(rat-kingdom-agent-view-store-test--with-shell ,binding ,@body))

(defun rat-kingdom-agent-view-test--session (buffer)
  "Return the session tracked for BUFFER."
  (rat-kingdom-agent-view-store-get buffer))

(defun rat-kingdom-agent-view-test--render-buffer (fn)
  "Render the dashboard into a scratch buffer and call FN there."
  (let ((view (generate-new-buffer " *rat-kingdom-agent-view-test*")))
    (unwind-protect
        (with-current-buffer view
          (rat-kingdom-agent-view-mode)
          (vui-render (vui-component 'rat-kingdom-agent-view-dashboard) view)
          (vui-flush-sync)
          (funcall fn))
      (kill-buffer view))))

(defun rat-kingdom-agent-view-test--render-text ()
  "Render the dashboard into a scratch buffer and return its text."
  (rat-kingdom-agent-view-test--render-buffer
   (lambda () (buffer-substring-no-properties (point-min) (point-max)))))

(defun rat-kingdom-agent-view-test--working (shell cwd)
  "Make SHELL's session work in CWD, running a tool."
  (rat-kingdom-agent-view-test--emit shell 'input-submitted)
  (rat-kingdom-agent-view-test--emit shell 'tool-call-update
                                     :tool-call '((:title . "Run npm test")))
  (setf (rat-kingdom-agent-view-session-cwd
         (rat-kingdom-agent-view-test--session shell))
        cwd))

(defun rat-kingdom-agent-view-test--width ()
  "Return the width cards are laid out to in a buffer with no window."
  (with-temp-buffer (rat-kingdom-agent-view--width)))

(defun rat-kingdom-agent-view-test--permission (shell &optional kind)
  "Give SHELL a pending permission request with one Allow action.
KIND, when non-nil, is the tool call's kind."
  (with-current-buffer shell
    (setf (alist-get :tool-calls agent-shell--state)
          (list (cons "t1" (append
                            (list (cons :title "Edit src/auth.ts"))
                            (when kind (list (cons :kind kind)))
                            (list (cons :permission-request-id 7)
                                  (cons :permission-actions
                                        (list '((:option . "Allow")
                                                (:kind . "allow_once")
                                                (:option-id . "allow")))))))))))

;;;; Formatting

(ert-deftest rat-kingdom-agent-view-test-formatting ()
  (should (equal (rat-kingdom-agent-view--duration 252) "4m12s"))
  (should (equal (rat-kingdom-agent-view--duration 7) "7s"))
  (should (equal (rat-kingdom-agent-view--tokens 45200) "45.2k"))
  (should (equal (rat-kingdom-agent-view--usage-text
                  '((:context-used . 45200) (:context-size . 200000)
                    (:cost-amount . 0.42)))
                 "ctx 45.2k/200.0k (23%) · $0.42")))

(ert-deftest rat-kingdom-agent-view-test-short-dir ()
  (should (equal (rat-kingdom-agent-view--short-dir "~/dev/x" 20) "~/dev/x"))
  (should (equal (rat-kingdom-agent-view--short-dir "~/dev/birnam/birnam" 16)
                 "…/birnam/birnam"))
  (should (equal (rat-kingdom-agent-view--short-dir "~/dev/birnam/birnam" 10)
                 "…/birnam"))
  (should (equal (rat-kingdom-agent-view--short-dir
                  "~/dev/averyverylongname" 8)
                 "…ongname"))
  (should (equal (rat-kingdom-agent-view--short-dir nil 10) "")))

;;;; Rendering

(ert-deftest rat-kingdom-agent-view-test-render-dir ()
  ;; The old layout, with the directory just left of the time, still works.
  (rat-kingdom-agent-view-test--with-shell
      (shell (rat-kingdom-agent-view-test--state))
    (rat-kingdom-agent-view-test--emit shell 'input-submitted)
    (setf (rat-kingdom-agent-view-session-cwd
           (rat-kingdom-agent-view-test--session shell))
          "~/w/proj")
    (let ((rat-kingdom-agent-view-compact nil)
          (rat-kingdom-agent-view-card-header-format
           '(:left (status title) :right (agent dir clock))))
      (should (string-match-p
               "WORKING +Refactor auth middleware +Claude  ~/w/proj +[0-9]+s\n"
               (rat-kingdom-agent-view-test--render-text))))
    (let ((rat-kingdom-agent-view-compact t)
          (rat-kingdom-agent-view-card-compact-format
           '(:left (status title activity) :right (dir clock))))
      (should (string-match-p
               "WORKING +Refactor auth middleware +~/w/proj +[0-9]+s\n?\\'"
               (rat-kingdom-agent-view-test--render-text))))))

(ert-deftest rat-kingdom-agent-view-test-render ()
  (rat-kingdom-agent-view-test--with-shell
      (shell (rat-kingdom-agent-view-test--state))
    (rat-kingdom-agent-view-test--emit shell 'input-submitted)
    (rat-kingdom-agent-view-test--permission shell "edit")
    (rat-kingdom-agent-view-test--emit shell 'permission-request
                                       :tool-call-id "t1")
    (let ((rat-kingdom-agent-view-compact nil))
      (rat-kingdom-agent-view-test--render-buffer
       (lambda ()
         (let ((text (buffer-string)))
           (should (string-match-p "NEEDS YOU" text))
           (should (string-match-p "Refactor auth middleware" text))
           (should (string-match-p "edit: Edit src/auth.ts" text))
           (should (string-match-p " Allow " text))
           (should (string-match-p "Opus 5.5" text)))
         ;; The card is findable from anywhere on it.
         (goto-char (point-min))
         (search-forward "Opus 5.5")
         (should (eq (rat-kingdom-agent-view--buffer-at-point) shell))
         (goto-char (point-min))
         (rat-kingdom-agent-view-next)
         (should (eq (rat-kingdom-agent-view--buffer-at-point) shell)))))))

(ert-deftest rat-kingdom-agent-view-test-compact ()
  (rat-kingdom-agent-view-test--with-shell
      (shell (rat-kingdom-agent-view-test--state))
    (rat-kingdom-agent-view-test--emit shell 'input-submitted)
    (rat-kingdom-agent-view-test--emit shell 'tool-call-update
                                       :tool-call '((:title . "Run npm test")))
    (let* ((rat-kingdom-agent-view-compact t)
           (text (rat-kingdom-agent-view-test--render-text))
           (lines (split-string text "\n" t)))
      ;; One line for the working card: no header, meta line, buttons or
      ;; footer.
      (should (= (length lines) 1))
      (should (string-match-p
               "WORKING +[^ ]+ +Refactor auth middleware +↳ Run npm test"
               text))
      (should-not (string-match-p "Opus 5.5\\| Open \\|help" text)))
    ;; A pending permission opens the card up.
    (rat-kingdom-agent-view-test--permission shell)
    (rat-kingdom-agent-view-test--emit shell 'permission-request
                                       :tool-call-id "t1")
    (let* ((rat-kingdom-agent-view-compact t)
           (text (rat-kingdom-agent-view-test--render-text)))
      (should (string-match-p "NEEDS YOU" text))
      (should (string-match-p "Edit src/auth.ts" text))
      (should (string-match-p " Allow " text)))))

(ert-deftest rat-kingdom-agent-view-test-compact-auto-without-window ()
  ;; With no window to measure, auto keeps the full cards.
  (rat-kingdom-agent-view-test--with-shell
      (shell (rat-kingdom-agent-view-test--state))
    (let ((rat-kingdom-agent-view-compact 'auto))
      (should (string-match-p "Opus 5.5"
                              (rat-kingdom-agent-view-test--render-text))))))

(ert-deftest rat-kingdom-agent-view-test-render-empty ()
  (let ((rat-kingdom-agent-view--sessions (make-hash-table :test #'eq)))
    (should (string-match-p "No agent sessions yet"
                            (rat-kingdom-agent-view-test--render-text)))))

;;;; New sessions

(ert-deftest rat-kingdom-agent-view-test-new-starts-in-directory ()
  ;; The shell starts in the chosen directory, and the new shell keeps
  ;; it as its working directory rather than a wider project root.
  (let* ((dir (file-name-as-directory
               (make-temp-file "rat-kingdom-agent-view-new-" t)))
         (old (generate-new-buffer " *old-shell*"))
         (new (generate-new-buffer " *new-shell*"))
         (shells (list old))
         (agent-shell-cwd-function nil)
         seen)
    (unwind-protect
        (cl-letf (((symbol-function 'agent-shell-buffers) (lambda () shells))
                  ((symbol-function 'agent-shell-new-shell)
                   (lambda ()
                     (setq seen (list default-directory
                                      (funcall agent-shell-cwd-function)))
                     (push new shells))))
          (rat-kingdom-agent-view-new dir)
          (should (equal seen (list dir dir)))
          (should (equal (funcall (buffer-local-value
                                   'agent-shell-cwd-function new))
                         dir))
          (should-not (local-variable-p 'agent-shell-cwd-function old)))
      (kill-buffer old)
      (kill-buffer new)
      (delete-directory dir))))

(ert-deftest rat-kingdom-agent-view-test-new-directory-default ()
  ;; The prompt offers the directory of the session at point.
  (rat-kingdom-agent-view-test--with-shell
      (shell (rat-kingdom-agent-view-test--state))
    (with-current-buffer shell (setq default-directory "/tmp/proj/"))
    (cl-letf (((symbol-function 'rat-kingdom-agent-view--buffer-at-point)
               (lambda () shell)))
      (should (equal (rat-kingdom-agent-view--new-directory-default)
                     "/tmp/proj/")))
    (let ((default-directory "/tmp/other/"))
      (cl-letf (((symbol-function 'rat-kingdom-agent-view--buffer-at-point)
                 #'ignore))
        (should (equal (rat-kingdom-agent-view--new-directory-default)
                       "/tmp/other/"))))))

;;;; Card layout

(ert-deftest rat-kingdom-agent-view-test-layout-default-order ()
  ;; Status, then project, then title, in compact and full cards.
  (rat-kingdom-agent-view-test--with-shell
      (shell (rat-kingdom-agent-view-test--state))
    (rat-kingdom-agent-view-test--working shell "/nowhere/myproj")
    (dolist (compact '(t nil))
      (let ((rat-kingdom-agent-view-compact compact))
        (should (string-match-p
                 "\\`  . WORKING +myproj  Refactor auth middleware "
                 (rat-kingdom-agent-view-test--render-text)))))))

(ert-deftest rat-kingdom-agent-view-test-layout-custom-order ()
  (rat-kingdom-agent-view-test--with-shell
      (shell (rat-kingdom-agent-view-test--state))
    (rat-kingdom-agent-view-test--working shell "/nowhere/myproj")
    (let ((rat-kingdom-agent-view-compact t)
          (rat-kingdom-agent-view-card-compact-format
           '(:left (title status) :right (project agent))))
      (should (string-match-p
               "\\` Refactor auth middleware   . WORKING +myproj  Claude\\'"
               (string-trim-right (rat-kingdom-agent-view-test--render-text)))))))

(ert-deftest rat-kingdom-agent-view-test-layout-custom-part ()
  (rat-kingdom-agent-view-test--with-shell
      (shell (rat-kingdom-agent-view-test--state))
    (rat-kingdom-agent-view-test--working shell "/nowhere/myproj")
    (let* ((branch "main")
           (rat-kingdom-agent-view-compact t)
           (rat-kingdom-agent-view-card-compact-format
            '(:left (status branch title) :right (clock)))
           (rat-kingdom-agent-view-card-parts
            (cons (cons 'branch (lambda (_session status)
                                  (when (eq status 'working) branch)))
                  rat-kingdom-agent-view-card-parts)))
      (should (string-match-p "WORKING +main  Refactor auth middleware"
                              (rat-kingdom-agent-view-test--render-text)))
      ;; nil leaves the part out.
      (setq branch nil)
      (should (string-match-p "WORKING +Refactor auth middleware"
                              (rat-kingdom-agent-view-test--render-text)))
      ;; A built-in part can be drawn differently.
      (let ((rat-kingdom-agent-view-card-parts
             (cons '(title . (lambda (_s _st) "Custom title"))
                   rat-kingdom-agent-view-card-parts)))
        (should (string-match-p "WORKING +Custom title"
                                (rat-kingdom-agent-view-test--render-text)))))))

(ert-deftest rat-kingdom-agent-view-test-layout-fits-width ()
  (rat-kingdom-agent-view-test--with-shell
      (shell (rat-kingdom-agent-view-test--state))
    (rat-kingdom-agent-view-test--working
     shell (concat "/nowhere/" (make-string 40 ?p)))
    (setf (rat-kingdom-agent-view-session-title
           (rat-kingdom-agent-view-test--session shell))
          (make-string 200 ?t))
    (dolist (compact '(t nil))
      (let* ((rat-kingdom-agent-view-compact compact)
             (line (car (split-string
                         (rat-kingdom-agent-view-test--render-text) "\n"))))
        ;; The card is indented by one column.
        (should (= (string-width line)
                   (1+ (rat-kingdom-agent-view-test--width))))
        (should (string-match-p (format " %s… " (make-string 23 ?p)) line))
        (should (string-match-p "t… " line))
        (should (string-match-p "[0-9]s\\'" line))))))

(ert-deftest rat-kingdom-agent-view-test-layout-aligns-titles ()
  ;; Titles line up when projects differ in length.
  (rat-kingdom-agent-view-test--with-shell
      (shell (rat-kingdom-agent-view-test--state))
    (rat-kingdom-agent-view-test--working shell "/nowhere/a")
    (let ((other (generate-new-buffer " *fake-shell-2*")))
      (unwind-protect
          (progn
            (with-current-buffer other
              (setq-local agent-shell--state
                          (rat-kingdom-agent-view-test--state))
              (make-pipe-process :name "fake-shell-2" :buffer other
                                 :noquery t))
            (puthash other (rat-kingdom-agent-view--sync
                            (rat-kingdom-agent-view-session--create
                             :buffer other :created (cons 0 1)))
                     rat-kingdom-agent-view--sessions)
            (rat-kingdom-agent-view-test--working
             other "/nowhere/longer-project")
            (let* ((rat-kingdom-agent-view-compact t)
                   (lines (split-string
                           (rat-kingdom-agent-view-test--render-text) "\n" t)))
              (should (= (length lines) 2))
              (should (apply #'= (mapcar (lambda (line)
                                           (string-match "Refactor" line))
                                         lines)))))
        (let ((kill-buffer-query-functions nil))
          (kill-buffer other))))))

(ert-deftest rat-kingdom-agent-view-test-layout-card-at-point ()
  ;; Whatever comes first carries the card's buffer.
  (rat-kingdom-agent-view-test--with-shell
      (shell (rat-kingdom-agent-view-test--state))
    (rat-kingdom-agent-view-test--working shell "/nowhere/myproj")
    (dolist (format '((:left (status project title activity) :right (clock))
                      (:left (title status) :right (clock))
                      (:left () :right (clock))))
      (let ((rat-kingdom-agent-view-compact t)
            (rat-kingdom-agent-view-card-compact-format format))
        (rat-kingdom-agent-view-test--render-buffer
         (lambda ()
           (should (eq (get-text-property 3 'rat-kingdom-agent-view-buffer)
                       shell))
           (goto-char (point-max))
           (skip-chars-backward " \n")
           (should (eq (rat-kingdom-agent-view--buffer-at-point) shell))
           (goto-char (point-min))
           (rat-kingdom-agent-view-next)
           (should (eq (rat-kingdom-agent-view--buffer-at-point) shell))))))))

;;;; Project names

(ert-deftest rat-kingdom-agent-view-test-project-name-worktree ()
  ;; A directory is not read as a rat-kingdom worktree: a run's card
  ;; takes its repository from the run.
  (let ((rat-kingdom-agent-view--project-names
         (make-hash-table :test #'equal)))
    (should (equal (rat-kingdom-agent-view-project-name
                    "/nowhere/rat-kingdom/worktrees/myrepo/S-1")
                   "S-1"))))

(ert-deftest rat-kingdom-agent-view-test-project-name-git ()
  (skip-unless (executable-find "git"))
  (let* ((rat-kingdom-agent-view--project-names
          (make-hash-table :test #'equal))
         (top (make-temp-file "rat-kingdom-agent-view-git-" t))
         (sub (expand-file-name "a/b" top))
         (calls 0)
         (toplevel (symbol-function 'rat-kingdom-agent-view--git-toplevel)))
    (unwind-protect
        (progn
          (make-directory sub t)
          (let ((default-directory top))
            (should (eql 0 (call-process "git" nil nil nil "init" "-q"))))
          (cl-letf (((symbol-function 'rat-kingdom-agent-view--git-toplevel)
                     (lambda (dir) (cl-incf calls) (funcall toplevel dir))))
            (should (equal (rat-kingdom-agent-view-project-name sub)
                           (file-name-nondirectory top)))
            (should (equal (rat-kingdom-agent-view-project-name sub)
                           (file-name-nondirectory top)))
            ;; Git ran once; the second answer came from the memo.
            (should (= calls 1))))
      (delete-directory top t))))

(ert-deftest rat-kingdom-agent-view-test-project-name-plain ()
  (let ((rat-kingdom-agent-view--project-names
         (make-hash-table :test #'equal)))
    (should (equal (rat-kingdom-agent-view-project-name "/nowhere/plain/")
                   "plain"))
    (should (equal (rat-kingdom-agent-view-project-name "/nowhere/plain")
                   "plain"))))

;;;; Runs

(defmacro rat-kingdom-agent-view-test--with-runs (vars &rest body)
  "Run BODY with VARS (SPACE SHELL) bound to a space and a tracked fake shell.
The space has the runs of `rat-kingdom-buffer-run-test--runs'.  SHELL
works in /nowhere/myproj and is no run until BODY marks it."
  (declare (indent 1))
  `(rat-kingdom-story-test-with-repo (,(car vars) _path)
     (rat-kingdom-buffer-run-test--runs ,(car vars))
     (rat-kingdom-agent-view-test--with-shell
         (,(cadr vars) (rat-kingdom-agent-view-test--state))
       (setf (rat-kingdom-agent-view-session-cwd
              (rat-kingdom-agent-view-test--session ,(cadr vars)))
             "/nowhere/myproj")
       ,@body)))

(defun rat-kingdom-agent-view-test--mark (shell id)
  "Mark SHELL as the buffer of the run ID."
  (with-current-buffer shell
    (setq-local rat-kingdom-run-buffer-id id)))

(defun rat-kingdom-agent-view-test--line ()
  "Render the dashboard with compact cards and return its first line."
  (let ((rat-kingdom-agent-view-compact t))
    (car (split-string (rat-kingdom-agent-view-test--render-text) "\n"))))

(ert-deftest rat-kingdom-agent-view-test-run-cards ()
  ;; Each role's card names the run, shows its repository, and its
  ;; state when the status pill does not say it.
  (rat-kingdom-agent-view-test--with-runs (space shell)
    (rat-kingdom-agent-view-test--mark shell "king")
    (rat-kingdom-run-update space "king" :state "working")
    (should (string-match-p "\\`  . READY +myproj  King +\\'"
                            (rat-kingdom-agent-view-test--line)))
    (rat-kingdom-agent-view-test--mark shell "S-3a9c.1")
    (rat-kingdom-run-update space "S-3a9c.1" :state "working")
    (should (string-match-p
             "\\`  . READY +demo  S-3a9c · Pip-3a9c: Fix the parser +\\'"
             (rat-kingdom-agent-view-test--line)))
    (rat-kingdom-run-update space "S-3a9c.1" :state "blocked")
    (should (string-match-p
             "READY +demo  S-3a9c · Pip-3a9c: Fix the parser +run blocked +\\'"
             (rat-kingdom-agent-view-test--line)))
    (rat-kingdom-run-update space "S-3a9c.1" :state "ready")
    (should (string-match-p "Fix the parser +run finished +\\'"
                            (rat-kingdom-agent-view-test--line)))
    (rat-kingdom-agent-view-test--mark shell "S-4b0d.1")
    (should (string-match-p
             "READY +demo  S-4b0d · Nibbles-4b0d: Survey the.* run starting +\\'"
             (rat-kingdom-agent-view-test--line)))
    (rat-kingdom-agent-view-test--mark shell "F-T-1")
    (should (string-match-p
             "READY +demo  Foreman Whiskers-T-1: Faster.* run starting +\\'"
             (rat-kingdom-agent-view-test--line)))
    (rat-kingdom-agent-view-test--mark shell "C-5c1e")
    (should (string-match-p
             "\\`  . READY +demo  Consul Scamper-5c1e: The release plan +\\'"
             (rat-kingdom-agent-view-test--line)))
    ;; A full card says the same.  A title too long for the card is
    ;; cut, and the state is not.
    (rat-kingdom-run-update space "C-5c1e" :state "exited")
    (let ((rat-kingdom-agent-view-compact nil))
      (should (string-match-p
               "READY +demo  Consul Scamper-5c1e: The rel.* run exited  Claude "
               (rat-kingdom-agent-view-test--render-text))))))

(ert-deftest rat-kingdom-agent-view-test-run-parts ()
  (rat-kingdom-agent-view-test--with-runs (space shell)
    (rat-kingdom-agent-view-test--mark shell "S-3a9c.1")
    (rat-kingdom-space-put space 'story :scope "demo" :identity "S-3a9c"
                           :payload (list :title "Fix the parser"
                                          :phase "wait" :step "implement"))
    (let ((rat-kingdom-agent-view-card-compact-format
           '(:left (status role story) :right (step run-state))))
      (should (string-match-p
               "READY +worker  S-3a9c +implement  run starting\\'"
               (rat-kingdom-agent-view-test--line))))
    ;; The default layout shows the step too.
    (should (string-match-p "Pip-3a9c: Fix.* implement  run starting +\\'"
                            (rat-kingdom-agent-view-test--line)))
    (rat-kingdom-agent-view-test--mark shell "F-T-1")
    (let ((rat-kingdom-agent-view-card-compact-format
           '(:left (status role story) :right (step))))
      (should (string-match-p "READY +foreman\\'"
                              (rat-kingdom-agent-view-test--line))))))

(ert-deftest rat-kingdom-agent-view-test-run-state-text ()
  (should-not (rat-kingdom-agent-view--run-state-text nil 'ready))
  (should-not (rat-kingdom-agent-view--run-state-text "working" 'ready))
  (should-not (rat-kingdom-agent-view--run-state-text "exited" 'exited))
  (should-not (rat-kingdom-agent-view--run-state-text "starting" 'starting))
  (should (equal (rat-kingdom-agent-view--run-state-text "blocked" 'ready)
                 "blocked"))
  (should (equal (rat-kingdom-agent-view--run-state-text "ready" 'ready)
                 "finished"))
  (should (equal (rat-kingdom-agent-view--run-state-text "exited" 'working)
                 "exited")))

(ert-deftest rat-kingdom-agent-view-test-plain-card-unchanged ()
  ;; A session rat-kingdom does not run keeps its card, rat-kingdom or not.
  (rat-kingdom-agent-view-test--with-runs (_space shell)
    (let ((line (rat-kingdom-agent-view-test--line)))
      (should (string-match-p
               "\\`  . READY +myproj  Refactor auth middleware +\\'" line))
      (cl-letf (((symbol-function 'rat-kingdom-buffer-run) nil))
        (should (equal (rat-kingdom-agent-view-test--line) line)))
      ;; A run's id with no record left is no run either.
      (rat-kingdom-agent-view-test--mark shell "S-ffff.1")
      (should (equal (rat-kingdom-agent-view-test--line) line)))))

(ert-deftest rat-kingdom-agent-view-test-run-change-p ()
  (rat-kingdom-agent-view-test--with-runs (_space shell)
    ;; No tracked session is a run.
    (should-not (rat-kingdom-agent-view--run-change-p
                 'out '(:category story :identity "S-3a9c")))
    (rat-kingdom-agent-view-test--mark shell "S-3a9c.1")
    (should (rat-kingdom-agent-view--run-change-p
             'out '(:category run :identity "S-3a9c.1")))
    (should-not (rat-kingdom-agent-view--run-change-p
                 'out '(:category run :identity "S-4b0d.1")))
    (should (rat-kingdom-agent-view--run-change-p
             'out '(:category story :identity "S-3a9c")))
    (should (rat-kingdom-agent-view--run-change-p
             'out '(:category epic :identity "T-1")))
    (should-not (rat-kingdom-agent-view--run-change-p
                 'out '(:category fact :identity "x")))))

;;;; Order

(defun rat-kingdom-agent-view-test--add-shell (created &optional id title)
  "Track a new fake shell made at CREATED, a number, and return its buffer.
The shell works in /nowhere/myproj.  ID, when non-nil, marks it as
the buffer of that run.  TITLE, when non-nil, is its session's title.
Kill the buffer with `rat-kingdom-agent-view-test--kill-shells'."
  (let ((buffer (generate-new-buffer " *fake-shell-more*")))
    (with-current-buffer buffer
      (setq-local agent-shell--state (rat-kingdom-agent-view-test--state))
      (make-pipe-process :name "fake-shell-more" :buffer buffer :noquery t))
    (let ((session (rat-kingdom-agent-view--sync
                    (rat-kingdom-agent-view-session--create
                     :buffer buffer :created (cons created 0)))))
      (setf (rat-kingdom-agent-view-session-cwd session) "/nowhere/myproj")
      (when title
        (setf (rat-kingdom-agent-view-session-title session) title))
      (puthash buffer session rat-kingdom-agent-view--sessions))
    (when id
      (rat-kingdom-agent-view-test--mark buffer id))
    buffer))

(defun rat-kingdom-agent-view-test--kill-shells (buffers)
  "Kill the fake shell BUFFERS."
  (let ((kill-buffer-query-functions nil))
    (mapc #'kill-buffer buffers)))

(defun rat-kingdom-agent-view-test--in-order-p (text regexps)
  "Return non-nil when each of REGEXPS matches in TEXT after the one before."
  (let ((pos 0))
    (seq-every-p (lambda (regexp)
                   (when-let* ((found (string-match regexp text pos)))
                     (setq pos (match-end 0))))
                 regexps)))

(ert-deftest rat-kingdom-agent-view-test-order-default-stable ()
  (should (eq (default-value 'rat-kingdom-agent-view-order) 'stable)))

(ert-deftest rat-kingdom-agent-view-test-order-role ()
  ;; The king, then consuls, then the foremen and workers of each
  ;; repository, then the sessions that rat-kingdom does not run.
  (rat-kingdom-agent-view-test--with-runs (space shell)
    (setf (rat-kingdom-agent-view-session-title
           (rat-kingdom-agent-view-test--session shell))
          "Plain one")
    (rat-kingdom-run-create space :id "S-a1fa.1" :repo "alpha" :story "S-a1fa"
                            :role 'rat :worktree "/tmp/")
    (let ((shells (list (rat-kingdom-agent-view-test--add-shell 1 "C-5c1e")
                        (rat-kingdom-agent-view-test--add-shell 2 "S-3a9c.1")
                        (rat-kingdom-agent-view-test--add-shell 3 "S-a1fa.1")
                        (rat-kingdom-agent-view-test--add-shell 4 "king")
                        (rat-kingdom-agent-view-test--add-shell
                         5 nil "Plain two")
                        (rat-kingdom-agent-view-test--add-shell 6 "F-T-1")
                        (rat-kingdom-agent-view-test--add-shell
                         7 "S-4b0d.1"))))
      (unwind-protect
          (let ((rat-kingdom-agent-view-compact t)
                (by-role '("King" "Consul Scamper" "S-a1fa"
                           "Foreman Whiskers" "S-3a9c · Pip" "S-4b0d · Nibbles"
                           "Plain one" "Plain two"))
                (by-creation '("Plain one" "Consul Scamper" "S-3a9c · Pip"
                               "S-a1fa" "King" "Plain two" "Foreman Whiskers"
                               "S-4b0d · Nibbles")))
            (let ((rat-kingdom-agent-view-order 'role))
              (should (rat-kingdom-agent-view-test--in-order-p
                       (rat-kingdom-agent-view-test--render-text) by-role))
              ;; A full card is in the same order.
              (let ((rat-kingdom-agent-view-compact nil))
                (should (rat-kingdom-agent-view-test--in-order-p
                         (rat-kingdom-agent-view-test--render-text) by-role))))
            (let ((rat-kingdom-agent-view-order 'stable))
              (should (rat-kingdom-agent-view-test--in-order-p
                       (rat-kingdom-agent-view-test--render-text)
                       by-creation))))
        (rat-kingdom-agent-view-test--kill-shells shells)))))

(ert-deftest rat-kingdom-agent-view-test-order-role-without-runs ()
  ;; With no runs, or with no rat-kingdom, the role order is creation order.
  (rat-kingdom-agent-view-test--with-shell
      (shell (rat-kingdom-agent-view-test--state))
    (setf (rat-kingdom-agent-view-session-title
           (rat-kingdom-agent-view-test--session shell))
          "First")
    (let ((shells (list (rat-kingdom-agent-view-test--add-shell 2 nil "Third")
                        (rat-kingdom-agent-view-test--add-shell 1 nil "Second")))
          (rat-kingdom-agent-view-order 'role)
          (rat-kingdom-agent-view-compact t))
      (unwind-protect
          (progn
            (should (rat-kingdom-agent-view-test--in-order-p
                     (rat-kingdom-agent-view-test--render-text)
                     '("First" "Second" "Third")))
            (cl-letf (((symbol-function 'rat-kingdom-buffer-run) nil))
              (should (rat-kingdom-agent-view-test--in-order-p
                       (rat-kingdom-agent-view-test--render-text)
                       '("First" "Second" "Third")))))
        (rat-kingdom-agent-view-test--kill-shells shells)))))

(ert-deftest rat-kingdom-agent-view-test-role-key ()
  (should (rat-kingdom-agent-view--role-key< '(0 "" 0) '(1 "" 0)))
  (should (rat-kingdom-agent-view--role-key< '(2 "alpha" 1) '(2 "demo" 0)))
  (should (rat-kingdom-agent-view--role-key< '(2 "demo" 0) '(2 "demo" 1)))
  (should-not (rat-kingdom-agent-view--role-key< '(2 "demo" 1) '(2 "demo" 1)))
  (should-not (rat-kingdom-agent-view--role-key< '(3 "" 0) '(2 "zeta" 1))))

(defun rat-kingdom-agent-view-test--wait-for (regexp)
  "Run timers until the current buffer's text matches REGEXP, for 2s at most.
Return non-nil if it matched."
  (let ((end (+ (float-time) 2)))
    (while (and (not (string-match-p regexp (buffer-string)))
                (< (float-time) end))
      (accept-process-output nil 0.02))
    (string-match-p regexp (buffer-string))))

(ert-deftest rat-kingdom-agent-view-test-run-change-redraws ()
  ;; A run that becomes blocked in the space changes its card, and no
  ;; agent-shell event comes.
  (rat-kingdom-agent-view-test--with-runs (space shell)
    (rat-kingdom-agent-view-test--mark shell "S-3a9c.1")
    (rat-kingdom-run-update space "S-3a9c.1" :state "working")
    (let ((rat-kingdom-agent-view-compact t)
          (rat-kingdom-agent-view-run-interval 0)
          (vui-render-delay nil))
      (rat-kingdom-agent-view-test--render-buffer
       (lambda ()
         (should (string-match-p "Fix the parser" (buffer-string)))
         (should-not (string-match-p "run blocked" (buffer-string)))
         (rat-kingdom-run-update space "S-3a9c.1" :state "blocked")
         (should (rat-kingdom-agent-view-test--wait-for "run blocked"))
         ;; A new step of the story shows too.
         (rat-kingdom-space-put space 'story :scope "demo" :identity "S-3a9c"
                                :payload (list :title "Fix the parser"
                                               :phase "wait" :step "review"))
         (should (rat-kingdom-agent-view-test--wait-for "review  run blocked")))))))

;;;; Card actions on runs

(defun rat-kingdom-agent-view-test--key (shell key)
  "Call the command KEY is bound to on SHELL's card."
  (funcall (keymap-lookup (rat-kingdom-agent-view--card-map shell) key)))

(defmacro rat-kingdom-agent-view-test--with-actions (vars &rest body)
  "Run BODY with VARS (PROMPTS CALLS) bound to what the actions did.
y-or-n-p says yes and pushes its prompt on PROMPTS.  agent-shell-restart
and the rat-kingdom commands the actions call push a list of their name
and arguments on CALLS instead of running."
  (declare (indent 1))
  (let ((prompts (car vars)) (calls (cadr vars)))
    `(let ((,prompts nil) (,calls nil))
       (cl-letf (((symbol-function 'y-or-n-p)
                  (lambda (prompt) (push prompt ,prompts) t))
                 ((symbol-function 'agent-shell-restart)
                  (lambda (&rest args) (push (cons 'restart args) ,calls)))
                 ((symbol-function 'rat-kingdom-king-restart)
                  (lambda () (push '(king-restart) ,calls)))
                 ((symbol-function 'rat-kingdom-consul-dismiss)
                  (lambda (&rest args) (push (cons 'dismiss args) ,calls)))
                 ((symbol-function 'rat-kingdom-foreman-stop)
                  (lambda (_space epic) (push (list 'foreman-stop epic) ,calls)
                    "Stopped"))
                 ((symbol-function 'rat-kingdom-board-show-story)
                  (lambda (_space id) (push (list 'story id) ,calls)))
                 ((symbol-function 'rat-kingdom-board)
                  (lambda (repo) (push (list 'board repo) ,calls))))
         ,@body))))

(ert-deftest rat-kingdom-agent-view-test-kill-stops-a-worker ()
  ;; k on a worker's card asks, naming the story, and stops the run
  ;; through rat-kingdom: the run is stopped, not exited.
  (rat-kingdom-agent-view-test--with-runs (space shell)
    (rat-kingdom-agent-view-test--mark shell "S-3a9c.1")
    (rat-kingdom-run-update space "S-3a9c.1" :state "working")
    (rat-kingdom-agent-view-test--with-actions (prompts calls)
      (rat-kingdom-agent-view-test--key shell "k")
      (should (string-match-p "S-3a9c" (car prompts)))
      (should (equal (plist-get (rat-kingdom-run-get space "S-3a9c.1") :state)
                     "stopped"))
      (should-not calls))))

(ert-deftest rat-kingdom-agent-view-test-restart-refuses-a-worker ()
  (rat-kingdom-agent-view-test--with-runs (space shell)
    (rat-kingdom-agent-view-test--mark shell "S-3a9c.1")
    (rat-kingdom-run-update space "S-3a9c.1" :state "working")
    (rat-kingdom-agent-view-test--with-actions (_prompts calls)
      (should-error (rat-kingdom-agent-view-test--key shell "R")
                    :type 'user-error)
      (should-not calls)
      (should (buffer-live-p shell))
      (should (equal (plist-get (rat-kingdom-run-get space "S-3a9c.1") :state)
                     "working")))))

(ert-deftest rat-kingdom-agent-view-test-king-actions ()
  ;; k on the king's card refuses; R restarts the king in place.
  (rat-kingdom-agent-view-test--with-runs (space shell)
    (rat-kingdom-agent-view-test--mark shell "king")
    (rat-kingdom-run-update space "king" :state "working")
    (rat-kingdom-agent-view-test--with-actions (prompts calls)
      (should-error (rat-kingdom-agent-view-test--key shell "k")
                    :type 'user-error)
      (should-not prompts)
      (should (buffer-live-p shell))
      (should (equal (plist-get (rat-kingdom-run-get space "king") :state)
                     "working"))
      (rat-kingdom-agent-view-test--key shell "R")
      (should (equal calls '((king-restart))))
      ;; The king has no story; its board shows all repositories.
      (should-error (rat-kingdom-agent-view-test--key shell "S")
                    :type 'user-error)
      (rat-kingdom-agent-view-test--key shell "b")
      (should (equal (car calls) '(board all))))))

(ert-deftest rat-kingdom-agent-view-test-consul-and-foreman-kill ()
  (rat-kingdom-agent-view-test--with-runs (space shell)
    (rat-kingdom-agent-view-test--with-actions (prompts calls)
      (rat-kingdom-agent-view-test--mark shell "C-5c1e")
      (rat-kingdom-agent-view-test--key shell "k")
      (should (string-match-p "Dismiss the consul Scamper-5c1e" (car prompts)))
      (should (equal calls '((dismiss "C-5c1e"))))
      (should-error (rat-kingdom-agent-view-test--key shell "R")
                    :type 'user-error)
      (rat-kingdom-agent-view-test--mark shell "F-T-1")
      (rat-kingdom-run-update space "F-T-1" :state "working")
      (rat-kingdom-agent-view-test--key shell "k")
      (should (string-match-p "foreman Whiskers-T-1 of the epic T-1"
                              (car prompts)))
      (should (equal (car calls) '(foreman-stop "T-1")))
      (should-error (rat-kingdom-agent-view-test--key shell "R")
                    :type 'user-error)
      (should (= (length calls) 2))
      (should (buffer-live-p shell)))))

(ert-deftest rat-kingdom-agent-view-test-another-conversational-role ()
  ;; A run in a conversational role other than the consul's, made up
  ;; here, is named, ordered and dismissed as a consul is.
  (let ((rat-kingdom-consul-roles (append rat-kingdom-consul-roles '(sage))))
    (rat-kingdom-agent-view-test--with-runs (space shell)
      (rat-kingdom-run-create space :id "C-6d2f" :repo "demo" :role 'sage
                              :worktree "/tmp/")
      (rat-kingdom-run-update space "C-6d2f" :topic "Grammars"
                              :state "working")
      (rat-kingdom-agent-view-test--mark shell "C-6d2f")
      (let* ((session (rat-kingdom-agent-view-test--session shell))
             (run (rat-kingdom-agent-view-run session))
             (name (plist-get run :name)))
        (should (eq (plist-get run :role) 'sage))
        (should (equal (rat-kingdom-agent-view--run-title run)
                       (format "Sage %s: Grammars" name)))
        (should (equal (rat-kingdom-agent-view--role-key session) '(1 "" 0)))
        (should (equal (rat-kingdom-agent-view--run-stop-label run) "Dismiss"))
        (rat-kingdom-agent-view-test--with-actions (prompts calls)
          (rat-kingdom-agent-view-test--key shell "k")
          (should (string-match-p (format "Dismiss the sage %s" name)
                                  (car prompts)))
          (should (equal calls '((dismiss "C-6d2f")))))))))

(ert-deftest rat-kingdom-agent-view-test-naur-runs ()
  ;; A naur run is named for its role, ordered with the consuls and
  ;; dismissed as a consul is.
  (rat-kingdom-agent-view-test--with-runs (space shell)
    (dolist (case '((naur "Naur" "naur")
                    (naur-survey "Naur survey" "naur survey")
                    (naur-explore "Naur explore" "naur explore")))
      (pcase-let ((`(,role ,title ,word) case))
        (rat-kingdom-run-create space :id "C-7a1b" :repo "demo" :role role
                                :worktree "/tmp/")
        (rat-kingdom-run-update space "C-7a1b" :topic "Theory"
                                :state "working")
        (rat-kingdom-agent-view-test--mark shell "C-7a1b")
        (let* ((session (rat-kingdom-agent-view-test--session shell))
               (run (rat-kingdom-agent-view-run session))
               (name (plist-get run :name)))
          (should (eq (plist-get run :role) role))
          (should (equal (rat-kingdom-agent-view--run-title run)
                         (format "%s %s: Theory" title name)))
          (should (equal (substring-no-properties
                          (rat-kingdom-agent-view-part-role session 'working))
                         word))
          (should (equal (rat-kingdom-agent-view--role-key session)
                         '(1 "" 0)))
          (should (equal (rat-kingdom-agent-view--run-stop-label run)
                         "Dismiss"))
          (rat-kingdom-agent-view-test--with-actions (prompts calls)
            (rat-kingdom-agent-view-test--key shell "k")
            (should (string-match-p (format "Dismiss the %s %s" role name)
                                    (car prompts)))
            (should (equal calls '((dismiss "C-7a1b"))))))
        (rat-kingdom-space-retract space '(run :identity "C-7a1b")
                                   :actor "engine")))))

(ert-deftest rat-kingdom-agent-view-test-story-and-board-keys ()
  (rat-kingdom-agent-view-test--with-runs (_space shell)
    (rat-kingdom-agent-view-test--with-actions (_prompts calls)
      ;; A plain session has neither.
      (should-error (rat-kingdom-agent-view-test--key shell "S")
                    :type 'user-error)
      (should-error (rat-kingdom-agent-view-test--key shell "b")
                    :type 'user-error)
      (rat-kingdom-agent-view-test--mark shell "S-3a9c.1")
      (rat-kingdom-agent-view-test--key shell "S")
      (should (equal (car calls) '(story "S-3a9c")))
      (rat-kingdom-agent-view-test--key shell "b")
      (should (equal (car calls) '(board "demo"))))))

(ert-deftest rat-kingdom-agent-view-test-plain-kill-and-restart ()
  ;; A plain session still restarts and is still killed.
  (rat-kingdom-agent-view-test--with-runs (_space shell)
    (rat-kingdom-agent-view-test--with-actions (prompts calls)
      (rat-kingdom-agent-view-test--key shell "R")
      (should (string-match-p "clear its conversation" (car prompts)))
      (should (equal calls '((restart))))
      (let ((rat-kingdom-agent-view-confirm-kill t))
        (rat-kingdom-agent-view-test--key shell "k"))
      (should (string-match-p "\\`Kill " (car prompts)))
      (should-not (buffer-live-p shell)))))

(defun rat-kingdom-agent-view-test--buttons ()
  "Render the dashboard with full cards and return the card's button line."
  (let ((rat-kingdom-agent-view-compact nil))
    (seq-find (lambda (line) (string-match-p "^ +Open " line))
              (split-string (rat-kingdom-agent-view-test--render-text)
                            "\n" t))))

(ert-deftest rat-kingdom-agent-view-test-run-buttons ()
  ;; The buttons follow the keys.
  (rat-kingdom-agent-view-test--with-runs (_space shell)
    (should (string-match-p "Open +Restart +Kill"
                            (rat-kingdom-agent-view-test--buttons)))
    (rat-kingdom-agent-view-test--mark shell "S-3a9c.1")
    (let ((line (rat-kingdom-agent-view-test--buttons)))
      (should (string-match-p "Open +Story +Board +Stop" line))
      (should-not (string-match-p "Kill\\|Restart" line)))
    (rat-kingdom-agent-view-test--mark shell "C-5c1e")
    (let ((line (rat-kingdom-agent-view-test--buttons)))
      (should (string-match-p "Open +Board +Dismiss" line))
      (should-not (string-match-p "Kill\\|Restart\\|Story" line)))
    (rat-kingdom-agent-view-test--mark shell "F-T-1")
    (should (string-match-p "Open +Board +Stop *\\'"
                            (rat-kingdom-agent-view-test--buttons)))
    (rat-kingdom-agent-view-test--mark shell "king")
    (let ((line (rat-kingdom-agent-view-test--buttons)))
      (should (string-match-p "Open +Restart +Board *\\'" line))
      (should-not (string-match-p "Kill\\|Stop" line)))))

(provide 'rat-kingdom-agent-view-test)
;;; rat-kingdom-agent-view-test.el ends here
