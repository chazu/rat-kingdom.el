;;; rat-kingdom-agent-view-store-test.el --- Tests for the agent view's store -*- lexical-binding: t; -*-

;;; Commentary:

;; Runs without agent-shell: a fake shell is a buffer with a
;; buffer-local `agent-shell--state' alist and a live pipe process.
;; Events are given to the store directly, so nothing subscribes.

;;; Code:

(require 'ert)
(require 'rat-kingdom-test-helper)
(require 'cl-lib)
(require 'rat-kingdom-agent-view-store)

(defvar agent-shell--state)

(defun rat-kingdom-agent-view-store-test--state (&rest overrides)
  "Return a fake agent-shell state alist, with OVERRIDES applied.
OVERRIDES is a plist of top-level keys."
  (let ((state (list (cons :initialized t)
                     (cons :client nil)
                     (cons :agent-config
                           (list (cons :mode-line-name "Claude")))
                     (cons :session
                           (list (cons :id "s1")
                                 (cons :title "Refactor auth middleware")
                                 (cons :model-id "opus")
                                 (cons :models
                                       (list (list (cons :model-id "opus")
                                                   (cons :name "Opus 5.5"))))
                                 (cons :mode-id nil)
                                 (cons :modes nil)))
                     (cons :tool-calls nil)
                     (cons :usage (list (cons :context-used 45200)
                                        (cons :context-size 200000)
                                        (cons :total-tokens 50000)
                                        (cons :cost-amount 0.42))))))
    (cl-loop for (key value) on overrides by #'cddr
             do (setf (alist-get key state) value))
    state))

(defmacro rat-kingdom-agent-view-store-test--with-shell (binding &rest body)
  "Run BODY with (VAR STATE) BINDING bound to a tracked fake shell buffer."
  (declare (indent 1))
  (let ((var (car binding)))
    `(let* ((rat-kingdom-agent-view--sessions (make-hash-table :test #'eq))
            (rat-kingdom-agent-view-store-change-functions nil)
            (,var (generate-new-buffer " *fake-shell*")))
       (unwind-protect
           (progn
             (with-current-buffer ,var
               (setq-local agent-shell--state ,(cadr binding))
               (make-pipe-process :name "fake-shell" :buffer ,var
                                  :noquery t)
               ;; A fixed directory, so that the project on a card does
               ;; not depend on the checkout the tests run in.  A long
               ;; checkout name cuts the title on a 78-column card.
               (setq default-directory "/nowhere/proj/"))
             (puthash ,var (rat-kingdom-agent-view--sync
                            (rat-kingdom-agent-view-session--create
                             :buffer ,var :created (cons 0 0)))
                      rat-kingdom-agent-view--sessions)
             ,@body)
         (let ((kill-buffer-query-functions nil))
           (kill-buffer ,var))))))

(defun rat-kingdom-agent-view-store-test--emit (buffer event &rest data)
  "Feed EVENT with DATA (a plist turned alist) to BUFFER's session."
  (rat-kingdom-agent-view--on-event
   buffer (list (cons :event event)
                (cons :data (cl-loop for (k v) on data by #'cddr
                                     collect (cons k v))))))

(defun rat-kingdom-agent-view-store-test--status (buffer)
  "Return the status of BUFFER's session."
  (rat-kingdom-agent-view-session-status
   (rat-kingdom-agent-view-store-get buffer)))

(ert-deftest rat-kingdom-agent-view-store-test-sync-reads-state ()
  (rat-kingdom-agent-view-store-test--with-shell
      (shell (rat-kingdom-agent-view-store-test--state))
    (let ((session (rat-kingdom-agent-view-store-get shell)))
      (should (equal (rat-kingdom-agent-view-session-agent session) "Claude"))
      (should (equal (rat-kingdom-agent-view-session-title session)
                     "Refactor auth middleware"))
      (should (equal (rat-kingdom-agent-view-session-model session)
                     "Opus 5.5"))
      (should (rat-kingdom-agent-view-session-alive session))
      (should (eq (rat-kingdom-agent-view-store-test--status shell) 'ready)))))

(ert-deftest rat-kingdom-agent-view-store-test-turn-lifecycle ()
  (rat-kingdom-agent-view-store-test--with-shell
      (shell (rat-kingdom-agent-view-store-test--state))
    (rat-kingdom-agent-view-store-test--emit shell 'input-submitted
                                             :prompt "go")
    (should (eq (rat-kingdom-agent-view-store-test--status shell) 'working))
    (rat-kingdom-agent-view-store-test--emit
     shell 'tool-call-update
     :tool-call-id "t1"
     :tool-call '((:title . "Run npm test") (:kind . "execute")))
    (should (equal (plist-get (rat-kingdom-agent-view-session-last-tool
                               (rat-kingdom-agent-view-store-get shell))
                              :title)
                   "Run npm test"))
    (rat-kingdom-agent-view-store-test--emit shell 'turn-complete
                                             :stop-reason "end_turn")
    ;; The fake shell is never on screen, so the finished turn is unseen.
    (should (eq (rat-kingdom-agent-view-store-test--status shell) 'done))
    (setf (rat-kingdom-agent-view-session-unseen
           (rat-kingdom-agent-view-store-get shell))
          nil)
    (should (eq (rat-kingdom-agent-view-store-test--status shell) 'ready))))

(ert-deftest rat-kingdom-agent-view-store-test-stop-reasons ()
  (rat-kingdom-agent-view-store-test--with-shell
      (shell (rat-kingdom-agent-view-store-test--state))
    (rat-kingdom-agent-view-store-test--emit shell 'input-submitted)
    (rat-kingdom-agent-view-store-test--emit shell 'turn-complete
                                             :stop-reason "cancelled")
    (should (eq (rat-kingdom-agent-view-store-test--status shell) 'stopped))
    (rat-kingdom-agent-view-store-test--emit shell 'input-submitted)
    (rat-kingdom-agent-view-store-test--emit shell 'error
                                             :message "overloaded")
    (should (eq (rat-kingdom-agent-view-store-test--status shell) 'working))
    (rat-kingdom-agent-view-store-test--emit shell 'turn-complete
                                             :stop-reason "end_turn")
    (should (eq (rat-kingdom-agent-view-store-test--status shell) 'failed))))

(ert-deftest rat-kingdom-agent-view-store-test-permission-blocks ()
  (rat-kingdom-agent-view-store-test--with-shell
      (shell (rat-kingdom-agent-view-store-test--state))
    (rat-kingdom-agent-view-store-test--emit shell 'input-submitted)
    (with-current-buffer shell
      (setf (alist-get :tool-calls agent-shell--state)
            (list (cons "t1"
                        (list (cons :title "Edit src/auth.ts")
                              (cons :kind "edit")
                              (cons :permission-request-id 7)
                              (cons :permission-actions
                                    (list '((:option . "Allow")
                                            (:kind . "allow_once")
                                            (:option-id . "allow"))
                                          '((:option . "Reject")
                                            (:kind . "reject_once")
                                            (:option-id . "reject")))))))))
    (rat-kingdom-agent-view-store-test--emit shell 'permission-request
                                             :tool-call-id "t1")
    (should (eq (rat-kingdom-agent-view-store-test--status shell) 'waiting))
    (should (rat-kingdom-agent-view-session-needs-attention-p
             (rat-kingdom-agent-view-store-get shell)))
    (let ((permission (car (rat-kingdom-agent-view-session-permissions
                            (rat-kingdom-agent-view-store-get shell)))))
      (should (equal (plist-get permission :request-id) 7))
      (should (equal (plist-get permission :title) "Edit src/auth.ts")))
    (with-current-buffer shell
      (setf (alist-get :tool-calls agent-shell--state) nil))
    (rat-kingdom-agent-view-store-test--emit shell 'permission-response
                                             :tool-call-id "t1")
    (should (eq (rat-kingdom-agent-view-store-test--status shell) 'working))))

(ert-deftest rat-kingdom-agent-view-store-test-dead-process-exits ()
  (rat-kingdom-agent-view-store-test--with-shell
      (shell (rat-kingdom-agent-view-store-test--state))
    (rat-kingdom-agent-view-store-test--emit shell 'input-submitted)
    (delete-process (get-buffer-process shell))
    (rat-kingdom-agent-view-store-test--emit shell 'tool-call-update
                                             :tool-call '((:title . "x")))
    (should (eq (rat-kingdom-agent-view-store-test--status shell) 'exited))))

(ert-deftest rat-kingdom-agent-view-store-test-change-hook-fires ()
  (rat-kingdom-agent-view-store-test--with-shell
      (shell (rat-kingdom-agent-view-store-test--state))
    (let (seen)
      (add-hook 'rat-kingdom-agent-view-store-change-functions
                (lambda (b) (push b seen)))
      (rat-kingdom-agent-view-store-test--emit shell 'input-submitted)
      (rat-kingdom-agent-view-store-test--emit shell 'agent-message-chunk
                                               :text-chunk "hi")
      ;; Chunks are ignored; the prompt counts once.
      (should (equal seen (list shell))))))

(ert-deftest rat-kingdom-agent-view-store-test-clean-up-untracks ()
  (rat-kingdom-agent-view-store-test--with-shell
      (shell (rat-kingdom-agent-view-store-test--state))
    (rat-kingdom-agent-view-store-test--emit shell 'clean-up)
    (should-not (rat-kingdom-agent-view-store-get shell))))

;;;; Answering a permission, and buffers that are not shells

(ert-deftest rat-kingdom-agent-view-store-test-respond ()
  (rat-kingdom-agent-view-store-test--with-shell
      (shell (rat-kingdom-agent-view-store-test--state
              :tool-calls (list (cons "t1" (list (cons :permission-request-id
                                                       7))))))
    (let (sent)
      (cl-letf (((symbol-function
                  'rat-kingdom-agent-shell-send-permission-response)
                 (lambda (&rest args) (setq sent args))))
        (rat-kingdom-agent-view-store-respond shell "t1" "allow")
        (should (equal sent (list shell 7 "t1" "allow")))
        (should-error (rat-kingdom-agent-view-store-respond shell "t2" "allow")
                      :type 'user-error)))))

(ert-deftest rat-kingdom-agent-view-store-test-not-a-shell ()
  (with-temp-buffer
    (let ((rat-kingdom-agent-view--sessions (make-hash-table :test #'eq)))
      (should-not (rat-kingdom-agent-view-store-track (current-buffer)))
      (should (zerop (hash-table-count rat-kingdom-agent-view--sessions))))))

(provide 'rat-kingdom-agent-view-store-test)
;;; rat-kingdom-agent-view-store-test.el ends here
