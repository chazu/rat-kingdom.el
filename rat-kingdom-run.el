;;; rat-kingdom-run.el --- One agent doing one job -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chaz Straney

;; Author: Chaz Straney <chaz.straney@gmail.com>
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is not part of GNU Emacs.

;;; Commentary:

;; A run is one agent session doing one job in one worktree (DESIGN.md,
;; section 8).  Its record is a `run' tuple, replaced on each change.
;;
;; A run's state:
;;
;;   starting   recorded, its agent not yet started
;;   working    its agent has been started
;;   ready      the agent called `finish'; a result is recorded
;;   blocked    the agent called `block'
;;   exited     the agent's session ended before it reported
;;   interrupted  Emacs stopped while the agent was working
;;   stopped    stopped on purpose
;;
;; The state says what the agent reported, never what its process did:
;; only `finish' makes a run ready.
;;
;; A run's record has `:recorded', when it was recorded, and
;; `:launched', when its agent was started.  A worker reports through
;; the tools of the rat-kingdom endpoint (rat-kingdom-mcp.el), and its
;; agent connects to the endpoint only when its session starts.  If that
;; connection fails, the worker can work but can never report.
;; `rat-kingdom-run-toolless-p' says when that has happened: the agent
;; was given the endpoint and has not listed its tools
;; `rat-kingdom-run-connect-timeout' seconds after it was started.
;; rat-kingdom-story.el replaces such a worker.
;;
;; The reaction `rat-kingdom-run-launch' starts the agent of any run
;; that is `starting', so a run recorded just before a crash is started
;; after it.
;;
;; How an agent is started is the backend's business; see
;; `rat-kingdom-run-backend'.  The default is agent-shell.  Tests use a
;; backend that starts nothing.
;;
;; Two tools are offered to a worker here: `finish' and `block'.
;; rat-kingdom-fact.el adds `note_fact', and rat-kingdom-message.el
;; `inbox'.  A worker is a rat, which commits code, or a researcher,
;; which writes docs; rat-kingdom-doc.el gives the researcher its own
;; `finish' and its doc tools.
;;
;; A run need not belong to a story.  The king is a run too; see
;; rat-kingdom-king.el.
;;
;; Every rat, that is every run but the king's, has a name, `:name' in
;; its record, taken in turn from `rat-kingdom-rat-names'.  The name is
;; for people: buffers, status lines and news show it, as Pip-3a9c,
;; with the run's id beside it.  Ids stay the references tools take.
;; The place in the list is kept in a file in `rat-kingdom-directory',
;; so that it carries on after a restart, and a name a live rat holds
;; is skipped, so no two live rats share one.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'rat-kingdom-space)
(require 'rat-kingdom-reaction)
(require 'rat-kingdom-git)
(require 'rat-kingdom-mcp)

(autoload 'rat-kingdom-agent-shell-start "rat-kingdom-agent-shell")
(autoload 'rat-kingdom-agent-shell-stop "rat-kingdom-agent-shell")
(autoload 'rat-kingdom-agent-shell-send "rat-kingdom-agent-shell")
(autoload 'rat-kingdom-agent-shell-busy-p "rat-kingdom-agent-shell")

(defconst rat-kingdom-run-default-backend
  (list :start #'rat-kingdom-agent-shell-start
        :stop #'rat-kingdom-agent-shell-stop
        :send #'rat-kingdom-agent-shell-send
        :busy #'rat-kingdom-agent-shell-busy-p)
  "The backend used when `rat-kingdom-run-backend' is nil: agent-shell.")

(defvar rat-kingdom-run-backend nil
  "How agents are started and stopped, as a property list of functions.
Nil means `rat-kingdom-run-default-backend'.
`:start' is called with the run's record and its prompt.  It starts an
agent in the run's worktree, sends it the prompt, and returns a handle.
If the record has `:resume', a session id, it should take that session
up again instead of starting a new one.  `:agent' in the record names
the kind of agent to run, such as \"claude\" or \"codex\"; nil means the
backend's default.  It should arrange for
`rat-kingdom-run-exited' to be called if the agent's session ends, and
for `rat-kingdom-run-idle-functions' to run when the agent ends a turn.
`:stop' is called with the handle.  `:send' is called with the handle
and a text; it gives the agent the text as its next prompt and returns
non-nil, or returns nil if the agent cannot take one now.  `:busy' is
called with the handle; it returns non-nil if the agent is in the
middle of a turn or the user has typed input there that is not yet
sent, so that the agent must not be stopped now.")

;; An Emacs that loaded an older version of this file holds a copy of
;; the built-in backend here, perhaps an incomplete one; use the
;; current default instead.
(when (cl-loop for (_key function) on rat-kingdom-run-backend by #'cddr
               always (memq function '(rat-kingdom-agent-shell-start
                                       rat-kingdom-agent-shell-stop
                                       rat-kingdom-agent-shell-send
                                       rat-kingdom-agent-shell-busy-p)))
  (setq rat-kingdom-run-backend nil))

(defun rat-kingdom-run--backend (key)
  "Return the function KEY, such as `:start', of the backend in use."
  (plist-get (or rat-kingdom-run-backend rat-kingdom-run-default-backend) key))

(defvar rat-kingdom-run-idle-functions nil
  "Functions called with a run's id when its agent has ended a turn.")

(defcustom rat-kingdom-run-rat-instructions
  "You are a worker in a rat-kingdom swarm. You have one task. Do it and \
nothing else.

Rules:
- Work only in your worktree, on your branch. They are yours alone.
- Commit your work locally. Never push, and never touch another branch. \
Pushing is blocked in your environment: git push and gh fail. Do not try to \
work around that.
- gh is denied; for read-only GitHub queries run `rk-gh-read` instead, \
for example `rk-gh-read pr view 12 -R owner/repo --comments`. It allows pr \
view|list|diff|checks|status, issue view|list|status, run view|list, repo \
view, release view|list, search and workflow view|list, and refuses the rest.
- Run the checks that apply before you report.
- When the task is done and committed, call the `finish' tool of the \
rat-kingdom server with a summary and the checks you ran. Your worktree \
must be clean.
- If you cannot finish, call the `block' tool and say what you need.
- When you learn something a later worker in this repository would want to \
know, such as a convention, a pitfall, how to build or test something, or \
where something lives, record it with the `note_fact' tool. Do not use it \
for progress reports on this task.
- Messages from the king arrive between your turns; during a long turn, \
check `inbox` now and then, and always before you call `finish`.
- After `finish' or `block', stop. Do not start other work."
  "What every worker is told before its task."
  :type 'string
  :group 'rat-kingdom)

(defcustom rat-kingdom-run-researcher-instructions
  "You are a researcher in a rat-kingdom swarm. You have one task: find \
things out and write them down. Do it and nothing else.

Rules:
- Investigate the task in your worktree, and elsewhere as you need to: \
read code, run read-only commands, look things up.
- Write what you find with the `write_doc' tool of the rat-kingdom server: \
a title and a Markdown body, and a topic if one fits. It answers with the \
doc's id. To revise a doc, call `write_doc' again with its id. A doc is \
read by the king, who reviews it, and once approved by every later worker \
in this repository, so make each one stand on its own.
- Read a doc you are told of with `read_doc'.
- When you learn something a later worker in this repository would want to \
know, such as a convention, a pitfall, how to build or test something, or \
where something lives, record it with the `note_fact' tool.
- Do not commit code. Your docs are your work; your worktree is for looking.
- When your docs are written, call the `finish' tool with a summary and the \
checks you ran, if any. It fails, and says why, if you have written no doc.
- If you cannot finish, call the `block' tool and say what you need.
- Messages from the king arrive between your turns; during a long turn, \
check `inbox` now and then, and always before you call `finish`.
- After `finish' or `block', stop. Do not start other work."
  "What every researcher is told before its task.
A researcher is the worker of a `research' story (rat-kingdom-doc.el)."
  :type 'string
  :group 'rat-kingdom)

(defun rat-kingdom-run-instructions (role)
  "Return what a worker in ROLE, a symbol or string, is told before its task.
A researcher gets `rat-kingdom-run-researcher-instructions'; any other
worker `rat-kingdom-run-rat-instructions'."
  (if (equal (format "%s" role) "researcher")
      rat-kingdom-run-researcher-instructions
    rat-kingdom-run-rat-instructions))

(defcustom rat-kingdom-run-ignored-paths '(".agent-shell/")
  "Paths in a worktree that the harness writes for itself.
Each is a path prefix relative to the worktree.  `finish' does not count
a file under one of them as uncommitted or untracked work.  The default
is where the agent-shell backend keeps the worker's own transcript."
  :type '(repeat string)
  :group 'rat-kingdom)

(defcustom rat-kingdom-run-connect-timeout 180
  "Seconds an agent may take to list its rat-kingdom tools, or nil.
An agent connects to the rat-kingdom endpoint when its session starts,
and lists its tools then.  A run whose agent was given the endpoint
and has not listed its tools this long after it was started has no
rat-kingdom tools, and never will: see `rat-kingdom-run-toolless-p'.
Claude Code gives up on a server after 30 seconds, so the default
leaves time for a session that is slow to start.  nil means that no
run is ever taken to be without tools; use it for an agent kind that
does not list its tools when its session starts."
  :type '(choice (const :tag "Never" nil) number)
  :group 'rat-kingdom)

(defvar rat-kingdom-run--handles (make-hash-table :test #'equal)
  "Hash table from run id to the handle its backend returned.")

(defvar-local rat-kingdom-run-buffer-id nil
  "The id of the run whose agent works in this buffer, or nil.
A backend that gives each agent a buffer sets it there; the agent-shell
backend does.  `rat-kingdom-buffer-run' reads it.")
;; A change of major mode in the buffer keeps it.
(put 'rat-kingdom-run-buffer-id 'permanent-local t)

;;;; Names

(defcustom rat-kingdom-rat-names
  '("Pip" "Nibbles" "Whiskers" "Scamper" "Remy" "Templeton" "Biscuit"
    "Pocket" "Squeak" "Maple" "Truffle" "Pepper" "Clover" "Hazel" "Button"
    "Gnocchi" "Mochi" "Pumpkin" "Sprout" "Juniper" "Rascal" "Bramble"
    "Sniffles" "Wiggles" "Cheddar" "Brie" "Gouda" "Crumb" "Toffee" "Noodle"
    "Pickles" "Dumpling" "Bean" "Tater" "Fig" "Sage" "Basil" "Ziggy"
    "Domino" "Pebble" "Zuzu" "Nutmeg" "Cinnamon" "Marble" "Smudge" "Tinker"
    "Rolo" "Twix" "Waffle" "Pretzel" "Kiwi" "Mango" "Tofu" "Bao" "Pippin"
    "Merry" "Acorn" "Biscotti" "Cashew" "Dottie" "Echo" "Fennel" "Ginger"
    "Hopper" "Inky" "Jellybean" "Kernel" "Lentil" "Muffin" "Nugget")
  "The names rats are given, in turn.
Each is one word.  A new rat takes the next name in the list that no
live rat holds; after the last, the list starts again."
  :type '(repeat string)
  :group 'rat-kingdom)

(defun rat-kingdom-run--names-file ()
  "Return the file that keeps the place in `rat-kingdom-rat-names'."
  (expand-file-name "rat-names" rat-kingdom-directory))

(defun rat-kingdom-run--names-place ()
  "Return the place in `rat-kingdom-rat-names' the next name is looked for at."
  (let ((file (rat-kingdom-run--names-file)))
    (or (and (file-readable-p file)
             (with-temp-buffer
               (insert-file-contents file)
               (let ((place (ignore-errors (read (current-buffer)))))
                 (and (natnump place) place))))
        0)))

(defun rat-kingdom-run--held-names (space)
  "Return the names that live rats in SPACE hold.
A rat is live while its run is starting, working or interrupted, or its
agent runs in this Emacs; a consul, or a run in another conversational
role (`rat-kingdom-consul-role-p'), is live until it is dismissed."
  (delq nil
        (mapcar (lambda (run)
                  (and (or (member (plist-get run :state)
                                   '("starting" "working" "interrupted"))
                           (rat-kingdom-consul-role-p (plist-get run :role))
                           (rat-kingdom-run-live-p (plist-get run :id)))
                       (plist-get run :name)))
                (rat-kingdom-run-list space))))

(defun rat-kingdom-run-new-name (space)
  "Return the next name from `rat-kingdom-rat-names' that no live rat holds.
SPACE holds the runs.  The place in the list moves past the name, and
is kept in `rat-kingdom-directory'.  If every name is held, the next is
given a number, as Pip2."
  (let* ((names (or rat-kingdom-rat-names '("Rat")))
         (count (length names))
         (place (rat-kingdom-run--names-place))
         (held (rat-kingdom-run--held-names space))
         (step (cl-loop for i below count
                        unless (member (nth (% (+ place i) count) names) held)
                        return i))
         (name (if step
                   (nth (% (+ place step) count) names)
                 (let ((base (nth (% place count) names)) (n 2))
                   (while (member (format "%s%d" base n) held)
                     (cl-incf n))
                   (format "%s%d" base n)))))
    (make-directory rat-kingdom-directory t)
    (with-temp-file (rat-kingdom-run--names-file)
      (prin1 (% (+ place (or step 0) 1) count) (current-buffer)))
    name))

(defun rat-kingdom-run-suffix (id)
  "Return the part of the run id ID that a rat's name is shown with.
That is the four hex digits of a story or consul, as 3a9c for S-3a9c.2
and C-3a9c, or else the id without its letter and dash, as T-1 for the
foreman F-T-1."
  (if (string-match "\\`[A-Z]-\\([0-9a-f]\\{4\\}\\)\\(?:[./]\\|\\'\\)" id)
      (match-string 1 id)
    (replace-regexp-in-string "\\`[A-Z]-\\|\\.[0-9]+\\'" "" id)))

(defun rat-kingdom-run-display-name (run)
  "Return the name RUN, a run record, is shown to people by, or nil.
That is its `:name' and the suffix of its id, as Pip-3a9c; nil if it
has no name, as the king has none."
  (when-let* ((name (plist-get run :name)))
    (format "%s-%s" name (rat-kingdom-run-suffix (plist-get run :id)))))

(defun rat-kingdom-run-label (run)
  "Return how RUN, a run record or an id, is named to people.
That is its display name with its id, as Pip-3a9c (S-3a9c.1), or its id
alone if it has no name.  An id is looked up in the default space."
  (let ((run (if (stringp run)
                 (or (ignore-errors
                       (rat-kingdom-run-get (rat-kingdom-space-default) run))
                     (list :id run))
               run)))
    (if-let* ((display (rat-kingdom-run-display-name run)))
        (format "%s (%s)" display (plist-get run :id))
      (plist-get run :id))))

;;;; Records

(defun rat-kingdom-run--record (tuple)
  "Return the run record in TUPLE.
A record is the tuple's payload with `:id', `:repo' and `:story'."
  (append (list :id (plist-get tuple :identity)
                :repo (plist-get tuple :scope)
                :story (plist-get tuple :owner))
          (plist-get tuple :payload)))

(defun rat-kingdom-run-get (space id)
  "Return the record of the run ID in SPACE, or nil."
  (when-let* ((tuple (rat-kingdom-space-rd space (list 'run :identity id))))
    (rat-kingdom-run--record tuple)))

(defun rat-kingdom-run-list (space &optional story)
  "Return the records of the runs in SPACE, or only those of STORY."
  (mapcar #'rat-kingdom-run--record
          (rat-kingdom-space-scan
           space (if story (list 'run :owner story) '(run)))))

(cl-defun rat-kingdom-run-create (space &key id (repo "system") story role
                                        agent model worktree branch target
                                        prompt resume name)
  "Record a new run in SPACE, to be started by `rat-kingdom-run-launch'.
ID names the run.  It belongs to STORY in REPO, plays ROLE, runs the
agent AGENT, and works in WORKTREE on BRANCH, which was cut from
TARGET.  AGENT names an agent kind, such as \"claude\" or \"codex\"; nil
leaves it to the backend, which for agent-shell means Claude Code.
MODEL, if given, is the Claude model id the agent runs; see
`rat-kingdom-worker-model'.  PROMPT is what its agent is told.  RESUME
is the id of an agent session to take up again, which must be one
AGENT started.  NAME is the rat's name; a run in any role but the
king's is given the next one, `rat-kingdom-run-new-name', unless it is
given.  A run of that name that is over is replaced.  The record has
`:recorded', the time now.  Return the record."
  (when-let* ((old (rat-kingdom-run-get space id)))
    (when (or (rat-kingdom-run-live-p id)
              (equal (plist-get old :state) "starting"))
      (error "There is already a run called %s" id)))
  (rat-kingdom-space-put
   space 'run :scope repo :identity id :owner story
   :payload (append (list :state "starting" :role (format "%s" role))
                    (let ((name (or name
                                    (and (not (equal (format "%s" role) "king"))
                                         (rat-kingdom-run-new-name space)))))
                      (and name (list :name name)))
                    (and agent (list :agent (format "%s" agent)))
                    (and model (list :model model))
                    (list :worktree worktree :branch branch :target target
                          :prompt prompt :resume resume
                          :recorded (funcall rat-kingdom-space-now-function)))
   :actor "engine")
  (rat-kingdom-run-get space id))

(defun rat-kingdom-run-live-p (id)
  "Return non-nil if the run ID has an agent started in this Emacs."
  (and (gethash id rat-kingdom-run--handles) t))

(defun rat-kingdom-run-handle (id)
  "Return what the backend returned when it started the run ID, or nil."
  (gethash id rat-kingdom-run--handles))

(defun rat-kingdom-run-update (space id &rest changes)
  "Change the record of the run ID in SPACE by the property list CHANGES.
Return the new record, or nil if there is no such run."
  (when-let* ((tuple (rat-kingdom-space-rd space (list 'run :identity id))))
    (let ((payload (copy-sequence (plist-get tuple :payload))))
      (while changes
        (setq payload (plist-put payload (pop changes) (pop changes))))
      (rat-kingdom-space-put space 'run :scope (plist-get tuple :scope)
                             :identity id :owner (plist-get tuple :owner)
                             :payload payload :actor "engine")
      (rat-kingdom-run-get space id))))

;;;; Starting and stopping

(defun rat-kingdom-run--launch (space id)
  "Start the agent of the run ID in SPACE and mark the run working.
The record is given `:launched', the time now.  If the agent cannot be
started, the run is marked exited, with the error."
  (let ((run (rat-kingdom-run-get space id)))
    (condition-case err
        (progn
          (puthash id
                   (funcall (rat-kingdom-run--backend :start)
                            run (plist-get run :prompt))
                   rat-kingdom-run--handles)
          (rat-kingdom-run-update
           space id :state "working"
           :launched (funcall rat-kingdom-space-now-function)))
      (error
       (remhash id rat-kingdom-run--handles)
       (rat-kingdom-mcp-revoke id)
       (message "rat-kingdom: could not start %s: %s" id
                (error-message-string err))
       (rat-kingdom-run-update space id :state "exited"
                               :error (error-message-string err))))))

(rat-kingdom-defreaction rat-kingdom-run-launch
  "Start the agent of a run that has been recorded but not started."
  :read (run :identity $run :state starting)
  (rat-kingdom-run--launch rat-kingdom-reaction-space $run))

(defun rat-kingdom-run-stop (space id)
  "Stop the agent of the run ID in SPACE and mark the run stopped.
Nothing in its worktree is touched.  A run that already reported keeps
its state."
  (when-let* ((handle (gethash id rat-kingdom-run--handles)))
    (remhash id rat-kingdom-run--handles)
    (with-demoted-errors "rat-kingdom: stopping a run: %S"
      (funcall (rat-kingdom-run--backend :stop) handle)))
  (rat-kingdom-mcp-revoke id)
  (when-let* ((run (rat-kingdom-run-get space id))
              ((member (plist-get run :state)
                       '("starting" "working" "exited" "interrupted"))))
    (rat-kingdom-run-update space id :state "stopped")))

(defvar rat-kingdom-run--warned-no-send nil
  "Non-nil once a backend without `:send' has been warned about.")

(defun rat-kingdom-run-send (id text)
  "Give the agent of the run ID TEXT as its next prompt.
Return non-nil if it took it, and nil if the run has no agent in this
Emacs or the agent cannot take a prompt now.  A backend without `:send'
never takes one; that is warned about once."
  (when-let* ((handle (gethash id rat-kingdom-run--handles)))
    (if-let* ((send (rat-kingdom-run--backend :send)))
        (funcall send handle text)
      (unless rat-kingdom-run--warned-no-send
        (setq rat-kingdom-run--warned-no-send t)
        (display-warning 'rat-kingdom
                         "The run backend has no :send, so no agent can be \
given a prompt after it starts; see `rat-kingdom-run-backend'"))
      nil)))

(defun rat-kingdom-run-busy-p (id)
  "Return non-nil if the agent of the run ID must not be stopped now.
That is while it is in the middle of a turn or the user has typed input
there that is not yet sent.  A backend without `:busy' cannot tell, so
its agents are always taken to be busy.  A run with no agent in this
Emacs is not busy."
  (when-let* ((handle (gethash id rat-kingdom-run--handles)))
    (if-let* ((busy (rat-kingdom-run--backend :busy)))
        (funcall busy handle)
      t)))

(defvar rat-kingdom-run--dying nil
  "Non-nil once Emacs has begun to exit.
Sessions that end from then on were interrupted, not ended.")

(defun rat-kingdom-run--note-dying ()
  "Note that Emacs has begun to exit."
  (setq rat-kingdom-run--dying t))

(add-hook 'kill-emacs-hook #'rat-kingdom-run--note-dying)

(defun rat-kingdom-run-exited (id)
  "Note that the agent session of the run ID has ended.
A run that had not reported becomes `exited'.  Backends call this.
While Emacs is exiting nothing is recorded, so that the run is found
interrupted when Emacs next starts."
  (unless rat-kingdom-run--dying
    (remhash id rat-kingdom-run--handles)
    (rat-kingdom-mcp-revoke id)
    (let ((space (rat-kingdom-space-default)))
      (when-let* ((run (rat-kingdom-run-get space id))
                  ((member (plist-get run :state) '("starting" "working"))))
        (rat-kingdom-run-update space id :state "exited")))))

(defun rat-kingdom-run-toolless-p (run &optional now)
  "Return non-nil if the agent of RUN, a run record, has no rat-kingdom tools.
That is so when RUN is working, its agent was started in this Emacs
and given the rat-kingdom endpoint, the agent has not listed or called
its tools (`rat-kingdom-mcp-silent-p'), and more than
`rat-kingdom-run-connect-timeout' seconds have passed since RUN was
started.  NOW is the time to count to, by default the space's time
now.  Such an agent can work, but it cannot call `finish', `block',
`inbox' or `note_fact', so its run would stay working for ever."
  (when-let* ((limit rat-kingdom-run-connect-timeout)
              (launched (plist-get run :launched))
              (id (plist-get run :id)))
    (and (equal (plist-get run :state) "working")
         (rat-kingdom-run-live-p id)
         (rat-kingdom-mcp-silent-p id)
         (> (- (or now (funcall rat-kingdom-space-now-function)) launched)
            limit))))

(defun rat-kingdom-run-reconcile (space)
  "Mark interrupted every run in SPACE whose agent is not in this Emacs.
Only runs recorded as working are touched.  Return their ids."
  (let (ids)
    (dolist (run (rat-kingdom-run-list space))
      (when (and (equal (plist-get run :state) "working")
                 (not (rat-kingdom-run-live-p (plist-get run :id))))
        (rat-kingdom-run-update space (plist-get run :id)
                                :state "interrupted")
        (push (plist-get run :id) ids)))
    (nreverse ids)))

;;;; The worker's tools

(defun rat-kingdom-run--calling (context)
  "Return the space and the record of the run that CONTEXT says is calling."
  (let* ((space (rat-kingdom-space-default))
         (run (rat-kingdom-run-get space (plist-get context :run))))
    (unless run
      (error "This run is over"))
    (list space run)))

(defun rat-kingdom-run--story-waiting-p (space run)
  "Return non-nil if RUN's story in SPACE still waits for its work."
  (rat-kingdom-space-rd space (list 'story :identity (plist-get run :story)
                                    :awaiting "worker"
                                    :run (plist-get run :id))))

(defun rat-kingdom-run--dirty-paths (worktree)
  "Return the paths in WORKTREE that Git sees as changed or untracked.
Paths under a prefix in `rat-kingdom-run-ignored-paths' are left out.
Git's porcelain v2 format is read because its lines never start with a
space, which `rat-kingdom-git' would trim off.  A renamed file is named
by its new path."
  (let (paths)
    (dolist (line (split-string (rat-kingdom-git worktree "status"
                                                 "--porcelain=v2")
                                "\n" t))
      (let ((path (cond
                   ;; "? path" untracked, "! path" ignored.
                   ((string-match "\\`[?!] \\(.*\\)\\'" line)
                    (match-string 1 line))
                   ;; "1 XY sub mH mI mW hH hI path" ordinary change.
                   ((string-match "\\`1 \\(?:[^ ]+ \\)\\{7\\}\\(.*\\)\\'" line)
                    (match-string 1 line))
                   ;; "2 XY sub mH mI mW hH hI Xscore path\torig" rename.
                   ((string-match "\\`2 \\(?:[^ ]+ \\)\\{8\\}\\([^\t]*\\)" line)
                    (match-string 1 line))
                   ;; "u XY sub m1 m2 m3 mW h1 h2 h3 path" unmerged.
                   ((string-match "\\`u \\(?:[^ ]+ \\)\\{9\\}\\(.*\\)\\'" line)
                    (match-string 1 line))
                   ;; "# ..." headers are only printed with --branch.
                   ((string-prefix-p "#" line) nil)
                   (t line))))
        (when (and path
                   (not (cl-some (lambda (prefix) (string-prefix-p prefix path))
                                 rat-kingdom-run-ignored-paths)))
          (push path paths))))
    (nreverse paths)))

(defun rat-kingdom-run--finish (context arguments)
  "Record that the calling run's work is done.
CONTEXT names the run; ARGUMENTS has `summary' and `checks'."
  (pcase-let* ((`(,space ,run) (rat-kingdom-run--calling context))
               (worktree (plist-get run :worktree))
               (branch (plist-get run :branch)))
    (unless (rat-kingdom-run--story-waiting-p space run)
      (error "This task is no longer waiting for work"))
    (unless (equal (rat-kingdom-git worktree "rev-parse" "--abbrev-ref" "HEAD")
                   branch)
      (error "Your worktree is not on your branch %s; check it out" branch))
    (let ((dirty (rat-kingdom-run--dirty-paths worktree)))
      (when dirty
        (error "Your worktree has uncommitted or untracked files; \
commit what belongs to the task and remove the rest: %s"
               (string-join dirty ", "))))
    (when (equal (rat-kingdom-git worktree "rev-list" "--count"
                                  (concat (plist-get run :target) "..HEAD"))
                 "0")
      (error "Your branch has no commits of its own; commit your work first"))
    (let ((commit (rat-kingdom-git-rev worktree "HEAD")))
      (rat-kingdom-space-with-transaction space
        (rat-kingdom-space-put
         space 'result :scope (plist-get run :repo)
         :identity (plist-get run :story) :owner (plist-get run :story)
         :payload (list :commit commit :run (plist-get run :id)
                        :summary (alist-get 'summary arguments)
                        :checks (alist-get 'checks arguments))
         :actor (plist-get run :id))
        (rat-kingdom-run-update space (plist-get run :id)
                                :state "ready" :commit commit))
      (format "Recorded commit %s. Your task is finished. Stop here; do not \
start other work."
              (substring commit 0 10)))))

(defun rat-kingdom-run--block (context arguments)
  "Record that the calling run cannot go on.
CONTEXT names the run; ARGUMENTS has `summary'."
  (pcase-let ((`(,space ,run) (rat-kingdom-run--calling context)))
    (unless (rat-kingdom-run--story-waiting-p space run)
      (error "This task is no longer waiting for work"))
    (rat-kingdom-space-with-transaction space
      (rat-kingdom-space-put
       space 'blocked :scope (plist-get run :repo)
       :identity (plist-get run :story) :owner (plist-get run :story)
       :payload (list :run (plist-get run :id)
                      :summary (alist-get 'summary arguments))
       :actor (plist-get run :id))
      (rat-kingdom-run-update space (plist-get run :id) :state "blocked"))
    "Recorded. Your work is kept as it is. Stop here; do not start other work."))

(rat-kingdom-mcp-define-tool
 "finish"
 :description "Report that your task is done. Call this once your work is \
committed on your branch and your worktree is clean. It fails, and tells you \
why, if that is not so. After it succeeds, stop."
 :roles '(rat)
 :args '((:name "summary" :type string
          :description "What you changed and why, in a few sentences.")
         (:name "checks" :type string
          :description "The checks you ran and how each came out, for \
example \"go test ./... passed\". Say so if you ran none."))
 :function #'rat-kingdom-run--finish)

(rat-kingdom-mcp-define-tool
 "block"
 :description "Report that you cannot finish your task. Your work so far is \
kept. After it succeeds, stop."
 :roles '(rat researcher)
 :args '((:name "summary" :type string
          :description "What stopped you and what you need to go on."))
 :function #'rat-kingdom-run--block)

(provide 'rat-kingdom-run)
;;; rat-kingdom-run.el ends here
