;;; rat-kingdom-king-test.el --- Tests for the king -*- lexical-binding: t; -*-

;;; Commentary:

;; Batch tests for the king's run, its tools and the news it is given.
;; No agent is started: the fixture of rat-kingdom-story-test.el plays
;; the backend, and the tests call the king's tools over JSON-RPC.

;;; Code:

(require 'ert)
(require 'rat-kingdom-test-helper)
(require 'rat-kingdom)
(require 'rat-kingdom-king)
(require 'rat-kingdom-story-test)
(require 'rat-kingdom-task-test)

(defun rat-kingdom-king-test--start (space)
  "Start the king in SPACE with the fake backend."
  (rat-kingdom-king-start space)
  (rat-kingdom-reaction-run space))

(defun rat-kingdom-king-test--call (tool &rest arguments)
  "Call TOOL as the king with ARGUMENTS.  Return (TEXT . FAILED)."
  (apply #'rat-kingdom-story-test--call "king" tool arguments))

(defun rat-kingdom-king-test--ok (tool &rest arguments)
  "Call TOOL as the king with ARGUMENTS and return its text.
Fail the test if the call failed."
  (let ((answer (apply #'rat-kingdom-king-test--call tool arguments)))
    (should-not (cdr answer))
    (car answer)))

(defun rat-kingdom-king-test--news (space)
  "Return the texts of the messages waiting for the king in SPACE."
  (mapcar (lambda (message) (plist-get (plist-get message :payload) :text))
          (rat-kingdom-space-scan space '(message :to "king"))))

(ert-deftest rat-kingdom-king-test-starts-and-resumes ()
  (rat-kingdom-story-test-with-repo (space _path)
    (rat-kingdom-king-test--start space)
    (let ((run (rat-kingdom-run-get space "king"))
          (prompt (rat-kingdom-story-test--prompt "king")))
      (should (equal (plist-get run :state) "working"))
      (should (equal (plist-get run :role) "king"))
      (should-not (plist-get run :story))
      (should-not (plist-get run :resume))
      (should (file-directory-p (plist-get run :worktree)))
      (should (string-search "You are the king" prompt))
      (should (string-search "- demo at " prompt))
      (should (string-search "Stories in progress:\n- none" prompt)))
    (should (rat-kingdom-run-live-p "king"))
    (should-error (rat-kingdom-king-start space))
    ;; Its session ends; started again, it takes that session up.
    (rat-kingdom-run-update space "king" :session-id "session-1")
    (rat-kingdom-run-exited "king")
    (should-not (rat-kingdom-run-live-p "king"))
    (setq rat-kingdom-story-test--started nil)
    (rat-kingdom-king-test--start space)
    (let ((run (car (car rat-kingdom-story-test--started)))
          (prompt (rat-kingdom-story-test--prompt "king")))
      (should (equal (plist-get run :resume) "session-1"))
      (should (string-search "Your session was restarted" prompt))
      (should-not (string-search "You are the king of" prompt)))
    ;; Asked for a fresh session, it gets one.
    (rat-kingdom-run-update space "king" :session-id "session-2")
    (rat-kingdom-run-exited "king")
    (setq rat-kingdom-story-test--started nil)
    (rat-kingdom-king-start space t)
    (rat-kingdom-reaction-run space)
    (should-not (plist-get (car (car rat-kingdom-story-test--started)) :resume))
    (should (string-search "You are the king of"
                           (rat-kingdom-story-test--prompt "king")))
    ;; The king's run is no story's worker.
    (should-not (rat-kingdom-story-list space))
    (should-not (rat-kingdom-reaction-failures space))))

(ert-deftest rat-kingdom-king-test-chooses-the-agent ()
  (rat-kingdom-story-test-with-repo (space _path)
    (let ((rat-kingdom-default-agent 'codex))
      (rat-kingdom-king-test--start space)
      ;; The king itself is Claude Code whatever the default.
      (should-not (plist-get (rat-kingdom-run-get space "king") :agent))
      (should (string-search "Agents: claude, codex. New stories' workers \
run codex" (rat-kingdom-king-test--ok "status")))
      (let* ((answer (rat-kingdom-king-test--ok
                      "story_start" '(repo . "demo") '(title . "Add a file")
                      '(description . "Call it feature.txt.")
                      '(agent . "claude")))
             (id (progn (should (string-match "Started Add a file (\\(S-[0-9a-f]+\\))"
                                           answer))
                        (match-string 1 answer))))
        (should (string-search "and the agent claude" answer))
        (rat-kingdom-reaction-run space)
        (should (equal (rat-kingdom-story-test--agent (concat id ".1"))
                       "claude"))
        (should (string-search (format "%s, working), "
                                       (rat-kingdom-run-label (concat id ".1")))
                               (rat-kingdom-king-test--ok "status")))
        (should (string-match-p ", [0-9]+s, claude"
                                (rat-kingdom-king-test--ok "status")))
        (should (string-search "\nAgent: claude\n"
                               (rat-kingdom-king-test--ok "story_show"
                                                          `(story . ,id)))))
      ;; Left out, it is the default.
      (let* ((answer (rat-kingdom-king-test--ok
                      "story_start" '(repo . "demo") '(title . "Another")
                      '(description . "D")))
             (id (progn (should (string-match "Started Another (\\(S-[0-9a-f]+\\))"
                                           answer))
                        (match-string 1 answer))))
        (should (string-search "and the agent codex" answer))
        (should (string-search "\nAgent: codex\n"
                               (rat-kingdom-king-test--ok "story_show"
                                                          `(story . ,id)))))
      ;; An unknown agent is an error that names the known ones.
      (let ((answer (rat-kingdom-king-test--call
                     "story_start" '(repo . "demo") '(title . "T")
                     '(description . "D") '(agent . "gemini"))))
        (should (cdr answer))
        (should (string-search "no agent called gemini; there are: claude, \
codex" (car answer))))
      (should (= (length (rat-kingdom-story-list space)) 2))
      ;; The tool says what the argument is for.
      (let* ((tool (cl-find "story_start" (rat-kingdom-mcp-tool-list 'king)
                            :key (lambda (tool) (plist-get tool :name))
                            :test #'equal))
             (schema (plist-get tool :inputSchema)))
        (should (string-search
                 "Chooses the agent the story's workers run"
                 (plist-get (gethash "agent" (plist-get schema :properties))
                            :description)))
        (should-not (seq-contains-p (plist-get schema :required) "agent"))))))

(ert-deftest rat-kingdom-king-test-chooses-the-model ()
  (rat-kingdom-story-test-with-repo (space _path)
    (rat-kingdom-king-test--start space)
    ;; The king's own run names no model.
    (should-not (plist-get (rat-kingdom-run-get space "king") :model))
    (let* ((answer (rat-kingdom-king-test--ok
                    "story_start" '(repo . "demo") '(title . "Add a file")
                    '(description . "Call it feature.txt.")
                    '(model . "claude-opus-5-5")))
           (id (progn (should (string-match "Started Add a file (\\(S-[0-9a-f]+\\))"
                                           answer))
                      (match-string 1 answer))))
      (rat-kingdom-reaction-run space)
      (should (equal (plist-get (rat-kingdom-run-get space (concat id ".1"))
                                :model)
                     "claude-opus-5-5"))
      (should (string-search "\nModel: claude-opus-5-5\n"
                             (rat-kingdom-king-test--ok "story_show"
                                                        `(story . ,id)))))
    ;; Left out, story_show names none.
    (let* ((answer (rat-kingdom-king-test--ok
                    "story_start" '(repo . "demo") '(title . "Another")
                    '(description . "D")))
           (id (progn (should (string-match "Started Another (\\(S-[0-9a-f]+\\))"
                                           answer))
                      (match-string 1 answer))))
      (should-not (string-search "\nModel: "
                                 (rat-kingdom-king-test--ok "story_show"
                                                            `(story . ,id)))))))

(ert-deftest rat-kingdom-king-test-resumes-with-the-same-agent ()
  (rat-kingdom-story-test-with-repo (space _path)
    (rat-kingdom-king-test--start space)
    ;; A session is taken up by the agent that started it.
    (rat-kingdom-run-update space "king" :session-id "session-1"
                            :agent "codex")
    (rat-kingdom-run-exited "king")
    (setq rat-kingdom-story-test--started nil)
    (rat-kingdom-king-test--start space)
    (let ((run (car (car rat-kingdom-story-test--started))))
      (should (equal (plist-get run :resume) "session-1"))
      (should (equal (plist-get run :agent) "codex")))
    ;; A fresh session is the king's own agent, Claude Code.
    (rat-kingdom-run-exited "king")
    (setq rat-kingdom-story-test--started nil)
    (rat-kingdom-king-start space t)
    (rat-kingdom-reaction-run space)
    (should-not (plist-get (car (car rat-kingdom-story-test--started))
                           :agent))))

(ert-deftest rat-kingdom-king-test-runs-a-story-with-its-tools ()
  (rat-kingdom-story-test-with-repo (space path)
    (rat-kingdom-king-test--start space)
    (should (string-search "story-lite:"
                           (rat-kingdom-king-test--ok "workflow_list")))
    ;; Starting a story passes on what the user should know.
    (with-temp-file (expand-file-name "scratch" path) (insert "x"))
    (let* ((answer (rat-kingdom-king-test--ok
                    "story_start" '(repo . "demo") '(title . "Add a file")
                    '(description . "Call it feature.txt.")
                    '(workflow . "story")))
           (id (progn (should (string-match "Started Add a file (\\(S-[0-9a-f]+\\))"
                                           answer))
                      (match-string 1 answer))))
      (should id)
      (should (string-search "Warning: The checkout" answer))
      (should (string-search "uncommitted changes" answer))
      (delete-file (expand-file-name "scratch" path))
      (should (cdr (rat-kingdom-king-test--call
                    "story_start" '(repo . "nowhere") '(title . "T")
                    '(description . "D"))))
      (should (cdr (rat-kingdom-king-test--call
                    "story_start" '(repo . "demo") '(title . "T"))))
      (rat-kingdom-reaction-run space)
      (let ((status (rat-kingdom-king-test--ok "status")))
        (should (string-search (format "- Add a file (%s) [demo] ready (waiting for worker \
%s, working)" id (rat-kingdom-run-label (concat id ".1")))
                               status))
        (should (string-search "Add a file" status)))
      (should (string-search (format "Add a file (%s) has no commits of its own yet." id)
                             (rat-kingdom-king-test--ok "story_diff"
                                                        `(story . ,id))))
      (should (cdr (rat-kingdom-king-test--call "verdict" `(story . ,id)
                                                '(value . "pass"))))
      ;; The worker reports; the king is told a review is wanted.
      (rat-kingdom-story-test--work space id "feature.txt")
      (rat-kingdom-story-test--settle space id)
      (should (cl-some (lambda (text)
                         (string-search "waits for your review" text))
                       (rat-kingdom-king-test--news space)))
      (let ((show (rat-kingdom-king-test--ok "story_show" `(story . ,id)))
            (diff (rat-kingdom-king-test--ok "story_diff" `(story . ,id))))
        (should (string-prefix-p (format "Add a file (%s) in demo\n" id) show))
        (should (string-search "waiting for review in step review" show))
        (should (string-search "Worker's summary: Added the file." show))
        (should (string-search "Check: pass (the repository has no check"
                               show))
        (should (string-search "Add feature.txt" diff))
        (should (string-search "+work" diff))
        (should (string-search "1 file changed" diff)))
      ;; A fix needs notes; with them the story goes back to a worker.
      (should (cdr (rat-kingdom-king-test--call "verdict" `(story . ,id)
                                                '(value . "fix"))))
      (should (string-search
               (format "Recorded. Add a file (%s) goes back to a worker" id)
               (rat-kingdom-king-test--ok "verdict" `(story . ,id)
                                          '(value . "fix")
                                          '(notes . "Add a newline."))))
      (rat-kingdom-reaction-run space)
      (should (string-search "Add a newline."
                             (rat-kingdom-story-test--prompt
                              (concat id ".2"))))
      (rat-kingdom-story-test--work space id "second.txt")
      (rat-kingdom-story-test--settle space id)
      (should (string-search
               (format "Recorded. Add a file (%s) will be merged" id)
               (rat-kingdom-king-test--ok "verdict" `(story . ,id)
                                          '(value . "pass"))))
      (rat-kingdom-story-test--settle space id)
      (should-not (rat-kingdom-story-get space id))
      (should (equal (rat-kingdom-story-test--git
                      path "show" "rk/integration:second.txt")
                     "work"))
      ;; The verdict is recorded as the king's.
      (should (cl-find-if (lambda (op)
                            (and (eq (plist-get op :category) 'verdict)
                                 (eq (plist-get op :op) 'out)
                                 (equal (plist-get op :actor) "king")))
                          (rat-kingdom-space-ops space)))
      ;; A finished story can still be shown and its diff read.
      (let ((show (rat-kingdom-king-test--ok "story_show" `(story . ,id))))
        (should (string-prefix-p (format "Add a file (%s) in demo\n" id) show))
        (should (string-search "(archived)" show))
        (should (string-search "Merged into rk/integration at" show)))
      (should (string-search "second.txt"
                             (rat-kingdom-king-test--ok "story_diff"
                                                        `(story . ,id))))
      (should (cl-some (lambda (text)
                         (string-search "is merged into rk/integration of demo"
                                        text))
                       (rat-kingdom-king-test--news space)))
      (should (cdr (rat-kingdom-king-test--call "story_show"
                                                '(story . "S-none")))))))

(ert-deftest rat-kingdom-king-test-moves-and-cancels ()
  (rat-kingdom-story-test-with-repo (space _path)
    (rat-kingdom-king-test--start space)
    (rat-kingdom-story-start space "demo" "Add a file" nil "S-1")
    (rat-kingdom-reaction-run space)
    (rat-kingdom-story-test--call "S-1.1" "block" '(summary . "Which file?"))
    (rat-kingdom-reaction-run space)
    ;; The king hears that it stopped, and why.
    (let ((news (car (rat-kingdom-king-test--news space))))
      (should (string-search "Add a file (S-1) has stopped at blocked" news))
      (should (string-search "Which file?" news)))
    (let ((status (rat-kingdom-king-test--ok "status")))
      (should (string-search "blocked (stopped)" status))
      (should (string-search "reason: The worker Pip-1 (S-1.1) is blocked: \
Which file?"
                             status)))
    (should (cdr (rat-kingdom-king-test--call "story_move" '(story . "S-1")
                                              '(place . "nowhere"))))
    (should (string-search
             "Add a file (S-1) is now at ready"
             (rat-kingdom-king-test--ok "story_move" '(story . "S-1")
                                        '(place . "ready")
                                        '(note . "feature.txt"))))
    (rat-kingdom-reaction-run space)
    (should (string-search "feature.txt"
                           (rat-kingdom-story-test--prompt "S-1.2")))
    (should (string-search "Cancelled Add a file (S-1). Its worktree"
                           (rat-kingdom-king-test--ok "story_cancel"
                                                      '(story . "S-1"))))
    (should-not (rat-kingdom-story-get space "S-1"))
    (should (member "S-1.2" rat-kingdom-story-test--stopped))))

(ert-deftest rat-kingdom-king-test-registers-and-syncs-repositories ()
  (rat-kingdom-story-test-with-repo (space path)
    (rat-kingdom-king-test--start space)
    (let ((other (expand-file-name "../other/" path)))
      (make-directory other)
      (rat-kingdom-story-test--git other "init" "-q" "-b" "main")
      (rat-kingdom-story-test--git other "config" "user.name" "Test")
      (rat-kingdom-story-test--git other "config" "user.email" "t@example.com")
      (rat-kingdom-story-test--commit other "README" "other\n" "Initial")
      (should (string-search
               "Registered other"
               (rat-kingdom-king-test--ok
                "repo_add" `(path . ,other) '(check . "make \"the test\"")
                '(workflow . "story-lite"))))
      (let ((repo (rat-kingdom-repo-get space "other")))
        (should (equal (plist-get repo :check) '("make" "the test")))
        (should (equal (plist-get repo :workflow) "story-lite")))
      (should (cdr (rat-kingdom-king-test--call
                    "repo_add" `(path . ,other) '(workflow . "nonsense"))))
      (should (cdr (rat-kingdom-king-test--call
                    "repo_add" '(path . "/nowhere/at/all"))))
      (should (string-search "check make \"the test\"; workflow story-lite"
                             (rat-kingdom-king-test--ok "status")))
      (rat-kingdom-story-test--commit other "more" "x\n" "More")
      (should (string-search "Moved rk/integration forward"
                             (rat-kingdom-king-test--ok "repo_sync"
                                                        '(repo . "other"))))
      (should (cdr (rat-kingdom-king-test--call "repo_sync"
                                                '(repo . "nowhere")))))))

(ert-deftest rat-kingdom-king-test-repo-add-sets-and-clears-setup ()
  (rat-kingdom-story-test-with-repo (space path)
    (rat-kingdom-king-test--start space)
    (should-not (string-search "setup" (rat-kingdom-king-test--ok "status")))
    (rat-kingdom-king-test--ok "repo_add" `(path . ,path)
                               '(check . "make test") '(setup . "npm ci"))
    (should (equal (plist-get (rat-kingdom-repo-get space "demo") :setup)
                   '("npm" "ci")))
    (should (string-search "check make test; setup npm ci; workflow"
                           (rat-kingdom-king-test--ok "status")))
    ;; Registering again without it clears it.
    (rat-kingdom-king-test--ok "repo_add" `(path . ,path))
    (should-not (plist-get (rat-kingdom-repo-get space "demo") :setup))
    (should-not (string-search "setup" (rat-kingdom-king-test--ok "status")))
    (should-error (rat-kingdom-repo-add space path :setup "npm ci"))))

(ert-deftest rat-kingdom-king-test-news-waits-for-a-quiet-king ()
  (rat-kingdom-story-test-with-repo (space _path)
    (rat-kingdom-story-start space "demo" "Add a file" nil "S-1")
    (rat-kingdom-reaction-run space)
    (rat-kingdom-story-test--work space "S-1" "feature.txt")
    (rat-kingdom-story-test--settle space "S-1")
    ;; With no king running the news waits in the space.
    (should (eql (length (rat-kingdom-king-test--news space)) 1))
    (should (zerop (rat-kingdom-king-deliver space)))
    (should-not rat-kingdom-king--retry)
    (rat-kingdom-king-test--start space)
    ;; A king in the middle of a turn is not interrupted; another try is set.
    (setq rat-kingdom-story-test--busy t)
    (should (zerop (rat-kingdom-king-deliver space)))
    (should (timerp rat-kingdom-king--retry))
    (should (eql (length (rat-kingdom-king-test--news space)) 1))
    (should-not rat-kingdom-story-test--sent)
    ;; More news arrives meanwhile.
    (rat-kingdom-story-start space "demo" "Another" nil "S-2")
    (rat-kingdom-reaction-run space)
    (rat-kingdom-story-test--call "S-2.1" "block" '(summary . "Stuck here."))
    (rat-kingdom-reaction-run space)
    ;; When its turn ends it gets all of it at once, and only once.
    (setq rat-kingdom-story-test--busy nil)
    (rat-kingdom-king--on-idle "S-2.1")
    (should-not rat-kingdom-story-test--sent)
    (rat-kingdom-king--on-idle "king")
    (should (eql (length rat-kingdom-story-test--sent) 1))
    (let ((sent (car rat-kingdom-story-test--sent)))
      (should (equal (car sent) "king"))
      (should (string-prefix-p "[rat-kingdom] " (cdr sent)))
      (should (string-search "Add a file (S-1) is merged" (cdr sent)))
      (should (string-search "Another (S-2) has stopped at blocked" (cdr sent)))
      (should (string-search "Stuck here." (cdr sent))))
    (should-not (rat-kingdom-king-test--news space))
    (should-not rat-kingdom-king--retry)
    (should (zerop (rat-kingdom-king-deliver space)))
    (should (eql (length rat-kingdom-story-test--sent) 1))))

(ert-deftest rat-kingdom-king-test-a-review-by-the-user-is-not-the-kings ()
  (rat-kingdom-story-test-with-repo (space _path)
    (let ((rat-kingdom-workflow--table (copy-alist rat-kingdom-workflow--table)))
      (rat-kingdom-workflow-define
       'by-user
       :places '(ready checking review integrating done blocked)
       :start 'ready :final '(done)
       :steps '((implement :from ready :spawn rat :to checking)
                (check :from checking :check t :pass review :fail ready)
                (review :from review :review user :pass integrating :fix ready)
                (integrate :from integrating :merge t :to done
                           :stale checking)))
      (rat-kingdom-story-start space "demo" "Add a file" nil "S-1" 'by-user)
      (rat-kingdom-reaction-run space)
      (rat-kingdom-story-test--work space "S-1" "feature.txt")
      (rat-kingdom-story-test--settle space "S-1")
      (should (equal (rat-kingdom-story-test--get space "S-1" :awaiting)
                     "review"))
      (should-not (rat-kingdom-king-test--news space))
      (should (equal (car rat-kingdom-story-test--events) '(review . "S-1"))))))

;;;; Restarting in place

(defun rat-kingdom-king-test--tell-busy ()
  "Make the fake backend say an agent is busy while the test says so.
That is while `rat-kingdom-story-test--busy' is non-nil."
  (setq rat-kingdom-run-backend
        (append (list :busy (lambda (_handle) rat-kingdom-story-test--busy))
                rat-kingdom-run-backend)))

(defun rat-kingdom-king-test--change-a-tool ()
  "Give the king's `status' tool an argument it did not have."
  (rat-kingdom-mcp-define-tool
   "status" :description "Status." :roles '(king)
   :args '((:name "verbose" :type string :optional t :description "More."))
   :function #'ignore))

(defun rat-kingdom-king-test--restart (space)
  "Restart the king in SPACE, then record its session as a backend would."
  (rat-kingdom-king-restart-session space)
  (rat-kingdom-run-update space "king" :session-id "session-1"))

(defun rat-kingdom-king-test--resumed-session ()
  "Return the session the newest start of the king took up, if any."
  (plist-get (car (car rat-kingdom-story-test--started)) :resume))

(ert-deftest rat-kingdom-king-test-fingerprint ()
  (rat-kingdom-story-test-with-repo (space _path)
    (let ((rat-kingdom-mcp--tools (copy-sequence rat-kingdom-mcp--tools))
          (rat-kingdom-king-instructions rat-kingdom-king-instructions))
      (rat-kingdom-king-test--start space)
      (let ((fingerprint (rat-kingdom-king-fingerprint)))
        (should (equal (plist-get (rat-kingdom-run-get space "king")
                                  :fingerprint)
                       fingerprint))
        (should (equal (rat-kingdom-king-fingerprint) fingerprint))
        (should-not (rat-kingdom-king-stale-p space))
        ;; A worker's tool is not the king's business.
        (rat-kingdom-mcp-define-tool "finish" :description "Other."
                                     :roles '(rat) :function #'ignore)
        (should (equal (rat-kingdom-king-fingerprint) fingerprint))
        ;; A change to a king's tool's schema is.
        (rat-kingdom-king-test--change-a-tool)
        (let ((changed (rat-kingdom-king-fingerprint)))
          (should-not (equal changed fingerprint))
          (should (rat-kingdom-king-stale-p space))
          ;; So is a change to the instructions.
          (setq rat-kingdom-king-instructions "Be brief.")
          (should-not (member (rat-kingdom-king-fingerprint)
                              (list fingerprint changed))))))))

(ert-deftest rat-kingdom-king-test-restart-keeps-the-session ()
  (rat-kingdom-story-test-with-repo (space _path)
    (rat-kingdom-king-test--tell-busy)
    (rat-kingdom-king-test--start space)
    ;; No session to take up yet.
    (should-error (rat-kingdom-king-restart-session space) :type 'user-error)
    (rat-kingdom-run-update space "king" :session-id "session-1")
    ;; Not in the middle of a turn, nor over input the user has not sent.
    (setq rat-kingdom-story-test--busy t)
    (should-error (rat-kingdom-king-restart-session space) :type 'user-error)
    (should-not rat-kingdom-story-test--stopped)
    (should (eql (length rat-kingdom-story-test--started) 1))
    ;; News arrives while it waits.
    (rat-kingdom-space-out space 'message :scope "demo"
                           :payload (list :to "king" :story "S-1"
                                          :text "S-1 is merged.")
                           :actor "engine")
    (should (zerop (rat-kingdom-king-deliver space)))
    (setq rat-kingdom-story-test--busy nil)
    (rat-kingdom-king-restart-session space)
    (should (member "king" rat-kingdom-story-test--stopped))
    (should (eql (length rat-kingdom-story-test--started) 2))
    (should (equal (rat-kingdom-king-test--resumed-session) "session-1"))
    (should (rat-kingdom-run-live-p "king"))
    (should (equal (plist-get (rat-kingdom-run-get space "king") :state)
                   "working"))
    ;; Nothing changed, so the prompt is the short one.
    (let ((prompt (nth 1 (car rat-kingdom-story-test--started))))
      (should (string-search "Your session was restarted" prompt))
      (should-not (string-search "replace the ones" prompt))
      (should-not (string-search "You are the king of" prompt)))
    ;; The news is still there, and reaches the new session.
    (should (eql (length (rat-kingdom-king-test--news space)) 1))
    (rat-kingdom-king--on-idle "king")
    (should (string-search "S-1 is merged."
                           (cdr (car rat-kingdom-story-test--sent))))
    (should-not (rat-kingdom-king-test--news space))
    (should-not (rat-kingdom-reaction-failures space))))

(ert-deftest rat-kingdom-king-test-a-backend-that-cannot-tell-is-busy ()
  (rat-kingdom-story-test-with-repo (space _path)
    (rat-kingdom-king-test--start space)
    (rat-kingdom-run-update space "king" :session-id "session-1")
    (should (rat-kingdom-run-busy-p "king"))
    (should-error (rat-kingdom-king-restart-session space) :type 'user-error)
    (should-not (rat-kingdom-run-busy-p "nobody"))))

(ert-deftest rat-kingdom-king-test-resume-prompt-gives-changed-instructions ()
  (rat-kingdom-story-test-with-repo (space _path)
    (let ((rat-kingdom-mcp--tools (copy-sequence rat-kingdom-mcp--tools))
          (rat-kingdom-king-instructions "You are the king. Rule one."))
      (rat-kingdom-king-test--tell-busy)
      (rat-kingdom-king-test--start space)
      (rat-kingdom-run-update space "king" :session-id "session-1")
      (setq rat-kingdom-king-instructions "You are the king. Rule two.")
      (rat-kingdom-king-test--restart space)
      (let ((prompt (nth 1 (car rat-kingdom-story-test--started))))
        (should (string-prefix-p "[rat-kingdom] Your session was restarted"
                                 prompt))
        (should (string-search "These instructions replace the ones you were given earlier:

You are the king. Rule two.

" prompt))
        (should (string-search "Your tools may have changed" prompt))
        (should (string-search "Rely on the tool list you have now" prompt))
        (should (string-search "Stories in progress:" prompt)))
      ;; The new fingerprint is recorded, so the next restart is short.
      (should-not (rat-kingdom-king-stale-p space))
      (rat-kingdom-king-test--restart space)
      (should-not (string-search "Rule two"
                                 (nth 1 (car rat-kingdom-story-test--started))))
      ;; A tool's schema changing is enough.
      (rat-kingdom-king-test--change-a-tool)
      (rat-kingdom-king-test--restart space)
      (let ((prompt (nth 1 (car rat-kingdom-story-test--started))))
        (should (string-search "Rule two" prompt))
        (should (string-search "Your tools may have changed" prompt))))))

(ert-deftest rat-kingdom-king-test-refresh-restarts-an-idle-king ()
  (rat-kingdom-story-test-with-repo (space _path)
    (let ((rat-kingdom-mcp--tools (copy-sequence rat-kingdom-mcp--tools))
          (rat-kingdom-king-restart-on-reload t)
          (rat-kingdom-king--restart-pending nil))
      (rat-kingdom-king-test--tell-busy)
      ;; No king running: nothing to do.
      (should-not (rat-kingdom-king-refresh space))
      (rat-kingdom-king-test--start space)
      (rat-kingdom-run-update space "king" :session-id "session-1")
      ;; Nothing changed: nothing to do.
      (should-not (rat-kingdom-king-refresh space))
      (should (eql (length rat-kingdom-story-test--started) 1))
      (rat-kingdom-king-test--change-a-tool)
      (should (eq (rat-kingdom-king-refresh space) 'restarted))
      (should (eql (length rat-kingdom-story-test--started) 2))
      (should (equal (rat-kingdom-king-test--resumed-session) "session-1"))
      (should-not rat-kingdom-king--restart-pending)
      (should-not (rat-kingdom-king-stale-p space)))))

(ert-deftest rat-kingdom-king-test-refresh-waits-for-a-busy-king ()
  (rat-kingdom-story-test-with-repo (space _path)
    (let ((rat-kingdom-mcp--tools (copy-sequence rat-kingdom-mcp--tools))
          (rat-kingdom-king-restart-on-reload t)
          (rat-kingdom-king--restart-pending nil))
      (rat-kingdom-king-test--tell-busy)
      (rat-kingdom-king-test--start space)
      (rat-kingdom-run-update space "king" :session-id "session-1")
      (rat-kingdom-king-test--change-a-tool)
      (setq rat-kingdom-story-test--busy t)
      (should (eq (rat-kingdom-king-refresh space) 'deferred))
      (should rat-kingdom-king--restart-pending)
      (should (eql (length rat-kingdom-story-test--started) 1))
      ;; Another run's turn ending changes nothing; nor does the king's
      ;; while the user still has input there.
      (setq rat-kingdom-story-test--busy nil)
      (run-hook-with-args 'rat-kingdom-run-idle-functions "S-1.1")
      (should (eql (length rat-kingdom-story-test--started) 1))
      (setq rat-kingdom-story-test--busy t)
      (run-hook-with-args 'rat-kingdom-run-idle-functions "king")
      (should (eql (length rat-kingdom-story-test--started) 1))
      (should rat-kingdom-king--restart-pending)
      ;; When it is idle it is restarted, once.
      (setq rat-kingdom-story-test--busy nil)
      (run-hook-with-args 'rat-kingdom-run-idle-functions "king")
      (should (eql (length rat-kingdom-story-test--started) 2))
      (should (equal (rat-kingdom-king-test--resumed-session) "session-1"))
      (should (string-search "Your tools may have changed"
                             (nth 1 (car rat-kingdom-story-test--started))))
      (should-not rat-kingdom-king--restart-pending)
      (run-hook-with-args 'rat-kingdom-run-idle-functions "king")
      (should (eql (length rat-kingdom-story-test--started) 2)))))

(ert-deftest rat-kingdom-king-test-refresh-only-tells-when-asked-to ()
  (rat-kingdom-story-test-with-repo (space _path)
    (let ((rat-kingdom-mcp--tools (copy-sequence rat-kingdom-mcp--tools))
          (rat-kingdom-king-restart-on-reload nil)
          (rat-kingdom-king--restart-pending nil))
      (rat-kingdom-king-test--tell-busy)
      (rat-kingdom-king-test--start space)
      (rat-kingdom-run-update space "king" :session-id "session-1")
      (rat-kingdom-king-test--change-a-tool)
      (should (eq (rat-kingdom-king-refresh space) 'changed))
      (should-not rat-kingdom-king--restart-pending)
      (run-hook-with-args 'rat-kingdom-run-idle-functions "king")
      (should (eql (length rat-kingdom-story-test--started) 1))
      (should-not rat-kingdom-story-test--stopped)
      (should (rat-kingdom-king-stale-p space)))))

;;;; Compacting the king's context

(defmacro rat-kingdom-king-test-compacting (&rest body)
  "Run BODY with no compaction of the king's context under way.
Cancel any timer for another try at it afterwards."
  (declare (indent 0))
  `(let ((rat-kingdom-king--compaction nil)
         (rat-kingdom-king--compaction-retry nil))
     (unwind-protect (progn ,@body)
       (rat-kingdom-king--cancel-compaction-retry))))

(ert-deftest rat-kingdom-king-test-compact-waits-for-the-turn ()
  (rat-kingdom-story-test-with-repo (space _path)
    (rat-kingdom-king-test-compacting
      (rat-kingdom-king-test--tell-busy)
      (rat-kingdom-king-test--start space)
      ;; The king asks in the middle of its turn; nothing is sent yet.
      (setq rat-kingdom-story-test--busy t)
      (should (string-search "when this turn ends"
                             (rat-kingdom-king-test--ok
                              "compact_self"
                              '(focus . "the open stories\nand S-1"))))
      (should (equal rat-kingdom-king--compaction
                     '(scheduled . "the open stories\nand S-1")))
      (should-not rat-kingdom-story-test--sent)
      ;; News that comes meanwhile waits, even for a king that is idle.
      (rat-kingdom-story-start space "demo" "Add a file" nil "S-1")
      (rat-kingdom-reaction-run space)
      (rat-kingdom-story-test--work space "S-1" "feature.txt")
      (rat-kingdom-story-test--settle space "S-1")
      (let ((news (rat-kingdom-king-test--news space)))
        (should news)
        (setq rat-kingdom-story-test--busy nil)
        (should (zerop (rat-kingdom-king-deliver space)))
        (should-not rat-kingdom-story-test--sent)
        ;; Another run's turn ending does nothing.
        (run-hook-with-args 'rat-kingdom-run-idle-functions "S-1.1")
        (should-not rat-kingdom-story-test--sent)
        ;; When the king's turn ends it is given /compact, on one line.
        (run-hook-with-args 'rat-kingdom-run-idle-functions "king")
        (should (equal rat-kingdom-story-test--sent
                       '(("king" . "/compact the open stories and S-1"))))
        (should (eq rat-kingdom-king--compaction 'compacting))
        (should (equal (rat-kingdom-king-test--news space) news))
        ;; A second ask while it compacts is refused.
        (should (cdr (rat-kingdom-king-test--call "compact_self")))
        ;; When the compaction's turn ends, the king is told, with the news.
        (run-hook-with-args 'rat-kingdom-run-idle-functions "king")
        (should (eql (length rat-kingdom-story-test--sent) 2))
        (let ((text (cdr (car rat-kingdom-story-test--sent))))
          (should (string-prefix-p rat-kingdom-king-compacted-text text))
          (should (string-search "Call `status`" text))
          (dolist (item news)
            (should (string-search item text))))
        (should-not (rat-kingdom-king-test--news space))
        (should-not rat-kingdom-king--compaction)
        ;; And only once.
        (run-hook-with-args 'rat-kingdom-run-idle-functions "king")
        (should (eql (length rat-kingdom-story-test--sent) 2))))))

(ert-deftest rat-kingdom-king-test-compact-without-news-or-focus ()
  (rat-kingdom-story-test-with-repo (space _path)
    (rat-kingdom-king-test-compacting
      (rat-kingdom-king-test--tell-busy)
      (rat-kingdom-king-test--start space)
      (setq rat-kingdom-story-test--busy t)
      (rat-kingdom-king-test--ok "compact_self" '(focus . "  "))
      ;; The turn ends, but the user has typed something not sent: the
      ;; engine tries again later.
      (run-hook-with-args 'rat-kingdom-run-idle-functions "king")
      (should-not rat-kingdom-story-test--sent)
      (should (timerp rat-kingdom-king--compaction-retry))
      (setq rat-kingdom-story-test--busy nil)
      (rat-kingdom-king--compact-step space)
      (should-not rat-kingdom-king--compaction-retry)
      (should (equal (cdr (car rat-kingdom-story-test--sent)) "/compact"))
      ;; With no news the notice comes alone.
      (run-hook-with-args 'rat-kingdom-run-idle-functions "king")
      (should (equal (cdr (car rat-kingdom-story-test--sent))
                     rat-kingdom-king-compacted-text))
      (should-not rat-kingdom-king--compaction))))

(ert-deftest rat-kingdom-king-test-compact-by-the-user ()
  (rat-kingdom-story-test-with-repo (space _path)
    (rat-kingdom-king-test-compacting
      (should-error (rat-kingdom-king-compact "anything") :type 'user-error)
      (rat-kingdom-king-test--tell-busy)
      (rat-kingdom-king-test--start space)
      ;; A king between turns is compacted at once.
      (rat-kingdom-king-compact "")
      (should (equal rat-kingdom-story-test--sent '(("king" . "/compact"))))
      (should (eq rat-kingdom-king--compaction 'compacting))
      ;; A new session forgets a compaction under way.
      (rat-kingdom-run-stop space "king")
      (rat-kingdom-king-test--start space)
      (should-not rat-kingdom-king--compaction)
      ;; A busy one when its turn ends.
      (setq rat-kingdom-story-test--sent nil
            rat-kingdom-story-test--busy t)
      (rat-kingdom-king-compact "the plan")
      (should-not rat-kingdom-story-test--sent)
      (setq rat-kingdom-story-test--busy nil)
      (run-hook-with-args 'rat-kingdom-run-idle-functions "king")
      (should (equal rat-kingdom-story-test--sent
                     '(("king" . "/compact the plan")))))))

(ert-deftest rat-kingdom-king-test-compact-through-agent-shell ()
  ;; The king runs in an agent-shell buffer whose agent-shell is stubbed:
  ;; its events are fired by hand and what it is given is recorded.
  (rat-kingdom-story-test-with-repo (space _path)
    (rat-kingdom-king-test-compacting
      (let ((buffer (generate-new-buffer " *rat-kingdom-king-compact*"))
            (require (symbol-function 'require))
            (rat-kingdom-run-backend nil)
            (rat-kingdom-agent-shell-session-end-command nil)
            (events nil)
            (inserted nil)
            (busy nil))
        (unwind-protect
            (cl-letf (((symbol-function 'require)
                       (lambda (feature &rest args)
                         (or (eq feature 'agent-shell)
                             (apply require feature args))))
                      ;; Kept where `rat-kingdom-king-test--call' looks.
                      ((symbol-function 'rat-kingdom-agent-shell-run-config)
                       (lambda (run token)
                         (push (list run nil token)
                               rat-kingdom-story-test--started)
                         nil))
                      ((symbol-function 'agent-shell--start)
                       (lambda (&rest _) buffer))
                      ((symbol-function 'agent-shell-subscribe-to)
                       (lambda (&rest args)
                         (push (cons (plist-get args :event)
                                     (plist-get args :on-event))
                               events)))
                      ((symbol-function 'agent-shell-insert)
                       (lambda (&rest args)
                         (push (plist-get args :text) inserted)))
                      ((symbol-function 'shell-maker-busy)
                       (lambda () busy)))
              (cl-flet ((fire (event)
                          (funcall (alist-get event events) nil)
                          ;; The turn-complete handler runs the idle
                          ;; functions from a timer.
                          (dotimes (_ 5) (accept-process-output nil 0.01))))
                (with-current-buffer buffer
                  (setq-local agent-shell--state
                              (list (cons :session (list (cons :id "s-1"))))))
                (rat-kingdom-king-test--start space)
                (fire 'prompt-ready)
                (should (string-search "You are the king" (car inserted)))
                ;; In its turn the king asks for a compaction.
                (setq busy t)
                (rat-kingdom-king-test--ok "compact_self"
                                           '(focus . "open stories"))
                (should (eql (length inserted) 1))
                (setq busy nil)
                (fire 'turn-complete)
                (should (equal (car inserted) "/compact open stories"))
                (fire 'turn-complete)
                (should (equal (car inserted) rat-kingdom-king-compacted-text))
                (should (eql (length inserted) 3))
                (should-not rat-kingdom-king--compaction)))
          (rat-kingdom-run-stop space "king")
          (when (buffer-live-p buffer)
            (kill-buffer buffer)))))))

(ert-deftest rat-kingdom-king-test-compact-is-the-kings-alone ()
  (should (member "compact_self" (rat-kingdom-mcp-tool-names 'king)))
  (dolist (role '(rat researcher foreman consul))
    (should-not (member "compact_self" (rat-kingdom-mcp-tool-names role))))
  (should (string-search "compact_self" (rat-kingdom-king-tool-names)))
  (should (string-search "Call `compact_self` when the user asks"
                         (rat-kingdom-king-instructions))))

(ert-deftest rat-kingdom-king-test-names-work-items-in-plain-words ()
  (let ((text (replace-regexp-in-string "[ \n]+" " "
                                        (rat-kingdom-king-instructions))))
    (should (string-search "When you name a work item (a story, task, \
ticket, pull request, doc, milestone or phase), say what it is in plain \
words" text))
    (should (string-search "\"the Argo CD login fix (ENG-10252)\"" text))
    (should (string-search "Never use an id or a short label such as S3b, \
g7d, M1 or D-2166 alone." text))
    (should (string-search "Put the id in parentheses after the \
description, or leave it out." text))
    (should (string-search "every \"Next:\" line and every spoken part"
                           text))))

;;;; Tasks

(ert-deftest rat-kingdom-king-test-status-lists-available-tasks ()
  (rat-kingdom-task-test-with-tracker (space fake)
    (rat-kingdom-king-test--start space)
    (setf (rat-kingdom-task-test-fake-tasks fake)
          (append (rat-kingdom-task-test-fake-tasks fake)
                  (list (list :id "T-0" :title "Zeroth" :status "open"
                              :priority 3 :type "task")
                        (list :id "T-3" :title "Aardvark" :status "open"
                              :priority 1 :type "bug"))))
    ;; Status projects the tracker's ready tasks and lists them by
    ;; priority, then id.
    (should (string-search "Stories in progress:\n- none\n\nAvailable tasks:
- First (T-1) [demo] P1 task
- Aardvark (T-3) [demo] P1 bug
- Zeroth (T-0) [demo] P3 task"
                           (rat-kingdom-king-test--ok "status")))
    ;; A tracker that fails does not stop status.
    (setf (rat-kingdom-task-test-fake-fail fake) t)
    (should (string-search "- Zeroth (T-0) [demo] P3 task"
                           (rat-kingdom-king-test--ok "status")))
    (setf (rat-kingdom-task-test-fake-fail fake) nil)
    ;; Nothing ready.
    (dolist (task (rat-kingdom-task-test-fake-tasks fake))
      (plist-put task :status "closed"))
    (let ((status (rat-kingdom-king-test--ok "status")))
      (should (string-suffix-p "Available tasks:\n- none" status)))
    ;; No tracker at all.
    (let ((rat-kingdom-task-adapter-function #'ignore))
      (should (string-suffix-p
               "Available tasks:\n- none (no repository has a task tracker)"
               (rat-kingdom-king-test--ok "status"))))))

(ert-deftest rat-kingdom-king-test-starts-a-story-from-a-task ()
  (rat-kingdom-task-test-with-tracker (space fake)
    (rat-kingdom-king-test--start space)
    (should (rat-kingdom-task-test--available space))
    (let* ((answer (rat-kingdom-king-test--ok "story_start" '(repo . "demo")
                                              '(task . "T-1")))
           (id (progn (string-match "Started First (\\(S-[0-9a-f]+\\)) for the task \
First (T-1) with the workflow" answer)
                      (match-string 1 answer))))
      (should id)
      (should (equal (rat-kingdom-story-test--get space id :task) "T-1"))
      (should (equal (rat-kingdom-story-test--get space id :title) "First"))
      (should (equal (rat-kingdom-story-test--get space id :description)
                     "Do it"))
      (should-not (rat-kingdom-task-test--available space))
      (should (member (list 'claim "T-1" id)
                      (rat-kingdom-task-test-fake-calls fake)))
      ;; A task can have only one live story.
      (let ((answer (rat-kingdom-king-test--call "story_start" '(repo . "demo")
                                                 '(task . "T-1"))))
        (should (cdr answer))
        (should (string-search (format "The story %s already works on the \
task T-1" id)
                               (car answer)))))))

(ert-deftest rat-kingdom-king-test-a-task-with-the-kings-description ()
  (rat-kingdom-task-test-with-tracker (space fake)
    (rat-kingdom-king-test--start space)
    ;; T-2 is not ready, so it is looked up in the tracker.
    (let* ((answer (rat-kingdom-king-test--ok
                    "story_start" '(repo . "demo") '(task . "T-2")
                    '(description . "Fix it this way.")))
           (id (progn (string-match "Started Second (\\(S-[0-9a-f]+\\))" answer)
                      (match-string 1 answer))))
      (should (member '(show "T-2") (rat-kingdom-task-test-fake-calls fake)))
      (should (equal (rat-kingdom-story-test--get space id :title) "Second"))
      (should (equal (rat-kingdom-story-test--get space id :description)
                     "Fix it this way.\n\nThis story works on the tracker \
task T-2: Second"))
      (should (equal (rat-kingdom-story-test--get space id :task) "T-2")))))

(ert-deftest rat-kingdom-king-test-title-first-with-distinct-task-title ()
  (rat-kingdom-task-test-with-tracker (space fake)
    (rat-kingdom-king-test--start space)
    (let* ((title "Fix login (retry path)")
           (answer (rat-kingdom-king-test--ok
                    "story_start" '(repo . "demo") '(task . "T-1")
                    (cons 'title title)))
           (story (car (rat-kingdom-story-list space)))
           (id (plist-get story :identity))
           (name (format "%s (%s)" title id)))
      ;; Readable names do not replace IDs in the story or the tracker.
      (should id)
      (should (string-prefix-p
               (format "Started %s for the task First (T-1) with the workflow"
                       name)
               answer))
      (should (equal (rat-kingdom-story-test--get space id :title) title))
      (should (equal (rat-kingdom-story-test--get space id :task) "T-1"))
      (should (member (list 'claim "T-1" id)
                      (rat-kingdom-task-test-fake-calls fake)))
      (should (string-search (format "- %s [demo]" name)
                             (rat-kingdom-king-test--ok "status")))
      ;; The ID, not the display name, remains the tool argument.
      (should (cdr (rat-kingdom-king-test--call "story_show"
                                               (cons 'story name))))
      (should (string-prefix-p
               (format "%s in demo\n" name)
               (rat-kingdom-king-test--ok "story_show" (cons 'story id))))
      (should (string-prefix-p
               (format "Cancelled %s." name)
               (rat-kingdom-king-test--ok "story_cancel" (cons 'story id))))
      (should-not (rat-kingdom-story-get space id))
      (should (string-prefix-p
               (format "%s in demo\n" name)
               (rat-kingdom-king-test--ok "story_show" (cons 'story id)))))))

(ert-deftest rat-kingdom-king-test-title-first-when-titles-are-missing ()
  (should (equal (rat-kingdom-story--title
                  '(:identity "S-1" :payload (:title " ")))
                 "Untitled story (S-1)"))
  (should (equal (rat-kingdom-king--item-name "T-1" nil "Untitled task")
                 "Untitled task (T-1)"))
  (should (equal (rat-kingdom-king--item-name "E-1" nil) "E-1")))

(ert-deftest rat-kingdom-king-test-story-start-errors-for-tasks ()
  (rat-kingdom-task-test-with-tracker (space fake)
    (rat-kingdom-king-test--start space)
    (let ((answer (rat-kingdom-king-test--call "story_start" '(repo . "demo")
                                               '(task . "T-9"))))
      (should (cdr answer))
      (should (string-search "The tracker of demo has no task T-9"
                             (car answer))))
    (let* ((rat-kingdom-task-adapter-function #'ignore)
           (answer (rat-kingdom-king-test--call "story_start" '(repo . "demo")
                                                '(task . "T-1"))))
      (should (cdr answer))
      (should (string-search "The repository demo has no task tracker"
                             (car answer))))
    ;; Without a task, a title and a description are needed.
    (let ((answer (rat-kingdom-king-test--call "story_start" '(repo . "demo")
                                               '(description . "D"))))
      (should (cdr answer))
      (should (string-search "Give a title" (car answer))))
    (should (cdr (rat-kingdom-king-test--call "story_start" '(repo . "demo")
                                              '(title . "T"))))
    (should-not (rat-kingdom-story-list space))))

(provide 'rat-kingdom-king-test)
;;; rat-kingdom-king-test.el ends here
