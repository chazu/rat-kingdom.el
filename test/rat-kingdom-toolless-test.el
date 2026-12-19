;;; rat-kingdom-toolless-test.el --- Tests for workers without tools -*- lexical-binding: t; -*-

;;; Commentary:

;; Batch tests for a worker whose agent started without the rat-kingdom
;; tools, because its connection to the endpoint in Emacs failed when
;; its session started.  They cover how the endpoint notes that an agent
;; has its tools, how long the endpoint's queue is, how the engine finds
;; and replaces a worker without tools, and the interval between the
;; starts of two workers.
;;
;; They use the fixture of rat-kingdom-story-test.el: real Git and a
;; backend that starts no agent.  Here the backend also gives each agent
;; the endpoint's URL, as the agent-shell backend does, and the tests
;; play the agent: one that connects lists its tools over JSON-RPC, and
;; one that does not stays silent.

;;; Code:

(require 'ert)
(require 'rat-kingdom-test-helper)
(require 'rat-kingdom)
(require 'rat-kingdom-story-test)
(require 'rat-kingdom-king-test)
(require 'rat-kingdom-agent-shell-test)

(defmacro rat-kingdom-toolless-test-with-repo (vars &rest body)
  "Run BODY as `rat-kingdom-story-test-with-repo' does, with VARS.
The fake backend gives each agent it starts the endpoint's URL, so
that an agent that never lists its tools counts as silent.  The time
is 1000.0 until the test changes `rat-kingdom-story-test--now'."
  (declare (indent 1) (debug t))
  `(rat-kingdom-story-test-with-repo ,vars
     (let ((rat-kingdom-run-connect-timeout 180)
           (rat-kingdom-story-tool-retries 1)
           (rat-kingdom-story--dequeue-timer nil)
           (start (plist-get rat-kingdom-run-backend :start)))
       (setq rat-kingdom-run-backend
             (append (list :start
                           (lambda (run prompt)
                             (prog1 (funcall start run prompt)
                               (rat-kingdom-mcp-url
                                (nth 2 (car rat-kingdom-story-test--started))))))
                     rat-kingdom-run-backend))
       (setq rat-kingdom-story-test--now 1000.0)
       (unwind-protect
           (progn ,@body)
         (when (timerp rat-kingdom-story--dequeue-timer)
           (cancel-timer rat-kingdom-story--dequeue-timer))
         (rat-kingdom-mcp-stop)))))

(defun rat-kingdom-toolless-test--rpc (run-id method)
  "Send METHOD to the endpoint as the agent of RUN-ID, over JSON-RPC."
  (let ((token (nth 2 (cl-find run-id rat-kingdom-story-test--started
                               :key (lambda (entry) (plist-get (car entry) :id))
                               :test #'equal))))
    (rat-kingdom-mcp--rpc (gethash token rat-kingdom-mcp--grants)
                          `((jsonrpc . "2.0") (id . 1) (method . ,method)))))

(defun rat-kingdom-toolless-test--state (space run-id)
  "Return the state of the run RUN-ID in SPACE."
  (plist-get (rat-kingdom-run-get space run-id) :state))

(defun rat-kingdom-toolless-test--workers ()
  "Return the ids of the workers the fake backend started, oldest first."
  (nreverse
   (delq nil (mapcar (lambda (entry)
                       (and (equal (plist-get (car entry) :role) "rat")
                            (plist-get (car entry) :id)))
                     rat-kingdom-story-test--started))))

;;;; The endpoint

(ert-deftest rat-kingdom-toolless-test-endpoint-notes-who-has-tools ()
  (let ((rat-kingdom-mcp--grants (make-hash-table :test #'equal)))
    (unwind-protect
        (let* ((token (rat-kingdom-mcp-grant "S-1.1" 'rat))
               (context (gethash token rat-kingdom-mcp--grants))
               (ask (lambda (method)
                      (rat-kingdom-mcp--rpc
                       context `((jsonrpc . "2.0") (id . 1)
                                 (method . ,method))))))
          ;; A run that was granted a token but never given its URL was
          ;; offered nothing, so its silence means nothing.
          (should-not (rat-kingdom-mcp-silent-p "S-1.1"))
          (should-not (rat-kingdom-mcp-contact-p "S-1.1"))
          (should-not (rat-kingdom-mcp-silent-p "S-9.9"))
          (rat-kingdom-mcp-url token)
          (should (rat-kingdom-mcp-silent-p "S-1.1"))
          ;; The handshake alone gives an agent no tools.
          (funcall ask "initialize")
          (funcall ask "ping")
          (should (rat-kingdom-mcp-silent-p "S-1.1"))
          (should-not (rat-kingdom-mcp-contact-p "S-1.1"))
          ;; Listing them does.
          (funcall ask "tools/list")
          (should-not (rat-kingdom-mcp-silent-p "S-1.1"))
          (should (rat-kingdom-mcp-contact-p "S-1.1"))
          ;; A new token for the same run starts again, and a call counts
          ;; as much as a list.
          (let* ((token (rat-kingdom-mcp-grant "S-1.1" 'rat))
                 (context (gethash token rat-kingdom-mcp--grants)))
            (rat-kingdom-mcp-url token)
            (should (rat-kingdom-mcp-silent-p "S-1.1"))
            (rat-kingdom-mcp--rpc
             context '((jsonrpc . "2.0") (id . 2) (method . "tools/call")
                       (params . ((name . "no-such-tool")))))
            (should-not (rat-kingdom-mcp-silent-p "S-1.1")))
          ;; A run whose token is taken away is not silent: it has ended.
          (rat-kingdom-mcp-revoke "S-1.1")
          (should-not (rat-kingdom-mcp-silent-p "S-1.1"))
          (should-not (rat-kingdom-mcp-contact-p "S-1.1")))
      (rat-kingdom-mcp-stop))))

(ert-deftest rat-kingdom-toolless-test-endpoint-queues-while-emacs-is-busy ()
  ;; Twenty agents connect and send their handshake while Emacs does not
  ;; come back to its event loop.  With the backlog of five that Emacs
  ;; gives a server by default, the sixth was reset on macOS.
  (should (>= rat-kingdom-mcp-backlog 64))
  (let ((rat-kingdom-mcp--grants (make-hash-table :test #'equal))
        (clients nil))
    (unwind-protect
        (let* ((token (rat-kingdom-mcp-grant "S-1.1" 'rat))
               (url (rat-kingdom-mcp-url token))
               (port (process-contact rat-kingdom-mcp--server :service))
               (body "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"}")
               (request (format "POST /mcp/%s HTTP/1.1\r\nHost: 127.0.0.1\r\n\
Content-Type: application/json\r\nContent-Length: %d\r\n\r\n%s"
                                token (length body) body)))
          (should (string-suffix-p token url))
          (dotimes (n 20)
            (let ((client (make-network-process
                           :name (format "rat-kingdom-toolless-test-%d" n)
                           :host "127.0.0.1" :service port :family 'ipv4
                           :coding 'binary :noquery t
                           :filter (lambda (process chunk)
                                     (process-put
                                      process :answer
                                      (concat (process-get process :answer)
                                              chunk))))))
              (process-send-string client request)
              (push client clients)))
          ;; Emacs comes back, and answers every one.
          (let ((tries 0))
            (while (and (< (cl-incf tries) 200)
                        (cl-some (lambda (client)
                                   (not (string-search
                                         "serverInfo"
                                         (or (process-get client :answer) ""))))
                                 clients))
              (accept-process-output nil 0.05)))
          (dolist (client clients)
            (should (string-prefix-p "HTTP/1.1 200"
                                     (or (process-get client :answer) "")))))
      (mapc #'delete-process clients)
      (rat-kingdom-mcp-stop))))

(ert-deftest rat-kingdom-toolless-test-endpoint-answers-in-the-pass-that-accepts ()
  ;; Emacs accepts a connection in one pass of its event loop and reads
  ;; it in a later one, and before each pass it runs every timer that is
  ;; due.  The endpoint reads the request when the connection is
  ;; accepted.  So no timer runs between the two: here a timer that is
  ;; always due never sees a connection that is accepted and not yet
  ;; answered.
  (let ((rat-kingdom-mcp--grants (make-hash-table :test #'equal))
        (client nil)
        (timer nil)
        (seen nil))
    (unwind-protect
        (let* ((token (rat-kingdom-mcp-grant "S-1.1" 'rat))
               (port (progn (rat-kingdom-mcp-url token)
                            (process-contact rat-kingdom-mcp--server :service)))
               (body "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}")
               ;; Connections that other tests left open do not count.
               (others (process-list))
               (accepted-p
                (lambda ()
                  (cl-some (lambda (process)
                             (and (not (memq process others))
                                  (string-prefix-p "rat-kingdom-mcp"
                                                   (process-name process))))
                           (process-list))))
               (tries 0))
          (cl-labels ((look ()
                        (push (cons (funcall accepted-p)
                                    (rat-kingdom-mcp-contact-p "S-1.1"))
                              seen)
                        (setq timer (run-at-time 0 nil #'look))))
            (setq client (make-network-process
                          :name "rat-kingdom-toolless-test" :host "127.0.0.1"
                          :service port :family 'ipv4 :coding 'binary
                          :noquery t :filter #'ignore))
            (process-send-string
             client
             (format "POST /mcp/%s HTTP/1.1\r\nHost: 127.0.0.1\r\n\
Content-Length: %d\r\n\r\n%s"
                     token (length body) body))
            (should-not (funcall accepted-p))
            (look)
            (while (and (< (cl-incf tries) 200)
                        (not (rat-kingdom-mcp-contact-p "S-1.1")))
              (accept-process-output nil 0.01))
            (accept-process-output nil 0.01))
          (should (rat-kingdom-mcp-contact-p "S-1.1"))
          ;; The timer ran before the connection and after the answer.
          (should (member '(nil . nil) seen))
          (should (member '(t . t) seen))
          (should-not (member '(t . nil) seen)))
      (when (timerp timer) (cancel-timer timer))
      (when client (delete-process client))
      (rat-kingdom-mcp-stop))))

(ert-deftest rat-kingdom-toolless-test-an-agent-is-given-the-endpoint ()
  ;; The agent-shell backend makes the URL for each run it starts, so a
  ;; run it starts counts as offered the endpoint.
  (rat-kingdom-agent-shell-test-with-claude
    (let ((rat-kingdom-mcp--grants (make-hash-table :test #'equal)))
      (unwind-protect
          (let ((token (rat-kingdom-mcp-grant "S-1.1" 'rat)))
            (should-not (rat-kingdom-mcp-silent-p "S-1.1"))
            (rat-kingdom-agent-shell-run-config
             (list :id "S-1.1" :role "rat" :agent "claude") token)
            (should (rat-kingdom-mcp-silent-p "S-1.1")))
        (rat-kingdom-mcp-stop)))))

;;;; Runs

(ert-deftest rat-kingdom-toolless-test-run-without-tools ()
  (rat-kingdom-toolless-test-with-repo (space _path)
    (rat-kingdom-story-start space "demo" "Add a file" nil "S-1")
    (rat-kingdom-reaction-run space)
    (let ((run (rat-kingdom-run-get space "S-1.1")))
      (should (equal (plist-get run :state) "working"))
      (should (eql (plist-get run :recorded) 1000.0))
      (should (eql (plist-get run :launched) 1000.0))
      ;; Not before its time is up.
      (should-not (rat-kingdom-run-toolless-p run 1000.0))
      (should-not (rat-kingdom-run-toolless-p run 1180.0))
      (should (rat-kingdom-run-toolless-p run 1181.0))
      (setq rat-kingdom-story-test--now 1300.0)
      (should (rat-kingdom-run-toolless-p run))
      ;; nil turns the question off.
      (let ((rat-kingdom-run-connect-timeout nil))
        (should-not (rat-kingdom-run-toolless-p run)))
      (let ((rat-kingdom-run-connect-timeout 600))
        (should-not (rat-kingdom-run-toolless-p run)))
      ;; A run that is not working, or has no agent here, is another matter.
      (should-not (rat-kingdom-run-toolless-p
                   (plist-put (copy-sequence run) :state "ready")))
      (let ((rat-kingdom-run--handles (make-hash-table :test #'equal)))
        (should-not (rat-kingdom-run-toolless-p run)))
      ;; An agent that lists its tools has them.
      (rat-kingdom-toolless-test--rpc "S-1.1" "tools/list")
      (should-not (rat-kingdom-run-toolless-p run)))))

;;;; Stories

(ert-deftest rat-kingdom-toolless-test-worker-is-replaced-once-then-story-stops ()
  (rat-kingdom-toolless-test-with-repo (space path)
    (rat-kingdom-story-start space "demo" "Add a file" "Call it feature.txt."
                             "S-1")
    (rat-kingdom-reaction-run space)
    (should (equal (rat-kingdom-toolless-test--state space "S-1.1") "working"))
    ;; The worker has no tools, but it works: it commits.  It never
    ;; makes a tool call.
    (let* ((worktree (rat-kingdom-story-test--get space "S-1" :worktree))
           (first (rat-kingdom-run-label (rat-kingdom-run-get space "S-1.1")))
           commit)
      (rat-kingdom-story-test--commit worktree "half.txt" "half\n"
                                      "Add half of the feature")
      (setq commit (substring (rat-kingdom-git-rev worktree "HEAD") 0 7))
      ;; Nothing happens before its time is up.
      (setq rat-kingdom-story-test--now 1170.0)
      (should (zerop (rat-kingdom-story-watch space)))
      (should-not (rat-kingdom-story-replace-toolless space))
      (should (equal (rat-kingdom-toolless-test--workers) '("S-1.1")))
      ;; Then the watchdog stops it and starts another in its place.
      ;; That is not a report of a stuck story.
      (setq rat-kingdom-story-test--now 1200.0)
      (should (zerop (rat-kingdom-story-watch space)))
      (rat-kingdom-reaction-run space)
      (should (member "S-1.1" rat-kingdom-story-test--stopped))
      (should (equal (rat-kingdom-toolless-test--state space "S-1.1")
                     "stopped"))
      (should (equal (rat-kingdom-toolless-test--workers) '("S-1.1" "S-1.2")))
      (should (equal (rat-kingdom-toolless-test--state space "S-1.2")
                     "working"))
      (should (equal (rat-kingdom-story-test--place space "S-1") "ready"))
      (should (equal (rat-kingdom-story-test--get space "S-1" :awaiting)
                     "worker"))
      (should (equal (rat-kingdom-story-test--get space "S-1" :run) "S-1.2"))
      (should (equal (rat-kingdom-story-test--get space "S-1" :worktree)
                     worktree))
      (should (eql (rat-kingdom-story-test--get space "S-1" :tool-retries) 1))
      ;; The replacement is not one of the story's attempts.
      (should (eql (rat-kingdom-story-test--get space "S-1" :attempt) 1))
      (should-not (rat-kingdom-space-rd space '(stuck)))
      (should-not (assq 'parked rat-kingdom-story-test--events))
      (should-not (rat-kingdom-king-test--news space))
      ;; The new worker is told why, and which commits are on the branch.
      (let ((prompt (rat-kingdom-story-test--prompt "S-1.2")))
        (should (string-search "Why the task has come to you:" prompt))
        (should (string-search
                 (format "The worker before you, %s, started without the \
rat-kingdom tools" first)
                 prompt))
        (should (string-search "The commits already on the branch rats/S-1 \
(newest first):" prompt))
        (should (string-search (format "  %s Add half of the feature" commit)
                               prompt))
        (should (string-search "git status" prompt))
        (should (string-search "This task has been worked on before" prompt)))
      (should (string-search "Workers replaced because they started without \
the rat-kingdom tools: 1"
                             (rat-kingdom-king--show space "S-1")))
      ;; The second worker has no tools either.  The story stops, with
      ;; the reason, and no third worker is started.
      (setq rat-kingdom-story-test--now 1400.0)
      (should (zerop (rat-kingdom-story-watch space)))
      (rat-kingdom-reaction-run space)
      (should (member "S-1.2" rat-kingdom-story-test--stopped))
      (should (equal (rat-kingdom-toolless-test--state space "S-1.2")
                     "stopped"))
      (should (equal (rat-kingdom-toolless-test--workers) '("S-1.1" "S-1.2")))
      (should (equal (rat-kingdom-story-test--place space "S-1") "blocked"))
      (should (equal (rat-kingdom-story-test--get space "S-1" :phase) "parked"))
      (should (equal (car rat-kingdom-story-test--events) '(parked . "S-1")))
      (let ((reason (rat-kingdom-story-test--get space "S-1" :reason))
            (second (rat-kingdom-run-label (rat-kingdom-run-get space "S-1.2"))))
        (should (string-prefix-p
                 (format "The worker %s started without the rat-kingdom tools, \
and so did the worker before it; no new worker was started." second)
                 reason))
        (should (string-search "Add half of the feature" reason))
        (should (string-search worktree reason))
        ;; The king is told, and status shows it.
        (let ((news (rat-kingdom-king-test--news space)))
          (should (eql (length news) 1))
          (should (string-search "Add a file (S-1) has stopped at blocked. \
Reason: The worker " (car news)))
          (should (string-search "started without the rat-kingdom tools"
                                 (car news)))
          (should (string-search "story_move" (car news))))
        (let ((status (rat-kingdom-king-status space)))
          (should (string-search "- Add a file (S-1) [demo] blocked (stopped)" status))
          (should (string-search
                   (format "reason: The worker %s started without the \
rat-kingdom tools, and so did the worker before it; no new worker was started."
                           second)
                   status))))
      ;; The watchdog does not act on it again.
      (setq rat-kingdom-story-test--now 1600.0)
      (should (zerop (rat-kingdom-story-watch space)))
      (should-not (rat-kingdom-story-replace-toolless space))
      ;; Moved by hand, it gets a worker, and the count starts again.
      (rat-kingdom-story-move space "S-1" "ready" "Emacs is quiet now.")
      (rat-kingdom-reaction-run space)
      (should (equal (rat-kingdom-toolless-test--workers)
                     '("S-1.1" "S-1.2" "S-1.3")))
      (should-not (rat-kingdom-story-test--get space "S-1" :tool-retries))
      ;; This one connects, and finishes the work.
      (rat-kingdom-toolless-test--rpc "S-1.3" "tools/list")
      (setq rat-kingdom-story-test--now 2000.0)
      (should-not (rat-kingdom-story-replace-toolless space))
      (should-not (cdr (rat-kingdom-story-test--work space "S-1" "feature.txt")))
      (rat-kingdom-story-test--settle space "S-1")
      (should-not (rat-kingdom-story-get space "S-1"))
      (should (equal (rat-kingdom-story-test--git
                      path "show" "rk/integration:half.txt")
                     "half")))))

(ert-deftest rat-kingdom-toolless-test-worker-with-tools-is-left-alone ()
  (rat-kingdom-toolless-test-with-repo (space _path)
    (rat-kingdom-story-start space "demo" "First" nil "S-1")
    (rat-kingdom-story-start space "demo" "Second" nil "S-2")
    (rat-kingdom-reaction-run space)
    ;; The first agent connects; the second does not.
    (rat-kingdom-toolless-test--rpc "S-1.1" "initialize")
    (rat-kingdom-toolless-test--rpc "S-1.1" "tools/list")
    (rat-kingdom-toolless-test--rpc "S-2.1" "initialize")
    (setq rat-kingdom-story-test--now 1500.0)
    (should (equal (rat-kingdom-story-replace-toolless space) '("S-2")))
    (rat-kingdom-reaction-run space)
    (should (equal (rat-kingdom-toolless-test--state space "S-1.1") "working"))
    (should (equal (rat-kingdom-story-test--get space "S-1" :run) "S-1.1"))
    (should-not (rat-kingdom-story-test--get space "S-1" :tool-retries))
    (should (equal (rat-kingdom-toolless-test--state space "S-2.1") "stopped"))
    (should (equal (rat-kingdom-story-test--get space "S-2" :run) "S-2.2"))
    ;; A worker that left no commit is said to have left none.
    (should (string-search "There are no commits on the branch rats/S-2 yet."
                           (rat-kingdom-story-test--prompt "S-2.2")))))

(ert-deftest rat-kingdom-toolless-test-backend-that-offers-nothing ()
  ;; A backend that does not give its agents the endpoint, as the plain
  ;; fixture's does not, has no worker replaced: a slow one is stuck.
  (rat-kingdom-story-test-with-repo (space _path)
    (let ((rat-kingdom-run-connect-timeout 180))
      (setq rat-kingdom-story-test--now 1000.0)
      (rat-kingdom-story-start space "demo" "Add a file" nil "S-1")
      (rat-kingdom-reaction-run space)
      (setq rat-kingdom-story-test--now 9000.0)
      (should-not (rat-kingdom-story-replace-toolless space))
      (should (eql (rat-kingdom-story-watch space) 1))
      (should (equal (rat-kingdom-toolless-test--state space "S-1.1")
                     "working"))
      (should (rat-kingdom-space-rd space '(stuck :identity "S-1"))))))

(ert-deftest rat-kingdom-toolless-test-count-starts-again-when-a-worker-reports ()
  (rat-kingdom-toolless-test-with-repo (space path)
    ;; A check that always fails sends the story back to a worker.
    (rat-kingdom-repo-add space path :check '("false"))
    (rat-kingdom-story-start space "demo" "Add a file" nil "S-1")
    (rat-kingdom-reaction-run space)
    ;; The first worker has no tools and is replaced.
    (setq rat-kingdom-story-test--now 1200.0)
    (rat-kingdom-story-watch space)
    (rat-kingdom-reaction-run space)
    (should (eql (rat-kingdom-story-test--get space "S-1" :tool-retries) 1))
    ;; The second connects and reports; its work fails the check.
    (rat-kingdom-toolless-test--rpc "S-1.2" "tools/list")
    (should-not (cdr (rat-kingdom-story-test--work space "S-1" "feature.txt")))
    (rat-kingdom-story-test--settle space "S-1")
    (should (equal (rat-kingdom-story-test--get space "S-1" :run) "S-1.3"))
    (should-not (rat-kingdom-story-test--get space "S-1" :tool-retries))
    (should (eql (rat-kingdom-story-test--get space "S-1" :attempt) 2))
    ;; So a third worker without tools is replaced, not the story stopped.
    (setq rat-kingdom-story-test--now 1500.0)
    (rat-kingdom-story-watch space)
    (rat-kingdom-reaction-run space)
    (should (equal (rat-kingdom-story-test--place space "S-1") "ready"))
    (should (equal (rat-kingdom-story-test--get space "S-1" :run) "S-1.4"))
    (should (eql (rat-kingdom-story-test--get space "S-1" :tool-retries) 1))
    (should (eql (rat-kingdom-story-test--get space "S-1" :attempt) 2))))

(ert-deftest rat-kingdom-toolless-test-no-replacement-when-none-is-allowed ()
  (rat-kingdom-toolless-test-with-repo (space _path)
    (let ((rat-kingdom-story-tool-retries 0))
      (rat-kingdom-story-start space "demo" "Add a file" nil "S-1")
      (rat-kingdom-reaction-run space)
      (setq rat-kingdom-story-test--now 1200.0)
      (rat-kingdom-story-watch space)
      (rat-kingdom-reaction-run space)
      (should (equal (rat-kingdom-toolless-test--workers) '("S-1.1")))
      (should (equal (rat-kingdom-story-test--place space "S-1") "blocked"))
      (should (string-match-p
               "\\`The worker .* started without the rat-kingdom tools; no \
new worker was started\\."
               (rat-kingdom-story-test--get space "S-1" :reason))))))

;;;; The interval between starts

(ert-deftest rat-kingdom-toolless-test-starts-are-spaced ()
  (rat-kingdom-toolless-test-with-repo (space _path)
    (let ((rat-kingdom-story-start-interval 10))
      (should-not (rat-kingdom-story--start-wait space))
      (rat-kingdom-story-start space "demo" "First" nil "S-1")
      (rat-kingdom-story-start space "demo" "Second" nil "S-2")
      (rat-kingdom-story-start space "demo" "Third" nil "S-3")
      (rat-kingdom-reaction-run space)
      ;; One worker starts.  The others wait in the queue for a free
      ;; worker, though the limit of three is not reached, and a timer
      ;; is set to serve the queue.
      (should (equal (rat-kingdom-toolless-test--workers) '("S-1.1")))
      (should (rat-kingdom-story-test--queued-p space "S-2"))
      (should (rat-kingdom-story-test--queued-p space "S-3"))
      (should-not (rat-kingdom-story-test--get space "S-2" :worktree))
      (should (eql (rat-kingdom-story--start-wait space) 10.0))
      (should (timerp rat-kingdom-story--dequeue-timer))
      (should (memq rat-kingdom-story--dequeue-timer timer-list))
      ;; Too soon.
      (setq rat-kingdom-story-test--now 1009.0)
      (should-not (rat-kingdom-story-dequeue space))
      (should (eql (rat-kingdom-story-watch space) 0))
      (should (equal (rat-kingdom-toolless-test--workers) '("S-1.1")))
      ;; When the interval has passed, the next one starts, and only it.
      (setq rat-kingdom-story-test--now 1010.5)
      (should-not (rat-kingdom-story--start-wait space))
      (rat-kingdom-story--dequeue-timer-fired space)
      (rat-kingdom-reaction-run space)
      (should (equal (rat-kingdom-toolless-test--workers) '("S-1.1" "S-2.1")))
      (should (rat-kingdom-story-test--queued-p space "S-3"))
      (should (eql (rat-kingdom-story--start-wait space) 10.0))
      ;; The timer is set again for the story that still waits.
      (should (memq rat-kingdom-story--dequeue-timer timer-list))
      (setq rat-kingdom-story-test--now 1021.0)
      (should (equal (rat-kingdom-story-dequeue space) '("S-3")))
      (rat-kingdom-reaction-run space)
      (should (equal (rat-kingdom-toolless-test--workers)
                     '("S-1.1" "S-2.1" "S-3.1")))
      ;; A run recorded in the future, as after the clock was set back,
      ;; holds nothing up.
      (setq rat-kingdom-story-test--now 500.0)
      (should-not (rat-kingdom-story--start-wait space)))))

(ert-deftest rat-kingdom-toolless-test-no-interval ()
  (rat-kingdom-toolless-test-with-repo (space _path)
    (dolist (interval '(nil 0))
      (let ((rat-kingdom-story-start-interval interval)
            (id (format "S-%s" (or interval "n"))))
        (rat-kingdom-story-start space "demo" "A" nil (concat id "a"))
        (rat-kingdom-story-start space "demo" "B" nil (concat id "b"))
        (rat-kingdom-reaction-run space)
        (should-not (rat-kingdom-story--start-wait space))
        (should-not (rat-kingdom-space-rd
                     space '(story :awaiting "a free worker")))
        (should-not (timerp rat-kingdom-story--dequeue-timer))
        (rat-kingdom-story-cancel space (concat id "a"))
        (rat-kingdom-story-cancel space (concat id "b"))))))

(provide 'rat-kingdom-toolless-test)
;;; rat-kingdom-toolless-test.el ends here
