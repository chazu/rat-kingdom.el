;;; rat-kingdom-agent-view-bench.el --- Timings of the agent view -*- lexical-binding: t; -*-

;;; Commentary:

;; Measures how long the agent view takes to draw, and what its
;; space-change listener costs.  rat-kingdom's MCP endpoint shares the
;; one Emacs thread with the view, so a slow redraw delays every agent.
;;
;; The timings are an ERT test that skips unless the environment
;; variable RAT_KINGDOM_BENCH is set, so `eldev test' does not run it.
;; To run it:
;;
;;   RAT_KINGDOM_BENCH=1 eldev test rat-kingdom-agent-view-bench
;;
;; It prints a table of milliseconds per redraw for 1, 10 and 30 fake
;; sessions, plain and rat-kingdom runs, compact and full cards, and
;; the cost of a burst of 100 space changes.  The README's agent view
;; section records the numbers.

;;; Code:

(require 'ert)
(require 'rat-kingdom-test-helper)
(require 'cl-lib)
(require 'benchmark)
(require 'vui)
(require 'rat-kingdom-agent-view)
(require 'rat-kingdom-agent-view-store-test)
(require 'rat-kingdom)
(require 'rat-kingdom-story-test)

(defvar agent-shell--state)

(defconst rat-kingdom-agent-view-bench--repeat 50
  "How many redraws each timing averages.")

(defconst rat-kingdom-agent-view-bench--repos '("api" "web" "infra")
  "The repositories the runs of a benchmark work in.")

(defun rat-kingdom-agent-view-bench--shell (n)
  "Track a fake shell made Nth, working on a tool call, and return it."
  (let ((buffer (generate-new-buffer (format " *bench-shell-%d*" n))))
    (with-current-buffer buffer
      (setq-local agent-shell--state (rat-kingdom-agent-view-store-test--state))
      (make-pipe-process :name "bench-shell" :buffer buffer :noquery t))
    (puthash buffer (rat-kingdom-agent-view--sync
                     (rat-kingdom-agent-view-session--create
                      :buffer buffer :created (cons n 0)))
             rat-kingdom-agent-view--sessions)
    (rat-kingdom-agent-view-store-test--emit buffer 'input-submitted)
    (rat-kingdom-agent-view-store-test--emit
     buffer 'tool-call-update
     :tool-call `((:title . ,(format "Run the tests of part %d" n))))
    (setf (rat-kingdom-agent-view-session-cwd
           (rat-kingdom-agent-view-store-get buffer))
          (format "/nowhere/project-%d" (% n 4)))
    buffer))

(defun rat-kingdom-agent-view-bench--run (space n buffer)
  "Record the Nth run in SPACE and mark BUFFER as its shell.
Run 0 is the king, run 1 a consul, every fifth run a foreman, and
the rest workers, each with a story in a workflow step."
  (let* ((repo (nth (% n 3) rat-kingdom-agent-view-bench--repos))
         (id (cond ((= n 0) "king")
                   ((= n 1) "C-0001")
                   ((zerop (% n 5)) (format "F-T-%d" n))
                   (t (format "S-%04x.1" n)))))
    (pcase id
      ("king" (rat-kingdom-run-create space :id id :role 'king
                                      :worktree "/tmp/"))
      ("C-0001" (rat-kingdom-run-create space :id id :repo repo :role 'consul
                                        :worktree "/tmp/")
                (rat-kingdom-run-update space id :topic "The release plan"))
      ((pred (string-prefix-p "F-"))
       (rat-kingdom-space-put space 'epic :scope repo
                              :identity (format "T-%d" n)
                              :payload (list :title "Faster builds"
                                             :state "running"))
       (rat-kingdom-run-create space :id id :repo repo :role 'foreman
                               :worktree "/tmp/")
       (rat-kingdom-run-update space id :epic (format "T-%d" n)))
      (_ (let ((story (format "S-%04x" n)))
           (rat-kingdom-space-put space 'story :scope repo :identity story
                                  :payload (list :title "Fix the parser"
                                                 :phase "wait"
                                                 :step "implement"))
           (rat-kingdom-run-create space :id id :repo repo :story story
                                   :role 'rat :worktree "/tmp/"))))
    (rat-kingdom-run-update space id :state "working")
    (with-current-buffer buffer
      (setq-local rat-kingdom-run-buffer-id id))))

(defmacro rat-kingdom-agent-view-bench--with-sessions (vars count rk &rest body)
  "Run BODY with VARS (SPACE VIEW) and COUNT tracked fake shells.
When RK is non-nil, every shell is a rat-kingdom run.  VIEW is a
buffer with the dashboard drawn once."
  (declare (indent 3))
  `(rat-kingdom-story-test-with-repo (,(car vars) path)
     (ignore path)
     (let* ((rat-kingdom-agent-view--sessions (make-hash-table :test #'eq))
            (rat-kingdom-agent-view-store-change-functions nil)
            (rat-kingdom-agent-view--project-names
             (make-hash-table :test #'equal))
            (shells (cl-loop for n below ,count
                             collect (rat-kingdom-agent-view-bench--shell n)))
            (,(cadr vars) (generate-new-buffer " *bench-view*")))
       (unwind-protect
           (progn
             (when ,rk
               (cl-loop for shell in shells for n from 0
                        do (rat-kingdom-agent-view-bench--run
                            ,(car vars) n shell)))
             (with-current-buffer ,(cadr vars)
               (rat-kingdom-agent-view-mode)
               (vui-render (vui-component 'rat-kingdom-agent-view-dashboard)
                           ,(cadr vars))
               (vui-flush-sync)
               ,@body))
         (let ((kill-buffer-query-functions nil))
           (kill-buffer ,(cadr vars))
           (mapc #'kill-buffer shells))))))

(defun rat-kingdom-agent-view-bench--ms (form-function)
  "Return the milliseconds one call of FORM-FUNCTION takes, on average.
The average is over `rat-kingdom-agent-view-bench--repeat' calls, and
includes the time spent in garbage collection."
  (garbage-collect)
  (let ((result (benchmark-call form-function
                                rat-kingdom-agent-view-bench--repeat)))
    (/ (* 1000.0 (car result)) rat-kingdom-agent-view-bench--repeat)))

(defun rat-kingdom-agent-view-bench--redraw (count rk compact)
  "Return the milliseconds a redraw of COUNT cards takes.
RK non-nil makes every session a rat-kingdom run; COMPACT is
`rat-kingdom-agent-view-compact'."
  (let ((rat-kingdom-agent-view-compact compact))
    (rat-kingdom-agent-view-bench--with-sessions (space view) count rk
      (ignore space view)
      (rat-kingdom-agent-view-bench--ms #'vui-flush-sync))))

(defun rat-kingdom-agent-view-bench--burst ()
  "Return the costs of a burst of 100 space changes with 30 run cards.
The value is a plist: `:listener', the milliseconds the 100 calls of
the listener take; `:check', the milliseconds of 100 calls of
`rat-kingdom-agent-view--run-change-p'; `:updates' and `:updates-bare',
the milliseconds of 100 run updates with the view open and with no
listener; and `:redraws', how many redraws the listener's calls and
the updates caused, with the clock stopped."
  (let ((rat-kingdom-agent-view-compact t)
        (rat-kingdom-agent-view-run-interval 0.5)
        (vui-render-delay 0.01))
    (rat-kingdom-agent-view-bench--with-sessions (space view) 30 t
      (ignore view)
      (let* ((subject (rat-kingdom-run-get space "S-0002.1"))
             (tuple (list :category 'run :identity "S-0002.1"
                          :payload subject))
             (redraws 0)
             (count (lambda (&rest _) (cl-incf redraws)))
             (wait (lambda ()
                     (let ((end (+ (float-time) 1.0)))
                       (while (< (float-time) end)
                         (accept-process-output nil 0.05)))))
             check listener updates bare)
        (setq check
              (car (benchmark-call
                    (lambda () (rat-kingdom-agent-view--run-change-p
                                'out tuple))
                    100)))
        (funcall wait)
        (advice-add 'rat-kingdom-agent-view--render-root :before count)
        ;; Stop the clock, so that only the burst causes redraws.
        (cl-letf (((symbol-function 'rat-kingdom-agent-view--ticking-p)
                   #'ignore))
        (unwind-protect
            (progn
              (setq listener
                    (car (benchmark-call
                          (lambda ()
                            (run-hook-with-args
                             'rat-kingdom-space-change-functions
                             space 'out tuple))
                          100)))
              (funcall wait)
              (setq updates
                    (car (benchmark-call
                          (let ((n 0))
                            (lambda ()
                              (rat-kingdom-run-update
                               space "S-0002.1"
                               :state (if (cl-oddp (cl-incf n))
                                          "blocked" "working"))))
                          100)))
              (funcall wait))
          (advice-remove 'rat-kingdom-agent-view--render-root count)))
        (let ((rat-kingdom-space-change-functions nil))
          (setq bare
                (car (benchmark-call
                      (let ((n 0))
                        (lambda ()
                          (rat-kingdom-run-update
                           space "S-0002.1"
                           :state (if (cl-oddp (cl-incf n))
                                      "blocked" "working"))))
                      100))))
        (list :listener (* 1000 listener) :check (* 1000 check)
              :updates (* 1000 updates) :updates-bare (* 1000 bare)
              :redraws redraws)))))

(ert-deftest rat-kingdom-agent-view-bench ()
  "Print the timings of the agent view.  Set RAT_KINGDOM_BENCH to run."
  (skip-unless (getenv "RAT_KINGDOM_BENCH"))
  (let ((lines (list (format "%-8s %-8s %8s %8s"
                             "cards" "kind" "compact" "full")
                     (format "Emacs %s, %s code, %d redraws a timing, ms a redraw"
                             emacs-version
                             (if (byte-code-function-p
                                  (symbol-function
                                   'rat-kingdom-agent-view--render-line))
                                 "compiled" "interpreted")
                             rat-kingdom-agent-view-bench--repeat))))
    (dolist (count '(1 10 30))
      (dolist (rk '(nil t))
        (push (format "%-8d %-8s %8.2f %8.2f" count (if rk "rk" "plain")
                      (rat-kingdom-agent-view-bench--redraw count rk t)
                      (rat-kingdom-agent-view-bench--redraw count rk nil))
              lines)))
    (let ((burst (rat-kingdom-agent-view-bench--burst)))
      (push (format (concat "Burst of 100 space changes, 30 run cards: "
                            "listener %.2f ms in all, run-change-p %.2f ms "
                            "for 100 calls, 100 run updates %.1f ms "
                            "(%.1f ms without the view), %d redraws")
                    (plist-get burst :listener) (plist-get burst :check)
                    (plist-get burst :updates) (plist-get burst :updates-bare)
                    (plist-get burst :redraws))
            lines))
    (message "%s" (string-join (nreverse lines) "\n"))))

(provide 'rat-kingdom-agent-view-bench)
;;; rat-kingdom-agent-view-bench.el ends here
