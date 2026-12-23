;;; rat-kingdom-king.el --- The agent the user talks to -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chaz Straney

;; Author: Chaz Straney <chaz.straney@gmail.com>
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is not part of GNU Emacs.

;;; Commentary:

;; The king is a long-lived agent the user talks to (DESIGN.md, section
;; 9).  It captures work as stories, hands them to workers, reviews what
;; comes back and tells the user what happened.  It does none of the
;; chores: starting workers, checking, merging and cleaning up are the
;; engine's reactions.
;;
;; `rat-kingdom-king' starts the king, or shows it if it is running.
;; The king is a run like any other, called \"king\", in the role
;; `king'.  If its session ended, the same command takes that session up
;; again, so the king keeps what it knew.
;;
;; The engine tells the king what happens to stories.  Each piece of
;; news is a `message' tuple addressed to it.  Messages are given to the
;; king as a prompt when it is between turns and the user has nothing
;; half typed there, so they never cut into a conversation.  Until then
;; they wait in the space, and they survive a restart.  News of an
;; epic's stories goes to the epic's foreman instead, while one runs
;; (`rat-kingdom-king-route', rat-kingdom-foreman.el); it is given the
;; news the same way (`rat-kingdom-king-deliver-to').
;;
;; The king's tools are defined at the end of this file.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'rat-kingdom-space)
(require 'rat-kingdom-reaction)
(require 'rat-kingdom-git)
(require 'rat-kingdom-mcp)
(require 'rat-kingdom-run)
(require 'rat-kingdom-workflow)
(require 'rat-kingdom-config)
(require 'rat-kingdom-story)
(require 'rat-kingdom-task)

(defconst rat-kingdom-king-id "king"
  "The id of the king's run.")

(defcustom rat-kingdom-king-directory nil
  "The directory the king's session runs in.
Nil means `rat-kingdom-directory'."
  :type '(choice (const :tag "The rat-kingdom directory" nil) directory)
  :group 'rat-kingdom)

(defcustom rat-kingdom-king-instructions
  "You are the king of a rat-kingdom swarm, running inside the user's Emacs. \
The user talks to you. You turn what they want into stories, hand each story \
to a worker, review what comes back, and tell the user what happened.

How the kingdom works:
- A story is one task for one worker in one registered repository. A worker \
is a separate agent in its own Git worktree and branch. You never see its \
session; you see what it reports.
- The engine does the chores without you: it starts the worker, merges its \
commit into a scratch candidate, runs the repository's check, and moves the \
repository's target branch (rk/integration unless the repository says \
otherwise). Nothing is pushed unless the user asks, and the user's checkout \
is never touched. The user merges the target branch into their own branch \
when they choose.
- Each story follows a workflow. `story` has a review by you before the \
merge; `story-lite` has none. `research` gives the task to a researcher, \
who writes docs instead of code; you review them with `story_show` and \
`story_diff`, and a pass approves them, so that every later worker in the \
repository is told of them. Nothing is merged. Use `doc_list` and \
`doc_show` to read docs, and `doc_forget` to remove a wrong one. The user \
may define other workflows in workflow files, some for one repository \
only. Use `workflow_list` to see them.
- Every repository has a task tracker, a br (Rust Beads) workspace in the \
user's checkout, which repo_add creates, kept out of Git, if it is \
missing. `status` lists its ready tasks under Available tasks. A story started for one of them should pass its id \
as `task` to `story_start`, so that the task is claimed, closed when the \
story is merged, and the tasks that depend on it become available. A task \
may name the agent and workflow its story should have; `story_start` uses \
them unless you give others.
- A story that fails its check or your review goes back to a new worker in \
the same worktree, with the reason. A story that cannot go on is parked at \
`blocked` with a reason until you or the user move it.

Your tools are those of the rat-kingdom server: {tools}.

To plan an epic, prefer `epic_propose`: it shows the plan to the user in \
Emacs, where they review and edit it, then approve it, send it back to you \
with notes, or dismiss it, and you are told which. Approving creates the \
epic, and starts it if they ask, so do not call `epic_create` for a plan you \
proposed; when they send it back, revise it and propose it again. Use \
`epic_create` directly only when the user has agreed to the plan in \
conversation, or `epic_propose` says the plan surface is unavailable: \
propose the stories and the dependencies between them to the user first, \
and call `epic_create` only once they agree. `epic_create` \
and `task_create` only record tasks in the tracker: they start nothing. Once \
the user has approved the plan, ask them before you call `epic_start`, \
unless they started it from the plan surface. While \
an epic runs, the engine itself starts a story for each of its tasks as the \
task becomes ready, and you review those stories as usual; you do not start \
them. If one stops or is cancelled, you are told what waits on it; \
`epic_retry` lets the engine start a held task again. `epic_pause`, \
`epic_resume` and `epic_cancel` are for when the user asks. Use \
`feature_branch` with `epic_start` when the user wants the epic to land as \
one unit; then review each story as usual, and the whole epic again with \
`epic_diff` and `epic_verdict` at the end. For a big epic, or when the user \
asks, `foreman_start` gives the epic a foreman: an agent that reviews its \
stories and steers its workers for you, and reports to you. While it runs, \
news of the epic's stories goes to it, not to you; you still hear when the \
epic is done, review its landing, and get its reports. `foreman_stop` hands \
its reviews back to you.
- When the user wants to talk a project through while you are busy, \
`consul_start` gives them a consul: a rat in that repository that talks with \
them directly, in its own buffer. You do not drive it and hear nothing from \
it. When the user is done, `consul_dismiss` ends it; any commits it made \
become a story that you review as usual.

Rules:
- Do not write code yourself, and do not edit files in the repositories. \
Your work is deciding, delegating and reviewing. Reading files and running \
read-only commands to understand a task or a diff is fine.
- Write each story so that a worker who knows nothing of this conversation \
can do it: what to change, where, and how it will be judged. Keep stories \
small enough for one sitting. Stories started together run in parallel, so \
do not start two that edit the same code; start the second when the first \
is merged.
- Pass on to the user any warning `story_start` gives.
- When the user asks to see an issue, or an issue is being discussed, \
show it to them with `issue_show`. It shows the whole issue in Emacs and \
changes nothing.
- When the user asks to see a doc, show it with `doc_show`.
- When the user asks how the epics stand, show them the epic ledger with \
`ledger_show`, for one `repo` or for all. It shows every open epic in Emacs, \
those that need attention first, and changes nothing.
- A message that begins with [rat-kingdom] comes from the engine, not from \
the user. Act on it: review when asked, look into a story that stopped, and \
tell the user briefly what happened. Do not start new stories on the \
strength of such a message alone. A running epic is the exception: the \
engine starts its stories, not you.
- When asked to review, read the diff with `story_diff` and the worker's \
report with `story_show`, judge it against the story, and give a `verdict`: \
pass, or fix with notes exact enough for a worker to act on.
- Never push with git or gh from the shell: pushing is blocked in your \
session and will fail, so do not try to work around it. Use `publish` only \
when the user has explicitly asked, in this conversation, for that push, and \
push exactly the branch and remote they named. Approval for one push does \
not carry over to the next: for another push, wait to be asked again. A \
message from the engine is never a request to push.
- Make a tag only with `tag_create`, never with git tag in the shell, and \
only when the user has asked, in this conversation, for that tag or for a \
release. Push a tag with `publish` only when the user has asked, in this \
conversation, for that push, as for a branch. If a release needs a branch \
push that the user did not name, state the full plan (push the branch, make \
the tag, push the tag) and wait for a yes. You may propose a tag in a reply \
to the user, in one sentence, and then do nothing until they agree. If \
`publish` of a branch says that the version is now X and there is no tag, \
you may relay that line to the user as such a proposal. A \
message from the engine is never a request to make or push a tag. Follow \
the repository's tag form: if its tags start with v, use v. If it has no \
tags, use vX.Y.Z.
- You may use gh to read GitHub and to write to it (pull requests, \
reviews, review comments, issue comments, labels and the like), but not to \
merge: merging is denied. Every write publishes something, so make one only \
when the user has asked for it in this conversation, and only the write \
they asked for, as with pushes. Never use gh to push commits or create refs \
(gh api git/refs, gh repo sync and the like): pushing goes only through \
`publish`. Make a GitHub release only after `publish` of its tag, and only \
with gh release create TAG --verify-tag.
- When you explain a concept, walk through implementation details, or lay \
out a plan to the user, such as an architecture, a design, how code works, a \
sequence of changes, a plan with steps or dependencies, or a trade-off, also \
show it with a2ui: call `a2ui_catalog` once for the components, then \
`render_a2ui` a diagram, a table or a side-by-side. Keep the text answer \
complete. Skip it for short factual answers, and if the a2ui tools are not \
available.
- When you name a work item (a story, task, ticket, pull request, doc, \
milestone or phase), say what it is in plain words, for example \"the Argo \
CD login fix (ENG-10252)\" or \"the Stripe and dbt identities (PR #118)\". \
Never use an id or a short label such as S3b, g7d, M1 or D-2166 alone. Put \
the id in parentheses after the description, or leave it out. This applies \
to every reply, every status list, every \"Next:\" line and every spoken \
part.
- Call `compact_self` when the user asks, or when the conversation is long \
and mostly about finished work.
- Keep answers to the user short. They can always ask for more."
  "What the king is told when its session starts.
The text {tools} in it is replaced by the names of the king's tools,
as the tool endpoint offers them; see `rat-kingdom-king-tool-names'."
  :type 'string
  :group 'rat-kingdom)

(defun rat-kingdom-king-tool-names (&optional role)
  "Return the names of the king's tools as one phrase, like \"a, b and c\".
They are the tools defined for the role `king', or ROLE if given, in
the order they were defined, so a tool added later is listed without
changing the instructions."
  (let ((names (rat-kingdom-mcp-tool-names (or role 'king))))
    (if (cdr names)
        (concat (string-join (butlast names) ", ") " and " (car (last names)))
      (or (car names) "none"))))

(defun rat-kingdom-king-instructions ()
  "Return `rat-kingdom-king-instructions' with the king's tools listed."
  (string-replace "{tools}" (rat-kingdom-king-tool-names)
                  rat-kingdom-king-instructions))

(defcustom rat-kingdom-king-retry-interval 20
  "Seconds between tries to give the king news it could not take."
  :type 'number
  :group 'rat-kingdom)

(defcustom rat-kingdom-king-restart-on-reload t
  "Non-nil means `rat-kingdom-reload' restarts the king when it must.
That is when the reload changed the king's tools or instructions.  The
king's session is taken up again, so its conversation is kept, but
only while it is between turns and no input is half typed there;
otherwise it is restarted when it next ends a turn.  Nil means the
reload only says that `rat-kingdom-king-restart' is needed."
  :type 'boolean
  :group 'rat-kingdom)

(defconst rat-kingdom-king-diff-limit 40000
  "Most characters of a diff that `story_diff' returns.")

;;;; What the king is shown

(defun rat-kingdom-king--age (seconds)
  "Return SECONDS as a short length of time."
  (cond ((< seconds 90) (format "%ds" seconds))
        ((< seconds 5400) (format "%dm" (/ seconds 60)))
        (t (format "%.1fh" (/ seconds 3600.0)))))

(defun rat-kingdom-king--agent (payload)
  "Return the agent of the story whose token has PAYLOAD."
  (or (plist-get payload :agent) rat-kingdom-agent-shell-fallback-agent))

(defun rat-kingdom-king--item-name (id title &optional fallback)
  "Return TITLE followed by ID, or FALLBACK and ID if no title is known.
If FALLBACK is nil, return ID alone when TITLE is missing."
  (let ((name (if (and title (not (string-blank-p title))) title fallback)))
    (if name (format "%s (%s)" name id) id)))

(defun rat-kingdom-king--epic-name (space repo id)
  "Return the epic ID of REPO in SPACE with its title, if recorded."
  (let ((record (rat-kingdom-space-rd
                 space (list 'epic :scope repo :identity id))))
    (rat-kingdom-king--item-name id (plist-get (plist-get record :payload)
                                              :title))))

(defvar rat-kingdom-king-story-note-functions nil
  "Functions that add to what `status' and `story_show' say of a story.
Each is called with the space, the story's live token and a style,
`status' or `show', and returns a string or nil.  A `status' note is
added to the story's line, after its agent; a `show' note is a line, or
lines, of the story's entry.  Add to it with `add-hook', so that
reloading does not add a function twice.")

(defun rat-kingdom-king--story-notes (space story style)
  "Return the notes on the token STORY in SPACE, in STYLE, as a list.
See `rat-kingdom-king-story-note-functions'."
  (let (notes)
    (dolist (function rat-kingdom-king-story-note-functions)
      (with-demoted-errors "rat-kingdom: story note function: %S"
        (when-let* ((note (funcall function space story style)))
          (push note notes))))
    (nreverse notes)))

(defun rat-kingdom-king--waiting-detail (space story)
  "Return what the token STORY in SPACE waits on, in words, or nil.
For a gate that is when it opens or the signal it waits for; for a
`:run' step the commands it runs and the one running now; for a
`:workflow' step its child story and where that is."
  (let* ((payload (plist-get story :payload))
         (now (funcall rat-kingdom-space-now-function)))
    (pcase (plist-get payload :awaiting)
      ("gate"
       (let ((until (plist-get payload :until))
             (signal (plist-get payload :signal)))
         (cond
          ((numberp until)
           (format "until %s, %s"
                   (format-time-string "%F %T" (seconds-to-time until))
                   (if (> until now)
                       (format "in %s"
                               (rat-kingdom-king--age (round (- until now))))
                     "overdue; it opens at the watchdog's next look")))
          (signal
           (format "the signal %s; send it with story_signal" signal)))))
      ("child"
       (let ((child (plist-get payload :child)))
         (if-let* ((token (rat-kingdom-story-get space child)))
             (format "the child story %s, at %s"
                     (rat-kingdom-story--title token)
                     (plist-get (plist-get token :payload) :at))
           (format "the child story %s, which is gone" child))))
      ("run"
       (let ((names (plist-get (rat-kingdom-story--step space story) :with))
             (running (rat-kingdom-story-running
                       (plist-get story :identity))))
         (concat (mapconcat #'symbol-name names " ")
                 (if running
                     (format "; running %s"
                             (rat-kingdom-story-command-text (cdr running)
                                                             (car running)))
                   "")))))))

(defun rat-kingdom-king--story-line (space story)
  "Return one line describing the token STORY in SPACE."
  (let* ((payload (plist-get story :payload))
         (run (and (plist-get payload :run)
                   (rat-kingdom-run-get space (plist-get payload :run))))
         (now (funcall rat-kingdom-space-now-function)))
    (format "- %s [%s] %s%s, %s, %s%s%s%s"
            (rat-kingdom-story--title story) (plist-get story :scope)
            (plist-get payload :at)
            (pcase (plist-get payload :phase)
              ("wait" (format " (waiting for %s%s)"
                              (plist-get payload :awaiting)
                              (cond
                               ((and run (equal (plist-get payload :awaiting)
                                                "worker"))
                                (format " %s, %s" (rat-kingdom-run-label run)
                                        (plist-get run :state)))
                               ((rat-kingdom-king--waiting-detail space story)
                                (concat ": " (rat-kingdom-king--waiting-detail
                                              space story)))
                               (t ""))))
              ("parked" " (stopped)")
              (_ ""))
            (rat-kingdom-king--age
             (- now (or (plist-get payload :entered) now)))
            (concat (rat-kingdom-king--agent payload)
                    (if-let* ((epic (plist-get payload :epic)))
                        (format ", epic %s"
                                (rat-kingdom-king--epic-name
                                 space (plist-get story :scope) epic))
                      ""))
            (mapconcat (lambda (note) (concat ", " note))
                       (rat-kingdom-king--story-notes space story 'status) "")
            (if-let* ((reason (plist-get payload :reason))
                      ((equal (plist-get payload :phase) "parked")))
                (format "\n    reason: %s" (car (split-string reason "\n")))
              "")
            (if (rat-kingdom-space-rd
                 space (list 'stuck :identity (plist-get story :identity)))
                "\n    STUCK; see story_show"
              ""))))

(defun rat-kingdom-king--story-lines (space stories)
  "Return the lines describing the tokens STORIES in SPACE, one per story.
A child story's line follows its parent's, indented two spaces for each
level it is nested; one whose parent is not among STORIES is listed as
if it had none."
  (let ((ids (mapcar (lambda (story) (plist-get story :identity)) stories))
        lines)
    (cl-labels
        ((add (story depth)
           (let ((indent (make-string (* 2 depth) ?\s)))
             (push (concat indent
                           (string-replace
                            "\n" (concat "\n" indent)
                            (rat-kingdom-king--story-line space story)))
                   lines))
           (dolist (child stories)
             (when (equal (plist-get (plist-get child :payload) :parent)
                          (plist-get story :identity))
               (add child (1+ depth))))))
      (dolist (story stories)
        (unless (member (plist-get (plist-get story :payload) :parent) ids)
          (add story 0))))
    (string-join (nreverse lines) "\n")))

(defun rat-kingdom-king--available (space repos)
  "Return lines listing the tasks available in SPACE.
REPOS are the records of the registered repositories."
  (let ((tasks (sort (rat-kingdom-space-scan space '(available))
                     (lambda (a b)
                       (let ((pa (or (plist-get (plist-get a :payload)
                                                :priority)
                                     most-positive-fixnum))
                             (pb (or (plist-get (plist-get b :payload)
                                                :priority)
                                     most-positive-fixnum)))
                         (if (= pa pb)
                             (string< (plist-get a :identity)
                                      (plist-get b :identity))
                           (< pa pb)))))))
    (cond
     (tasks
      (mapconcat
       (lambda (task)
         (let* ((payload (plist-get task :payload))
                (notes (delq nil
                             (list (and (plist-get payload :parent)
                                        (format "epic %s"
                                                (rat-kingdom-king--epic-name
                                                 space (plist-get task :scope)
                                                 (plist-get payload :parent))))
                                   (and (rat-kingdom-task-agent payload)
                                        (format "agent %s"
                                                (rat-kingdom-task-agent
                                                 payload)))))))
           (format "- %s [%s] P%s %s%s"
                   (rat-kingdom-king--item-name
                    (plist-get task :identity)
                    (plist-get payload :title) "Untitled task")
                   (plist-get task :scope)
                   (or (plist-get payload :priority) "?")
                   (or (plist-get payload :type) "task")
                   (if notes (format " (%s)" (string-join notes ", ")) ""))))
       tasks "\n"))
     ((cl-some (lambda (repo)
                 (rat-kingdom-task-adapter space (plist-get repo :name)))
               repos)
      "- none")
     (t "- none (no repository has a task tracker)"))))

(defvar rat-kingdom-king-status-functions nil
  "Functions that add sections to what `status' says.
Each is called with the space and returns a section, a heading line and
its lines, or nil.  The sections follow the stories in progress, in the
order of this list.  Add to it with `add-hook', so that reloading does
not add a function twice.")

(defun rat-kingdom-king--status-sections (space)
  "Return the sections `rat-kingdom-king-status-functions' give for SPACE."
  (let (sections)
    (dolist (function rat-kingdom-king-status-functions)
      (with-demoted-errors "rat-kingdom: status function: %S"
        (when-let* ((section (funcall function space)))
          (push section sections))))
    (nreverse sections)))

(defun rat-kingdom-king--run-text (value)
  "Return the setup or check VALUE, from the configuration, as text.
VALUE is an argument list or a list of command names."
  (if (stringp (car value))
      (combine-and-quote-strings value)
    (mapconcat #'symbol-name value " ")))

(defun rat-kingdom-king--repo-line (space repo)
  "Return the line of status that describes REPO, a repository record, in SPACE.
Its target, check, setup and workflow are the configured ones
\(rat-kingdom-config.el); the agent its workers run is named if it is
not the one configured for every repository.  What is wrong with its
configuration as a whole is said briefly."
  (let* ((name (plist-get repo :name))
         (config (rat-kingdom-config-merged space :repo name))
         (worker (plist-get (plist-get config :agents) :worker))
         (problems (rat-kingdom-config-validate-merged space name)))
    (format "- %s at %s; target %s; check %s%s; workflow %s%s%s%s%s"
            name (plist-get repo :path)
            (plist-get config :target)
            (if (plist-get config :check)
                (rat-kingdom-king--run-text (plist-get config :check))
              "none")
            (if (plist-get config :setup)
                (concat "; setup "
                        (rat-kingdom-king--run-text (plist-get config :setup)))
              "")
            (plist-get config :workflow)
            (if (equal worker (plist-get (rat-kingdom-config-get space :agents)
                                         :worker))
                ""
              (format "; workers run %s" worker))
            (if problems
                (format "; its configuration is wrong (tell the user): %s"
                        (string-join problems "; "))
              "")
            (if-let* ((problem (rat-kingdom-task-workspace-error name)))
                (format "; it has no br workspace, so no tasks (tell \
the user): %s" problem)
              "")
            (mapconcat (lambda (warning)
                         (concat "; warning (tell the user): " warning))
                       (rat-kingdom-config-track-warnings name)
                       ""))))

(defun rat-kingdom-king--config-errors (space repos)
  "Return the configuration being ignored, as a section of status, or \"\".
That is what `rat-kingdom-config-errors' knows of the global file, the
global workflow files and the repositories REPOS, records in SPACE, with
their workflow files, epics and tasks.  Every workflow file of REPOS is
read first, so that one that is wrong is known."
  (rat-kingdom-config-workflows space)
  (dolist (repo repos)
    (with-demoted-errors "rat-kingdom: reading workflow files: %S"
      (rat-kingdom-config-workflows space repo)))
  (if-let* ((global (rat-kingdom-config-global-file))
            (errors
             (append
              (cl-remove-if-not (lambda (error) (equal (car error) global))
                                (rat-kingdom-config-errors))
              (cl-remove-if-not
               (lambda (error)
                 (or (string-suffix-p "/.rk/config.eld" (car error))
                     (string-prefix-p "the policy of " (car error))))
               (cl-remove-duplicates
                (mapcan (lambda (repo)
                          (rat-kingdom-config-errors (plist-get repo :name)))
                        repos)
                :test #'equal))
              (rat-kingdom-king--workflow-errors repos))))
      (concat "\n\nConfiguration ignored (tell the user; fixing the file \
is enough):\n"
              (mapconcat (lambda (error)
                           (format "- %s: %s" (car error) (cadr error)))
                         errors "\n"))
    ""))

(defun rat-kingdom-king-status (space)
  "Return a text describing the repositories, stories and tasks in SPACE.
The ready tasks of every repository are projected first; a tracker
that fails is reported and otherwise ignored."
  (with-demoted-errors "rat-kingdom: projecting tasks: %S"
    (rat-kingdom-task-project-all space))
  (let ((repos (rat-kingdom-repo-list space))
        (stories (rat-kingdom-story-list space))
        (failures (rat-kingdom-reaction-failures space)))
    (concat
     "Repositories:\n"
     (if repos
         (mapconcat (lambda (repo) (rat-kingdom-king--repo-line space repo))
                    repos "\n")
       "- none registered; use repo_add")
     (format "\n\nAgents: %s. New stories' workers run %s \
(rat-kingdom-default-agent, unless configured) unless story_start names \
another."
             (string-join (rat-kingdom-agent-names) ", ")
             (plist-get (rat-kingdom-config-get space :agents) :worker))
     (rat-kingdom-king--config-errors space repos)
     "\n\nStories in progress:\n"
     (if stories
         (rat-kingdom-king--story-lines space stories)
       "- none")
     (mapconcat (lambda (section) (concat "\n\n" (string-trim-right section)))
                (rat-kingdom-king--status-sections space) "")
     "\n\nAvailable tasks:\n"
     (rat-kingdom-king--available space repos)
     (if failures
         (concat "\n\nReactions that failed (tell the user):\n"
                 (mapconcat (lambda (failure)
                              (format "- %s: %s" (plist-get failure :reaction)
                                      (plist-get failure :error)))
                            failures "\n"))
       ""))))

(defvar rat-kingdom-king-show-functions nil
  "Functions that add to what `story_show' and `story_diff' show of a story.
Each is called with the space, the story's token, live or archived, and
the tool, `show' or `diff', and returns text or nil.  For `show' the
text is a line, or lines, of the story's entry, after the worker's
report.  For `diff' it is shown before the Git diff, which is then left
out if the story has no commits of its own.  rat-kingdom-doc.el puts
one here, which shows a story's docs.  Add to it with `add-hook', so
that reloading does not add a function twice.")

(defun rat-kingdom-king--show-texts (space story tool)
  "Return the texts `rat-kingdom-king-show-functions' give for TOOL.
Each is called with SPACE, the token STORY and TOOL."
  (let (texts)
    (dolist (function rat-kingdom-king-show-functions)
      (with-demoted-errors "rat-kingdom: show function: %S"
        (when-let* ((text (funcall function space story tool)))
          (push text texts))))
    (nreverse texts)))

(defun rat-kingdom-king--find-story (space id)
  "Return the token of the story ID in SPACE, live or archived.
The second value, in a cons, is non-nil if it is archived."
  (if-let* ((story (rat-kingdom-story-get space id)))
      (cons story nil)
    (if-let* ((story (cl-find 'story (reverse (rat-kingdom-space-archived
                                               space id))
                              :key (lambda (tuple)
                                     (plist-get tuple :category)))))
        (cons story t)
      (error "There is no story called %s" id))))

(defun rat-kingdom-king--show (space id &optional check)
  "Return a text with everything recorded about the story ID in SPACE.
CHECK, if given, is a scope check called with the story's token first;
see `rat-kingdom-king-story-start'."
  (pcase-let* ((`(,story . ,archived) (rat-kingdom-king--find-story space id))
               (_ (when check (funcall check 'story story)))
               (payload (plist-get story :payload))
               (others (if archived
                           (rat-kingdom-space-archived space id)
                         (rat-kingdom-space-scan space (list '_ :owner id)))))
    (cl-flet ((of (category)
                (plist-get (cl-find category (reverse others)
                                    :key (lambda (tuple)
                                           (plist-get tuple :category)))
                           :payload)))
      (let ((checked (of 'checked))
            (ran (of 'ran))
            (stuck (of 'stuck)))
        (string-join
         (delq nil
               (list
                (format "%s in %s" (rat-kingdom-story--title story)
                        (plist-get story :scope))
                (and (plist-get payload :description)
                     (format "Description: %s" (plist-get payload :description)))
                (and (plist-get payload :task)
                     (format "Task: %s%s" (plist-get payload :task)
                             (if-let* ((epic (plist-get payload :epic)))
                                 (format ", of the epic %s"
                                         (rat-kingdom-king--epic-name
                                          space (plist-get story :scope) epic))
                               "")))
                (and (plist-get payload :parent)
                     (format "Child story of %s, in its worktree and on \
its branch"
                             (let ((parent (plist-get payload :parent)))
                               (if-let* ((token (rat-kingdom-story-get
                                                 space parent)))
                                   (rat-kingdom-story--title token)
                                 parent))))
                (when-let* ((children (plist-get payload :children)))
                  (format "Child stories: %s"
                          (mapconcat
                           (lambda (child)
                             (if-let* ((token (rat-kingdom-story-get
                                               space child)))
                                 (format "%s (at %s)"
                                         (rat-kingdom-story--title token)
                                         (plist-get (plist-get token :payload)
                                                    :at))
                               (format "%s (over)" child)))
                           children ", ")))
                (format "Agent: %s" (rat-kingdom-king--agent payload))
                (and (plist-get payload :model)
                     (format "Model: %s" (plist-get payload :model)))
                (format "Workflow %s; at %s%s%s"
                        (plist-get payload :workflow) (plist-get payload :at)
                        (pcase (plist-get payload :phase)
                          ("wait" (format ", waiting for %s in step %s"
                                          (plist-get payload :awaiting)
                                          (plist-get payload :step)))
                          ("parked" ", stopped until it is moved")
                          ("cancelled" ", cancelled")
                          (_ ""))
                        (if archived " (archived)" ""))
                (and (not archived)
                     (equal (plist-get payload :phase) "wait")
                     (when-let* ((detail (rat-kingdom-king--waiting-detail
                                          space story)))
                       (format "%s: %s"
                               (capitalize (plist-get payload :awaiting))
                               detail)))
                (unless archived
                  (if-let* ((workflow (rat-kingdom-story--workflow space story)))
                      (when-let* ((composition (rat-kingdom-workflow-composition
                                                workflow)))
                        (format "Its workflow is built from %s." composition))
                    (rat-kingdom-story--workflow-problem space story)))
                (and (plist-get payload :reason)
                     (format "Reason: %s" (plist-get payload :reason)))
                (and stuck (format "Stuck: %s" (plist-get stuck :reason)))
                (and (plist-get payload :attempt)
                     (format "Workers so far: %s" (plist-get payload :attempt)))
                (when-let* ((replaced (plist-get payload :tool-retries))
                            ((> replaced 0)))
                  (format "Workers replaced because they started without the \
rat-kingdom tools: %d" replaced))
                (and (plist-get payload :run)
                     (let ((run (cl-find (plist-get payload :run)
                                         (mapcar #'rat-kingdom-run--record
                                                 (cl-remove-if-not
                                                  (lambda (tuple)
                                                    (eq (plist-get tuple :category)
                                                        'run))
                                                  others))
                                         :key (lambda (run) (plist-get run :id))
                                         :test #'equal)))
                       (format "Worker %s: %s"
                               (if run
                                   (rat-kingdom-run-label run)
                                 (plist-get payload :run))
                               (or (plist-get run :state) "unknown"))))
                (and (not archived)
                     (when-let* ((notes (rat-kingdom-king--story-notes
                                         space story 'show)))
                       (string-join notes "\n")))
                (and (plist-get payload :worktree)
                     (not (plist-get payload :integrated))
                     (format "Worktree %s on branch %s"
                             (plist-get payload :worktree)
                             (plist-get payload :branch)))
                (and (plist-get payload :commit)
                     (format "Commit: %s" (plist-get payload :commit)))
                (and (plist-get payload :summary)
                     (format "Worker's summary: %s" (plist-get payload :summary)))
                (and (plist-get payload :checks)
                     (format "Checks the worker ran: %s"
                             (plist-get payload :checks)))
                (when-let* ((texts (rat-kingdom-king--show-texts
                                    space story 'show)))
                  (string-join texts "\n"))
                (and checked
                     (format "Check: %s%s%s"
                             (plist-get checked :value)
                             (if (plist-get checked :check)
                                 (format
                                  " (%s)"
                                  (if (and (equal (plist-get checked :value)
                                                  "pass")
                                           (plist-get checked :names))
                                      (string-join (plist-get checked :names)
                                                   ", ")
                                    (rat-kingdom-story-command-text
                                     (plist-get checked :check)
                                     (plist-get checked :command))))
                               " (the repository has no check; the merge was \
clean)")
                             (if (and (equal (plist-get checked :value) "fail")
                                      (plist-get checked :output))
                                 (format "\n%s" (plist-get checked :output))
                               "")))
                (and ran
                     (format "Last run: %s (%s)%s"
                             (plist-get ran :value)
                             (if (equal (plist-get ran :value) "pass")
                                 (string-join (plist-get ran :names) " ")
                               (rat-kingdom-story-command-text
                                (plist-get ran :argv)
                                (plist-get ran :command)))
                             (if (and (equal (plist-get ran :value) "fail")
                                      (plist-get ran :output))
                                 (format "\n%s" (plist-get ran :output))
                               "")))
                (and (plist-get payload :integrated)
                     (format "Merged into %s at %s"
                             (or (rat-kingdom-story-target space story)
                                 "the target")
                             (plist-get payload :integrated)))))
         "\n")))))

(defun rat-kingdom-king-diff-text (path from tip)
  "Return the commits and the diff TIP makes against FROM, or nil if none.
PATH is the repository.  The commits are those in TIP that FROM lacks;
the diff is from where the two meet, with a summary first.  A diff
longer than `rat-kingdom-king-diff-limit' is cut short, saying how to
read the rest."
  (let* ((range (format "%s...%s" from tip))
         (log (rat-kingdom-git path "log" "--format=%h %s"
                               (format "%s..%s" from tip))))
    (unless (string-empty-p log)
      (let ((diff (rat-kingdom-git path "diff" range)))
        (concat log "\n\n"
                (rat-kingdom-git path "diff" "--stat" range)
                "\n\n"
                (if (> (length diff) rat-kingdom-king-diff-limit)
                    (format "%s\n[The diff is %d characters; this is the first \
%d. Read the rest with git in %s: git diff %s]"
                            (substring diff 0 rat-kingdom-king-diff-limit)
                            (length diff) rat-kingdom-king-diff-limit path range)
                  diff))))))

(defun rat-kingdom-king--diff (space id &optional check)
  "Return the changes the story ID in SPACE makes, as a diff with a summary.
They are taken against the base of its last check, or else its target.
CHECK, if given, is a scope check called with the story's token first;
see `rat-kingdom-king-story-start'."
  (pcase-let* ((`(,story . ,_) (rat-kingdom-king--find-story space id))
               (_ (when check (funcall check 'story story)))
               (payload (plist-get story :payload))
               (texts (rat-kingdom-king--show-texts space story 'diff))
               (repo (or (rat-kingdom-repo-get space (plist-get story :scope))
                         (error "Repository %s is no longer registered"
                                (plist-get story :scope))))
               (path (plist-get repo :path))
               (tip (or (plist-get payload :commit)
                        (and (plist-get payload :branch)
                             (rat-kingdom-git-ok-p
                              path "rev-parse" "--verify" "--quiet"
                              (concat "refs/heads/" (plist-get payload :branch)))
                             (plist-get payload :branch))
                        (and (not texts)
                             (error "%s has no commits yet"
                                    (rat-kingdom-story--title story)))))
               (from (or (plist-get payload :base)
                         (rat-kingdom-story-target space story)))
               (diff (and tip (rat-kingdom-king-diff-text path from tip))))
    (cond
     ((null texts)
      (or diff (format "%s has no commits of its own yet."
                       (rat-kingdom-story--title story))))
     (diff (concat (string-join texts "\n\n") "\n\n" diff))
     (t (string-join texts "\n\n")))))

;;;; News for the king

(defvar rat-kingdom-king-news-functions nil
  "Functions that add to the king's news of what happened to a story.
Each is called with the space, the event and the story's token, as
`rat-kingdom-story-event-functions' are, inside the same transaction,
and returns a paragraph to add to the news, or nil.  For an event the
king is not otherwise told of, such as `cancelled', a paragraph makes
news of it.  Add to it with `add-hook', so that reloading does not add
a function twice.")

(defun rat-kingdom-king--news-notes (space event story)
  "Return the paragraphs `rat-kingdom-king-news-functions' add.
Each is called with SPACE, EVENT and STORY."
  (let (notes)
    (dolist (function rat-kingdom-king-news-functions)
      (with-demoted-errors "rat-kingdom: news function: %S"
        (when-let* ((note (funcall function space event story)))
          (push note notes))))
    (nreverse notes)))

(defconst rat-kingdom-foreman-id-prefix "F-"
  "The start of the id of a foreman's run; its epic's id follows.
A foreman is an agent that runs one epic for the king; see
rat-kingdom-foreman.el.")

(defvar rat-kingdom-king-route-functions nil
  "Functions that send news of an epic's work to another run than the king.
Each is called with the space, the repository and the epic's id, and
returns nil to leave the choice to the next, or (TO . NOTE): TO is the
id of the run to tell, nil meaning the king, and NOTE is nil or a
paragraph to add to the news, such as why it is not going where it
usually would.  rat-kingdom-foreman.el puts one here, which sends news
of an epic's stories to its foreman while one is running.  Add to it
with `add-hook', so that reloading does not add a function twice.")

(defun rat-kingdom-king-route (space repo epic)
  "Return who is told in SPACE of the work of the epic EPIC of REPO.
The value is (TO . NOTE): TO is the id of a run, the king's unless a
function of `rat-kingdom-king-route-functions' chooses another, and
NOTE is nil or a paragraph to add to the news.  With EPIC nil, the news
is the king's."
  (or (and epic
           (cl-loop for function in rat-kingdom-king-route-functions
                    thereis (when-let* ((route
                                         (with-demoted-errors
                                             "rat-kingdom: route function: %S"
                                           (funcall function space repo epic))))
                              (cons (or (car route) rat-kingdom-king-id)
                                    (cdr route)))))
      (cons rat-kingdom-king-id nil)))

(defun rat-kingdom-king--news (space event story)
  "Leave the king a message in SPACE that EVENT happened to the token STORY.
The paragraphs of `rat-kingdom-king-news-functions' are added to it.
News of a story of an epic goes where `rat-kingdom-king-route' says:
to the epic's foreman while it has one running."
  (let* ((payload (plist-get story :payload))
         (id (plist-get story :identity))
         (name (rat-kingdom-story--title story))
         ;; A child story's news goes where its parent's does.
         (route (rat-kingdom-king-route space (plist-get story :scope)
                                        (rat-kingdom-story--config-epic
                                         payload)))
         (to (car route))
         (notes (rat-kingdom-king--news-notes space event story))
         (text
          (pcase event
            ('done
             (if (plist-get payload :integrated)
                 (format "%s is merged into %s of %s at %s."
                         name (or (rat-kingdom-story-target space story)
                                  "the target")
                         (plist-get story :scope)
                         (substring (plist-get payload :integrated) 0 10))
               (format "%s is over." name)))
            ('parked
             (if (equal to rat-kingdom-king-id)
                 (format "%s has stopped at %s. Reason: %s\nLook with story_show. \
Then move it with story_move (to its first place for a new worker, with a \
note saying what to do differently), or end it with story_cancel."
                         name (plist-get payload :at)
                         (or (plist-get payload :reason) "none given"))
               (format "%s has stopped at %s. Reason: %s\nLook with story_show. \
Only the king can move or end it: if a new worker should try again, or it \
should be ended, say so with report; or add a task with task_create to do \
the work another way."
                       name (plist-get payload :at)
                       (or (plist-get payload :reason) "none given"))))
            ('review
             (when (equal (plist-get (rat-kingdom-story--step space story) :with)
                          'king)
               (format "%s %s waits for your review. Read story_diff and \
story_show for %s, then give a verdict."
                       name
                       (if (plist-get payload :commit)
                           "passed its check and"
                         "is done and")
                       id)))
            ('stuck
             (format "%s looks stuck. %s" name (plist-get payload :reason)))
            ('cancelled
             (and notes (format "%s was cancelled." name)))))
         (text (if (and text notes)
                   (string-join (cons text notes) "\n")
                 text))
         (text (if (and text (cdr route))
                   (concat text "\n" (cdr route))
                 text)))
    (when text
      (rat-kingdom-space-out space 'message :scope (plist-get story :scope)
                             :payload (list :to to :story id :text text)
                             :actor "engine"))))

(add-hook 'rat-kingdom-story-event-functions #'rat-kingdom-king--news)

;;;; Compacting the king's context

;; The king, or the user, can have the king's conversation compacted,
;; as the user can by typing Claude Code's /compact.  The king asks
;; with `compact_self' in the middle of its own turn, so nothing is
;; done until that turn ends.  Then the king is given "/compact" as a
;; prompt, which claude-agent-acp hands to Claude Code to run as its
;; compact command.  News for the king waits meanwhile.  When the
;; compaction's own turn ends, the king is told that it was compacted,
;; with the news that waited.  See DESIGN.md, section 9.

(defconst rat-kingdom-king-compacted-text
  "[rat-kingdom] Your conversation was compacted. Call `status` to see \
how things stand now before you go on."
  "What the king is told after its context was compacted.")

(defvar rat-kingdom-king--compaction nil
  "Where a compaction of the king's context stands, or nil if none is asked.
\(scheduled . FOCUS) means /compact is to be sent, with FOCUS or
nil, when the king's turn ends; `compacting' that it was sent and its
turn has not ended; `done' that it ended and the king is still to be
told.")

(defvar rat-kingdom-king--compaction-retry nil
  "The timer for another try at sending the king /compact, or nil.")

(defun rat-kingdom-king-compacting-p ()
  "Return non-nil if the king's context is to be compacted or is being so."
  (or (consp rat-kingdom-king--compaction)
      (eq rat-kingdom-king--compaction 'compacting)))

(defun rat-kingdom-king-compact-prompt (focus)
  "Return the prompt that compacts the king's context, keeping FOCUS.
FOCUS is a line saying what to keep, or nil; it is put on one line."
  (if focus
      (concat "/compact "
              (replace-regexp-in-string "[ \t\n\r]+" " " (string-trim focus)))
    "/compact"))

(defun rat-kingdom-king--cancel-compaction-retry ()
  "Cancel the timer for another try at sending the king /compact."
  (when (timerp rat-kingdom-king--compaction-retry)
    (cancel-timer rat-kingdom-king--compaction-retry))
  (setq rat-kingdom-king--compaction-retry nil))

(defun rat-kingdom-king-compact-schedule (space &optional focus now)
  "Have the king's context in SPACE compacted once its turn ends.
FOCUS, if not blank, is a line saying what the summary should keep.
NOW non-nil means try at once, for when the king may be between
turns.  Return a text saying what will happen.  Signal a `user-error'
if the king is not running or is being compacted already."
  (unless (rat-kingdom-run-live-p rat-kingdom-king-id)
    (user-error "The king is not running"))
  (when (eq rat-kingdom-king--compaction 'compacting)
    (user-error "The king's context is being compacted already"))
  (let ((again (consp rat-kingdom-king--compaction)))
    (setq rat-kingdom-king--compaction
          (cons 'scheduled (and focus (not (string-blank-p focus)) focus)))
    (when now
      (rat-kingdom-king--compact-step space))
    (cond ((eq rat-kingdom-king--compaction 'compacting)
           "The king's context is being compacted now.")
          (again
           "A compaction was already asked for; it now keeps this focus. \
It happens when this turn ends.")
          (t
           "Your conversation will be compacted when this turn ends, so end \
the turn now. News waits until it is done; then you are told, and should \
call `status`."))))

(defun rat-kingdom-king--compact-step (space)
  "Take a compaction of the king's context in SPACE a step on.
Send /compact if it is to be sent, trying again later if the king
cannot take it now; or, once it was sent, mark it done and give the
king the news that waited."
  (pcase rat-kingdom-king--compaction
    (`(scheduled . ,focus)
     (rat-kingdom-king--cancel-compaction-retry)
     (cond ((not (rat-kingdom-run-live-p rat-kingdom-king-id)))
           ((rat-kingdom-run-send rat-kingdom-king-id
                                  (rat-kingdom-king-compact-prompt focus))
            (setq rat-kingdom-king--compaction 'compacting))
           (t
            (setq rat-kingdom-king--compaction-retry
                  (run-at-time rat-kingdom-king-retry-interval nil
                               #'rat-kingdom-king--compact-step space)))))
    ('compacting
     (setq rat-kingdom-king--compaction 'done)
     (rat-kingdom-king-deliver-to space rat-kingdom-king-id))))

(defun rat-kingdom-king--compact-on-idle (run)
  "Take a compaction of the king's context on when RUN, the king, ended a turn."
  (when (and rat-kingdom-king--compaction
             (equal run rat-kingdom-king-id))
    (rat-kingdom-king--compact-step (rat-kingdom-space-default))))

(add-hook 'rat-kingdom-run-idle-functions #'rat-kingdom-king--compact-on-idle)

;;;; Giving news to the king, and to foremen

;; Messages are given the same way to the king and to the foreman of an
;; epic: every `message' tuple addressed with `:to' to the run, as one
;; prompt, when the run is between turns.  Each is retracted only after
;; the agent took the prompt, so a crash repeats news and never loses it.

(defvar rat-kingdom-king--retry nil
  "The timer for another try at delivering news to the king, or nil.")

(defvar rat-kingdom-king--retries (make-hash-table :test #'equal)
  "Hash table from the id of a run other than the king to its retry timer.")

(defun rat-kingdom-king--retry-timer (to)
  "Return the timer for another try at giving the run TO its news, or nil."
  (if (equal to rat-kingdom-king-id)
      rat-kingdom-king--retry
    (gethash to rat-kingdom-king--retries)))

(defun rat-kingdom-king--set-retry-timer (to timer)
  "Make TIMER, or nil, the one for another try at giving the run TO its news."
  (cond ((equal to rat-kingdom-king-id) (setq rat-kingdom-king--retry timer))
        (timer (puthash to timer rat-kingdom-king--retries))
        (t (remhash to rat-kingdom-king--retries))))

(defun rat-kingdom-king-deliver-to (space to)
  "Give the run TO the messages addressed to it in SPACE, if it can take them.
They are the `message' tuples with `:to' TO, given as one prompt headed
as news from the engine.  Return how many were given.  If the run is
running and could not take them, try again in
`rat-kingdom-king-retry-interval' seconds.  A run that is not running
in this Emacs keeps its messages in the space.
While the king's context is being compacted its messages wait; once
that is done, it is told so first (`rat-kingdom-king-compact-schedule')."
  (let* ((live (and (rat-kingdom-space-db space) (rat-kingdom-run-live-p to)))
         (king (equal to rat-kingdom-king-id))
         (held (and king (rat-kingdom-king-compacting-p)))
         (notice (and live king (eq rat-kingdom-king--compaction 'done)
                      rat-kingdom-king-compacted-text))
         (messages (and live (not held)
                        (rat-kingdom-space-scan space
                                                (list 'message :to to)))))
    (when-let* ((timer (rat-kingdom-king--retry-timer to)))
      (when (timerp timer)
        (cancel-timer timer))
      (rat-kingdom-king--set-retry-timer to nil))
    (cond
     ((not (or messages notice)) 0)
     ((rat-kingdom-run-send
       to
       (string-join
        (delq nil
              (list notice
                    (and messages
                         (concat "[rat-kingdom] News from the engine:\n\n"
                                 (mapconcat (lambda (message)
                                              (plist-get (plist-get message
                                                                    :payload)
                                                         :text))
                                            messages "\n\n")))))
        "\n\n"))
      (rat-kingdom-space-with-transaction space
        (dolist (message messages)
          (rat-kingdom-space-retract space (list 'message
                                                 :id (plist-get message :id))
                                     :actor to)))
      (when notice
        (setq rat-kingdom-king--compaction nil))
      (length messages))
     (t
      (rat-kingdom-king--set-retry-timer
       to (run-at-time rat-kingdom-king-retry-interval nil
                       #'rat-kingdom-king-deliver-to space to))
      0))))

(defun rat-kingdom-king-deliver (&optional space)
  "Give the king the messages waiting for it in SPACE, if it can take them.
Return how many were given.  If the king is running and could not take
them, try again in `rat-kingdom-king-retry-interval' seconds."
  (rat-kingdom-king-deliver-to (or space (rat-kingdom-space-default))
                               rat-kingdom-king-id))

(defun rat-kingdom-king--on-change (space op subject)
  "Deliver news soon after a message for the king, or a foreman, is written.
SPACE is where; OP and SUBJECT are as for
`rat-kingdom-space-change-functions'."
  (when-let* (((eq op 'out))
              ((eq (plist-get subject :category) 'message))
              (to (plist-get (plist-get subject :payload) :to)))
    (run-at-time 0 nil #'rat-kingdom-king-deliver-to space to)))

(defun rat-kingdom-king--on-idle (run)
  "Deliver news when RUN, the king or a foreman, has ended a turn."
  (rat-kingdom-king-deliver-to (rat-kingdom-space-default) run))

(add-hook 'rat-kingdom-space-change-functions #'rat-kingdom-king--on-change)
(add-hook 'rat-kingdom-run-idle-functions #'rat-kingdom-king--on-idle)

;;;; Starting the king

(defun rat-kingdom-king-fingerprint ()
  "Return a hash of what the king is given when its session starts.
That is its tools, as `tools/list' serves them, and its
instructions, from the function `rat-kingdom-king-instructions'.  If
the hash a running king was started with differs, its tools or
instructions are out of date."
  (secure-hash
   'sha256
   (json-serialize
    (vector (vconcat (sort (rat-kingdom-mcp-tool-list 'king)
                           (lambda (a b)
                             (string< (plist-get a :name)
                                      (plist-get b :name)))))
            (rat-kingdom-king-instructions)))))

(defun rat-kingdom-king--prompt (space resumed &optional changed)
  "Return the first prompt for the king in SPACE.
RESUMED is non-nil if its earlier session is being taken up again.
CHANGED is non-nil if that session was started with other tools or
instructions; the king is then given the current instructions."
  (concat
   (if resumed
       (concat
        "[rat-kingdom] Your session was restarted; you are still the king. \
Tools you called before the restart may need calling again."
        (if changed
            (concat "\n\nThese instructions replace the ones you were given \
earlier:\n\n"
                    (rat-kingdom-king-instructions)
                    "\n\nYour tools may have changed too. Rely on the tool \
list you have now, not on what you remember of the earlier one.\n\n")
          " ")
        "This is how things stand now:\n\n")
     (concat (rat-kingdom-king-instructions)
             "\n\nThis is how things stand now:\n\n"))
   (rat-kingdom-king-status space)
   "\n\nSay in a line or two that you are ready and what, if anything, needs \
attention. Then wait for the user."))

(defun rat-kingdom-king-start (space &optional fresh)
  "Record the king's run in SPACE so that it is started.
Take up its earlier session again unless FRESH is non-nil or there was
none.  Signal an error if the king is already running."
  (when (rat-kingdom-run-live-p rat-kingdom-king-id)
    (error "The king is already running"))
  ;; A new session's first prompt says how things stand anyway.
  (setq rat-kingdom-king--compaction nil)
  (rat-kingdom-king--cancel-compaction-retry)
  (let* ((old (rat-kingdom-run-get space rat-kingdom-king-id))
         (session (and (not fresh) (plist-get old :session-id)))
         (fingerprint (rat-kingdom-king-fingerprint))
         (prompt (rat-kingdom-king--prompt
                  space session
                  (not (equal (plist-get old :fingerprint) fingerprint))))
         (directory (file-name-as-directory
                     (expand-file-name (or rat-kingdom-king-directory
                                           rat-kingdom-directory)))))
    (make-directory directory t)
    (rat-kingdom-space-with-transaction space
      (rat-kingdom-space-retract space (list 'run :identity rat-kingdom-king-id)
                                 :actor "user")
      (rat-kingdom-run-create
       space :id rat-kingdom-king-id :role 'king :worktree directory
       ;; A session is taken up by the agent that started it.
       :agent (and session (plist-get old :agent))
       :resume session :prompt prompt)
      (rat-kingdom-run-update space rat-kingdom-king-id
                              :fingerprint fingerprint))))

;;;; Restarting the king in place

;; The king's tools and instructions are fixed when its session starts.
;; After a reload changes them, the king is stopped and its session
;; taken up again, which keeps the conversation but has its tools
;; fetched afresh, and it is given the new instructions.  News for the
;; king waits in the space meanwhile and is delivered when the new
;; session ends its first turn.

(defun rat-kingdom-king-stale-p (space)
  "Return non-nil if the running king in SPACE has out-of-date tools.
That is, if it was started with other tools or instructions than
`rat-kingdom-king-fingerprint' describes.  A king that is not running
is not stale: it is given the current ones when it starts."
  (and (rat-kingdom-run-live-p rat-kingdom-king-id)
       (not (equal (plist-get (rat-kingdom-run-get space rat-kingdom-king-id)
                              :fingerprint)
                   (rat-kingdom-king-fingerprint)))))

(defun rat-kingdom-king--why-not-restart (space)
  "Return why the king in SPACE cannot be restarted now, or nil if it can."
  (cond ((not (rat-kingdom-run-live-p rat-kingdom-king-id))
         "The king is not running")
        ((not (plist-get (rat-kingdom-run-get space rat-kingdom-king-id)
                         :session-id))
         "The king's session has not started yet; try again in a moment")
        ((rat-kingdom-run-busy-p rat-kingdom-king-id)
         "The king is in the middle of a turn, or has input you have not \
sent; try again when it is idle")))

(defun rat-kingdom-king-restart-session (space)
  "Stop the king in SPACE and start it again in the same session.
Its conversation is kept, its tools are fetched afresh, and if they or
its instructions changed it is given the current instructions.  Signal
a `user-error' if the king is not running, has no session yet, is in
the middle of a turn, or has input in its buffer that is not sent."
  (when-let* ((reason (rat-kingdom-king--why-not-restart space)))
    (user-error "%s" reason))
  (rat-kingdom-run-stop space rat-kingdom-king-id)
  (rat-kingdom-king-start space)
  (rat-kingdom-reaction-run space))

(defvar rat-kingdom-king--restart-pending nil
  "Non-nil if the king is to be restarted when it next ends a turn.")

(defun rat-kingdom-king-refresh (space)
  "Give the running king in SPACE its current tools and instructions.
Do nothing unless it is stale; see `rat-kingdom-king-stale-p'.  Return
nil if nothing was needed, `restarted' if the king was restarted now,
`deferred' if it will be when it next ends a turn, or `changed' if
`rat-kingdom-king-restart-on-reload' is nil and nothing was done."
  (setq rat-kingdom-king--restart-pending nil)
  (when (rat-kingdom-king-stale-p space)
    (cond ((not rat-kingdom-king-restart-on-reload) 'changed)
          ((rat-kingdom-king--why-not-restart space)
           (setq rat-kingdom-king--restart-pending t)
           'deferred)
          (t (rat-kingdom-king-restart-session space)
             'restarted))))

(defun rat-kingdom-king--restart-on-idle (run)
  "Restart the king if RUN is the king and a restart is pending."
  (when (and rat-kingdom-king--restart-pending
             (equal run rat-kingdom-king-id))
    (let ((space (rat-kingdom-space-default)))
      (cond ((not (rat-kingdom-king-stale-p space))
             (setq rat-kingdom-king--restart-pending nil))
            ((not (rat-kingdom-king--why-not-restart space))
             (setq rat-kingdom-king--restart-pending nil)
             (rat-kingdom-king-restart-session space)
             (message "rat-kingdom: restarted the king's session in place, \
to give it its new tools and instructions"))))))

(add-hook 'rat-kingdom-run-idle-functions #'rat-kingdom-king--restart-on-idle)

;;;; The king's tools

(defun rat-kingdom-king--arg (arguments name)
  "Return the argument NAME, a symbol, from ARGUMENTS, or nil if it is blank."
  (let ((value (alist-get name arguments)))
    (and value (not (and (stringp value) (string-blank-p value))) value)))

(defmacro rat-kingdom-king--deftool (name description args &rest body)
  "Define the king's tool NAME with DESCRIPTION and ARGS.
BODY is run with `space' bound to the default space, `context' to the
caller's context and `arg' to a function that returns an argument by
name.  BODY may begin with `:roles ROLES', the roles offered the tool,
evaluated; the default is the king's alone."
  (declare (indent 3))
  (let ((roles ''(king)))
    (when (eq (car body) :roles)
      (setq roles (cadr body)
            body (cddr body)))
    `(rat-kingdom-mcp-define-tool
      ,name :description ,description :roles ,roles :args ,args
      :function
      (lambda (context arguments)
        (let ((space (rat-kingdom-space-default)))
          (cl-flet ((arg (name) (rat-kingdom-king--arg arguments name)))
            (ignore space context #'arg)
            ,@body))))))

;; Some of the king's tools are a foreman's too, limited to its epic
;; (rat-kingdom-foreman.el).  Their work is done by functions that take
;; an optional scope check: a function called with what is about to be
;; acted on, which signals an error if the caller may not act on it.
;; It is called as (CHECK \='story TOKEN) with a story's token, live or
;; archived, and as (CHECK \='task REPO TASK FOUND) with a task's id, the
;; repository and the task as `rat-kingdom-story-task' finds it, or nil.
;; The king's tools pass none.

(defun rat-kingdom-king-story-start (space options &optional check)
  "Start a story in SPACE as `story_start' does, and return its answer.
OPTIONS is a property list of the tool's arguments: `:repo',
`:title', `:description', `:task', `:workflow', `:agent', `:model'
and `:target'.  CHECK, if given, is a scope check, called with the task
before anything is started; see above."
  (let* ((repo (plist-get options :repo))
         (task (plist-get options :task))
         (found (and task (rat-kingdom-story-task space repo task)))
         (_ (when check (funcall check 'task repo task found)))
         (labelled (and found (list :agent (and (not (plist-get options :agent))
                                                (rat-kingdom-task-agent found))
                                    :workflow (and (not (plist-get options
                                                                   :workflow))
                                                   (rat-kingdom-task-workflow
                                                    found)))))
         ;; A task of an epic that has been run is counted with it, and
         ;; while the epic has not ended its stories merge into its
         ;; feature branch, if it has one.
         (record (when-let* ((parent (plist-get found :parent)))
                   (rat-kingdom-space-rd space (list 'epic :scope repo
                                                     :identity parent))))
         (epic (and record (plist-get record :identity)))
         (target (or (plist-get options :target)
                     (let ((payload (plist-get record :payload)))
                       (and (not (member (plist-get payload :state)
                                         '("done" "cancelled")))
                            (plist-get payload :branch)))))
         (warnings (progn
                     (when target
                       (rat-kingdom-story-check-target space repo target))
                     (rat-kingdom-story-warnings space repo target)))
         (id (if task
                 (rat-kingdom-story-start-for-task
                  space repo task :found found
                  :title (plist-get options :title)
                  :description (plist-get options :description)
                  :agent (plist-get options :agent)
                  :workflow (plist-get options :workflow) :epic epic
                  :target target :model (plist-get options :model))
               (rat-kingdom-story-start
                space repo
                (or (plist-get options :title)
                    (error "Give a title, or a task to take it from"))
                (or (plist-get options :description)
                    (error "Give a description, or a task to take it from"))
                nil (plist-get options :workflow) nil
                (plist-get options :agent) nil target
                (plist-get options :model))))
         (story (rat-kingdom-story-get space id))
         (payload (plist-get story :payload))
         (from-labels (delq nil (list (and (plist-get labelled :workflow)
                                           "workflow")
                                      (and (plist-get labelled :agent)
                                           "agent")))))
    (string-join
     (cons (format "Started %s%s with the workflow %s and the agent %s%s. You \
will be told when it needs you or is merged."
                   (rat-kingdom-story--title story)
                   (if task
                       (format " for the task %s"
                               (rat-kingdom-king--item-name
                                task (plist-get found :title) "Untitled task"))
                     "")
                   (plist-get payload :workflow)
                   (plist-get payload :agent)
                   (concat
                    (if from-labels
                        (format " (the %s from the task's labels)"
                                (string-join from-labels " and "))
                      "")
                    (if epic
                        (format ", as a story of the epic %s"
                                (rat-kingdom-king--epic-name space repo epic))
                      "")
                    (if target
                        (format "; it is cut from and merges into %s" target)
                      "")))
           warnings)
     "\nWarning: ")))

(defun rat-kingdom-king-verdict (space story value notes actor &optional check)
  "Record the verdict VALUE on STORY in SPACE with NOTES, as ACTOR.
Return what `verdict' answers.  CHECK, if given, is a scope check,
called with the story's token first; see above."
  (when check
    (funcall check 'story (car (rat-kingdom-king--find-story space story))))
  (let ((name (rat-kingdom-story--title (rat-kingdom-story-get space story))))
    (pcase (rat-kingdom-story-verdict space story value notes actor)
      ("pass"
       (if (when-let* ((token (rat-kingdom-story-get space story))
                       (workflow (rat-kingdom-story--workflow space token)))
             (not (rat-kingdom-story-merges-p workflow)))
           (format "Recorded. %s has passed; its workflow merges nothing." name)
         (format "Recorded. %s will be merged now." name)))
      (_ (format "Recorded. %s goes back to a worker with your notes." name)))))

(rat-kingdom-king--deftool "status"
    "Show the registered repositories, every story in progress (where \
each is, what it waits for, and why any has stopped) and the tracker tasks \
available to start stories from."
    nil
  (rat-kingdom-king-status space))

(defun rat-kingdom-king--workflow-origin (entry &optional shadowed)
  "Return text saying where the workflow of ENTRY comes from.
ENTRY is (WORKFLOW ORIGIN FILE), as `rat-kingdom-config-workflows'
returns.  SHADOWED, if given, is the entry it takes the place of."
  (pcase-let ((`(,_ ,origin ,file) entry))
    (concat
     (pcase origin
       ('built-in "built-in")
       ('global (format "global, from %s" file))
       (_ (format "this repository's own, from %s" file)))
     (if shadowed
         (format "; it shadows the %s one" (nth 1 shadowed))
       ""))))

(defun rat-kingdom-king--describe-workflow (space entry view &optional shadowed)
  "Return text describing the workflow of ENTRY, expanded for VIEW in SPACE.
ENTRY is (WORKFLOW ORIGIN FILE), as `rat-kingdom-config-workflows'
returns.  VIEW is a repository record, or nil for every repository:
the workflow is expanded with the `:mixins' its configuration gives.
SHADOWED, if given, is the entry it takes the place of.  A workflow
that cannot be built is described as written, with the reason."
  (let* ((base (car entry))
         (layer (nth 2 (assq :mixins (rat-kingdom-config-explain
                                      space :repo view))))
         (problem nil)
         (workflow (condition-case err
                       (rat-kingdom-config-build-workflow
                        space (plist-get base :name) :repo view)
                     (rat-kingdom-config-error
                      (setq problem (cadr err))
                      nil))))
    (concat
     (rat-kingdom-workflow-describe
      (or workflow base)
      (rat-kingdom-king--workflow-origin entry shadowed)
      layer)
     (if problem
         (format "\n  %s, so no story can follow it here (tell the user)."
                 problem)
       ""))))

(defun rat-kingdom-king--mixin-origin (entry)
  "Return text saying where the mixin of ENTRY, (MIXIN ORIGIN FILE), is from."
  (pcase-let ((`(,_ ,origin ,file) entry))
    (pcase origin
      ('built-in "built-in")
      ('global (format "global, from %s" file))
      (_ (format "this repository's own, from %s" file)))))

(defun rat-kingdom-king--describe-mixins (entries)
  "Return lines describing the mixins of ENTRIES, each with its origin.
ENTRIES is as `rat-kingdom-config-mixins' returns."
  (mapconcat (lambda (entry)
               (concat "- " (rat-kingdom-workflow-describe-mixin
                             (car entry)
                             (rat-kingdom-king--mixin-origin entry))))
             entries "\n"))

(defun rat-kingdom-king-workflow-list (space &optional repo)
  "Return the text of `workflow_list' in SPACE, for REPO or for all.
REPO is a repository's name.  With REPO, it describes each workflow a
story there can follow, expanded with its mixins and aspects and the
repository's `:mixins', and where it comes from, then the mixins the
repository can use.  Without, it describes those every repository has,
expanded with the global `:mixins', and the mixins every repository
can use, and then, for each registered repository, names the
workflows it has and describes those its own files define, and its own
mixin files.  Workflow and mixin files being ignored follow, with the
reason."
  (when (and repo (not (rat-kingdom-repo-get space repo)))
    (error "No repository called %s is registered" repo))
  (let* ((every (rat-kingdom-config-workflows space))
         (repos (if repo
                    (list (rat-kingdom-repo-get space repo))
                  (rat-kingdom-repo-list space)))
         (sections nil))
    (cl-flet ((describe (entry view)
                (rat-kingdom-king--describe-workflow
                 space entry view
                 (and (eq (nth 1 entry) 'repo)
                      (cl-find (plist-get (car entry) :name) every
                               :key (lambda (other)
                                      (plist-get (car other) :name))
                               :test #'equal)))))
      (unless repo
        (push (concat "Workflows of every repository:\n\n"
                      (mapconcat (lambda (entry) (describe entry nil))
                                 every "\n\n")
                      "\n\nMixins of every repository:\n"
                      (rat-kingdom-king--describe-mixins
                       (rat-kingdom-config-mixins space)))
              sections))
      (dolist (record repos)
        (let* ((name (plist-get record :name))
               (entries (rat-kingdom-config-workflows space record))
               (mixins (rat-kingdom-config-mixins space record))
               (own (cl-remove-if-not (lambda (entry)
                                        (eq (nth 1 entry) 'repo))
                                      entries))
               (own-mixins (cl-remove-if-not (lambda (entry)
                                               (eq (nth 1 entry) 'repo))
                                             mixins))
               (configured (rat-kingdom-config-get space :mixins
                                                   :repo record)))
          (push (if repo
                    (concat (format "Workflows of %s:\n\n" name)
                            (mapconcat (lambda (entry) (describe entry record))
                                       entries "\n\n")
                            (format "\n\nMixins %s can use:\n" name)
                            (rat-kingdom-king--describe-mixins mixins))
                  (concat
                   (format "Repository %s has: %s." name
                           (mapconcat
                            (lambda (entry)
                              (format "%s (%s)" (plist-get (car entry) :name)
                                      (if (eq (nth 1 entry) 'repo)
                                          "its own"
                                        (nth 1 entry))))
                            entries ", "))
                   (if configured
                       (format " Its :mixins is %s, applied to every workflow \
there; see workflow_list with repo for the result."
                               (mapconcat #'symbol-name configured " "))
                     "")
                   (if own
                       (concat "\n\n"
                               (mapconcat (lambda (entry) (describe entry record))
                                          own "\n\n"))
                     "")
                   (if own-mixins
                       (concat (format "\n\nMixins of %s's own:\n" name)
                               (rat-kingdom-king--describe-mixins own-mixins))
                     "")))
                sections))))
    (when-let* ((errors (rat-kingdom-king--workflow-errors repos)))
      (push (concat "Workflow and mixin files ignored (tell the user; fixing \
the file is enough):\n"
                    (mapconcat (lambda (error)
                                 (format "- %s: %s" (car error) (cadr error)))
                               errors "\n"))
            sections))
    (string-join (nreverse sections) "\n\n")))

(defun rat-kingdom-king--workflow-errors (repos)
  "Return the workflow and mixin files being ignored that affect REPOS.
REPOS are records.  They are the global workflow and mixin files and
those of REPOS, as (SOURCE MESSAGE) from `rat-kingdom-config-errors'."
  (let ((global (rat-kingdom-config-workflow-directory))
        (mixins (rat-kingdom-config-mixin-directory)))
    (cl-remove-duplicates
     (append
      (cl-remove-if-not (lambda (error)
                          (or (string-prefix-p global (car error))
                              (string-prefix-p mixins (car error))))
                        (rat-kingdom-config-errors))
      (cl-remove-if-not
       (lambda (error)
         (string-match-p "/\\.rk/\\(?:workflows\\|mixins\\)/[^/]*\\'"
                         (car error)))
       (mapcan (lambda (repo)
                 (rat-kingdom-config-errors (plist-get repo :name)))
               repos)))
     :test #'equal)))

(rat-kingdom-king--deftool "workflow_list"
    "List the workflows a story can follow, with their steps, and where \
each comes from: built in, a global workflow file, or a repository's own \
file in .rk/workflows, which counts for that repository only. Each is shown \
expanded with its mixins and aspects and the configuration's :mixins, with \
a line saying what it was built from; the mixins that can be used follow, \
each with where it comes from. Without repo, the workflows of every \
repository and then what each registered repository has; with repo, that \
repository's."
    '((:name "repo" :type string :optional t
       :description "A registered repository, to list only the workflows \
its stories can follow."))
  (rat-kingdom-king-workflow-list space (arg 'repo)))

(rat-kingdom-king--deftool "repo_add"
    "Register a Git repository so that stories can be started in it, or \
change the settings of one already registered. Creates the target branch \
from HEAD if it does not exist. Every repository needs a br (Rust Beads) \
workspace for its tasks: if the checkout has no .beads directory one is \
initialized, and the answer says so. An existing .beads is left alone. \
.rk and .beads are kept out of Git through info/exclude, or not, as the \
configuration's :track says; the answer warns if Git already tracks files \
in one kept out (tell the user). If br is missing or fails, nothing is \
registered."
    '((:name "path" :type string
       :description "Absolute path of the repository's checkout.")
      (:name "check" :type string :optional t
       :description "The command that must succeed before work is merged, \
for example \"make test\". It is run without a shell in a scratch worktree \
that has the work merged in. Leave out for no check.")
      (:name "setup" :type string :optional t
       :description "Command run without a shell in each fresh worktree \
before a worker starts and before the check, e.g. \"npm ci\". Leave out \
for none.")
      (:name "target" :type string :optional t
       :description "The branch finished work is merged into. Default \
rk/integration. It must not be a branch that is checked out.")
      (:name "workflow" :type string :optional t
       :description "The workflow stories here follow by default.")
      (:name "task_prefix" :type string :optional t
       :description "The issue prefix of the br workspace, if one has to \
be created. Default the repository's name.")
      (:name "git" :type string :optional t
       :description "The :git configuration of the registration layer, as \
Emacs Lisp text read as config_set reads a value, e.g. (:branch \"rats/%s-%i\" \
:integrate squash). :branch is the format of story branch names (%i story \
id, %s title slug, %r repo, %e epic or none, %% a %); :integrate is merge, \
rebase or squash. Leave out for the defaults.")
      (:name "mixins" :type string :optional t
       :description "Mixins applied to every workflow its stories follow, \
as Emacs Lisp text: a list of names such as (no-review). See workflow_list \
for the mixins there are."))
  (when-let* ((workflow (arg 'workflow))
              (where (list :path (expand-file-name (arg 'path))
                           :name (or (plist-get (cl-find
                                                 (expand-file-name (arg 'path))
                                                 (rat-kingdom-repo-list space)
                                                 :key (lambda (repo)
                                                        (plist-get repo :path))
                                                 :test #'equal)
                                                :name)
                                     (file-name-nondirectory
                                      (directory-file-name
                                       (expand-file-name (arg 'path))))))))
    (unless (rat-kingdom-config-workflow space workflow where)
      (error "There is no workflow called %s; there are: %s" workflow
             (rat-kingdom-config-workflow-names space where))))
  (let ((repo (rat-kingdom-repo-add
               space (expand-file-name (arg 'path))
               :check (and (arg 'check) (split-string-and-unquote (arg 'check)))
               :setup (and (arg 'setup) (split-string-and-unquote (arg 'setup)))
               :target (arg 'target) :workflow (arg 'workflow)
               :task-prefix (arg 'task_prefix)
               :git (and (arg 'git) (rat-kingdom-config-read-value
                                     (arg 'git)))
               :mixins (and (arg 'mixins)
                            (rat-kingdom-config-read-value (arg 'mixins))))))
    (string-join
     (cons (format "Registered %s at %s. Finished work is merged into %s.%s"
                   (plist-get repo :name) (plist-get repo :path)
                   (rat-kingdom-story-repo-target space (plist-get repo :name))
                   (if (plist-get repo :task-initialized)
                       (format " Initialized a br workspace there with the \
prefix %s, %s." (rat-kingdom-task-br-prefix repo)
                               (if (plist-get (rat-kingdom-config-get
                                               space :track
                                               :repo (plist-get repo :name))
                                              :beads)
                                   "to be tracked in Git"
                                 "kept out of Git"))
                     ""))
           (append (plist-get repo :track-warnings)
                   (rat-kingdom-story-warnings space (plist-get repo :name))))
     "\nWarning: ")))

(rat-kingdom-king--deftool "repo_sync"
    "Move a repository's target branch forward to the HEAD of the user's \
checkout, so that new workers see what the user has committed since. Only \
ever moves the target forward."
    '((:name "repo" :type string :description "The repository's name."))
  (rat-kingdom-story-sync space (arg 'repo)))

(rat-kingdom-king--deftool "story_start"
    "Start a story: one task for one worker in one repository. The worker \
starts at once in its own worktree. Returns the story's title and id, and \
any warnings the user should hear."
    '((:name "repo" :type string :description "The repository's name.")
      (:name "title" :type string :optional t
       :description "What to do, in one line. Required unless task is \
given.")
      (:name "description" :type string :optional t
       :description "Everything the worker needs: what to change, where, \
constraints, and how the result will be judged. The worker knows nothing \
else. Required unless task is given.")
      (:name "task" :type string :optional t
       :description "The id of a tracker task, as listed under Available \
tasks in status. Title and description default to the task's.")
      (:name "workflow" :type string :optional t
       :description "The workflow to follow, such as story, story-lite or \
research (a researcher writes docs; nothing is merged). Default the task's \
rk-workflow: label if it has one, else the repository's own.")
      (:name "agent" :type string :optional t
       :description "Chooses the agent the story's workers run: claude \
for Claude Code, or codex for OpenAI Codex in full-access mode. Every \
worker the story is given, after a failed check or a review too, runs it. \
Default the task's rk-agent: label if it has one, else \
rat-kingdom-default-agent, the user's setting, which status shows.")
      (:name "model" :type string :optional t
       :description "Rarely needed; leave it out. The Claude model id \
every worker of the story runs, such as claude-opus-5-5, instead of \
rat-kingdom-worker-model, the user's setting. Only for the claude agent.")
      (:name "target" :type string :optional t
       :description "Rarely needed; leave it out. The branch the worker's \
worktree is cut from and the work is merged into, instead of the \
repository's target. It must be an existing local branch that is not \
checked out. A task of an epic run with a feature branch gets the epic's \
branch without this."))
  (rat-kingdom-king-story-start
   space (list :repo (arg 'repo) :title (arg 'title)
               :description (arg 'description) :task (arg 'task)
               :workflow (arg 'workflow) :agent (arg 'agent)
               :model (arg 'model) :target (arg 'target))))

(rat-kingdom-king--deftool "story_show"
    "Show everything recorded about one story, in progress or finished: \
where it is, why it stopped, the worker's report, its docs and the check's \
outcome."
    '((:name "story" :type string :description "The story's id, like S-1a2b."))
  (rat-kingdom-king--show space (arg 'story)))

(rat-kingdom-king--deftool "story_diff"
    "Show the commits and the diff a story's work makes against its \
target branch. For a story with docs, such as a research story, each doc's \
text comes first, and the diff only if the branch has commits."
    '((:name "story" :type string :description "The story's id."))
  (rat-kingdom-king--diff space (arg 'story)))

(rat-kingdom-king--deftool "story_move"
    "Put a story at any place of its workflow, whatever it was doing. Its \
worker is stopped; its files are kept. Use it to give a stopped story a new \
worker (move it to the workflow's first place) or to skip or repeat a step."
    '((:name "story" :type string :description "The story's id.")
      (:name "place" :type string
       :description "The place to put it at, for example ready.")
      (:name "note" :type string :optional t
       :description "Why. If a worker starts next, it is told this."))
  (let ((name (rat-kingdom-story--title
               (rat-kingdom-story-get space (arg 'story)))))
    (format "%s is now at %s."
            name
            (rat-kingdom-story-move space (arg 'story) (arg 'place) (arg 'note)
                                    rat-kingdom-king-id))))

(defun rat-kingdom-king-story-signal (space id name actor)
  "Send the signal NAME to the story ID in SPACE, as ACTOR, and say what it did."
  (let* ((open (rat-kingdom-story-signal space id name actor))
         (story (rat-kingdom-story-get space id))
         (title (rat-kingdom-story--title story))
         (payload (plist-get story :payload)))
    (if open
        (format "Sent %s to %s, which waits at its gate %s for it, so the \
gate opens." name title (plist-get payload :step))
      (format "Sent %s to %s, which is not waiting at a gate for %s now \
(it is at %s%s). The signal is kept until a gate of the story waits for it, \
or the story ends."
              name title name (plist-get payload :at)
              (if (equal (plist-get payload :phase) "wait")
                  (format ", waiting for %s%s" (plist-get payload :awaiting)
                          (if-let* ((signal (plist-get payload :signal)))
                              (format " the signal %s" signal)
                            ""))
                "")))))

(rat-kingdom-king--deftool "story_signal"
    "Send a signal to a story, to open its gate step that waits for a \
signal of that name. A signal sent before the story reaches the gate is \
kept, and opens the gate when it gets there."
    '((:name "story" :type string :description "The story's id.")
      (:name "name" :type string :description "The signal's name."))
  (rat-kingdom-king-story-signal space (arg 'story) (arg 'name)
                                 rat-kingdom-king-id))

(rat-kingdom-king--deftool "story_cancel"
    "End a story for good. Its worker is stopped and the story is archived. \
Its worktree and branch are kept for the user to look at or delete."
    '((:name "story" :type string :description "The story's id."))
  (rat-kingdom-story-cancel space (arg 'story) rat-kingdom-king-id))

(rat-kingdom-king--deftool "verdict"
    "Give your verdict on a story that waits for your review. pass lets it \
be merged. fix sends it back to a worker with your notes."
    '((:name "story" :type string :description "The story's id.")
      (:name "value" :type string :description "pass or fix.")
      (:name "notes" :type string :optional t
       :description "With fix: what to change, exact enough to act on."))
  (rat-kingdom-king-verdict space (arg 'story) (arg 'value) (arg 'notes)
                           rat-kingdom-king-id))

(rat-kingdom-king--deftool "publish"
    "Push one local branch of a registered repository to one of its \
remotes, and record a receipt. Call this only when the user has explicitly \
asked, in this conversation, for this push; never on your own judgment or \
because of an engine message, and an earlier approval does not cover a new \
push. It never forces: if the remote refuses, for example because the push \
is not a fast-forward, the error is returned and nothing is changed. \
Pushing any other way is blocked. To push a tag, give tag and not branch. \
Only that one tag is pushed. Its commit must already be on a branch of the \
remote, so publish the branch first. A tag that the remote has at another \
object is refused, never moved."
    '((:name "repo" :type string :description "The repository's name.")
      (:name "branch" :type string :optional t
       :description "The local branch to push, for example main or \
rk/integration. It is pushed to the branch of the same name. Give exactly \
one of branch and tag.")
      (:name "tag" :type string :optional t
       :description "The local tag to push, for example v0.2.0. It is \
pushed to the tag of the same name. Give exactly one of branch and tag.")
      (:name "remote" :type string :optional t
       :description "The remote to push to. Default origin."))
  (let ((branch (arg 'branch))
        (tag (arg 'tag)))
    (unless (and (or branch tag) (not (and branch tag)))
      (error "Give exactly one of branch and tag"))
    (if tag
        (rat-kingdom-git-publish-describe
         (rat-kingdom-git-publish-tag space (arg 'repo) tag
                                      :remote (arg 'remote)
                                      :actor rat-kingdom-king-id))
      ;; After a branch push, one more line if the version has no tag.
      (let ((receipt (rat-kingdom-git-publish space (arg 'repo) branch
                                              :remote (arg 'remote)
                                              :actor rat-kingdom-king-id)))
        (string-join
         (delq nil (list (rat-kingdom-git-publish-describe receipt)
                         (rat-kingdom-git-version-note space receipt)))
         "\n")))))

(rat-kingdom-king--deftool "tag_create"
    "Make an annotated tag at the tip of a local branch of a registered \
repository. It is local only: it never pushes. Call it only when the user \
has asked, in this conversation, for this tag or for a release. A version \
tag must match the version file at that commit. A tag that exists at \
another commit, here or on the remote, is refused. To push the tag, use \
`publish` with `tag`, after the user has asked for that push."
    '((:name "repo" :type string :description "The repository's name.")
      (:name "tag" :type string
       :description "The tag's name, for example v0.3.0.")
      (:name "branch" :type string
       :description "The local branch whose tip is tagged, for example main.")
      (:name "message" :type string :optional t
       :description "The tag's message. Default the repository's name and \
the version, for example naur.el 0.3.0, or the repository's name and the \
tag if the name is not a version.")
      (:name "remote" :type string :optional t
       :description "The remote to check the tag against. Default origin."))
  (rat-kingdom-git-tag-create space (arg 'repo) (arg 'tag) (arg 'branch)
                              :message (arg 'message)
                              :remote (arg 'remote)))

(rat-kingdom-king--deftool "config_show"
    "Show the effective configuration of a repository, or of an epic or \
task in it: every key (workflow, target, commands, setup, check, agents, \
timeouts, attempts, max-workers, track) with its value and the layer it \
came from (defaults, global, registration, repo, epic or task), the files \
the layers are read from, any configuration being ignored and why, and \
anything the merged result cannot resolve, such as an unknown workflow or \
an undefined command. It never writes."
    '((:name "repo" :type string :description "The repository's name.")
      (:name "epic" :type string :optional t
       :description "An epic's id, to include its policy.")
      (:name "task" :type string :optional t
       :description "A task's id, to include its policy."))
  (rat-kingdom-config-show space (arg 'repo) :epic (arg 'epic)
                           :task (arg 'task)))

(rat-kingdom-king--deftool "config_set"
    "Set or remove one configuration key at one layer. Change it only when \
the user asks. Layers: global (every repository; the file config.eld in \
the rat-kingdom directory), repo (one repository; <repo>/.rk/config.eld \
in the user's checkout), epic or task (a policy kept by rat-kingdom). A \
more specific layer wins, and for commands, agents, timeouts, track and \
git, sub-key by sub-key. Keys and the layers that may set them: workflow \
(all), target (global, repo), commands (global, repo), setup (global, \
repo), check (all), agents (all), timeouts (all), attempts (all), \
max-workers (global), track (global, repo), git (all; its sub-key \
:push-guard global and repo only). Before writing, the change is checked \
for every repository it affects: an unknown workflow, an undefined command name, a \
key not allowed at the layer, a value of the wrong shape or a target that \
is not a local branch refuses it, and nothing is written. A file is \
rewritten whole, so comments in it are not kept. A change to track is \
applied to info/exclude at once, and a change to git's :push-guard to the \
repositories' Git configuration at once. Returns what changed and the value \
now in effect."
    '((:name "layer" :type string
       :description "global, repo, epic or task.")
      (:name "key" :type string
       :description "The key, e.g. check or :check.")
      (:name "value" :type string
       :description "The new value, as Emacs Lisp text, read and never \
evaluated; nil removes the key from the layer, so a less specific layer's \
value applies. workflow: a name, story. target: a branch, \
\"rk/integration\". commands: a property list from command name to \
argument list, (:lint (\"npx\" \"eslint\" \".\") :test (\"npm\" \"test\")). \
setup and check: an argument list run without a shell, (\"make\" \"test\"), \
or command names defined in commands, run in order, (lint test). agents: \
(:worker codex :foreman claude). timeouts: seconds, (:worker 7200 :check \
1800). attempts and max-workers: a positive integer, 5. track: (:rk nil \
:beads t :a2ui nil), t to keep the directory, .rk, .beads or .a2ui, in \
Git, nil to keep it out. git: (:branch \"rats/%i\" :integrate merge \
:push-guard t); :branch is the format of story branch names, :integrate is \
merge, rebase or squash, and :push-guard, default t, guards the target and \
every rats/* branch from a git push by the user that names no remote (only \
publish pushes them), nil takes the guard off. A value for commands, agents, \
timeouts, track or git replaces that key's whole value at this layer; \
sub-keys it leaves out come from the layers below.")
      (:name "repo" :type string :optional t
       :description "The repository's name. Required for the repo, epic \
and task layers.")
      (:name "epic" :type string :optional t
       :description "The epic's id, for the epic layer.")
      (:name "task" :type string :optional t
       :description "The task's id, for the task layer."))
  (rat-kingdom-config-set
   space (arg 'layer) (arg 'key)
   (rat-kingdom-config-read-value (alist-get 'value arguments))
   :repo (arg 'repo) :epic (arg 'epic) :task (arg 'task)
   :actor rat-kingdom-king-id))

(rat-kingdom-king--deftool "compact_self"
    "Compact your own conversation, as the user can with /compact. It \
happens when this turn ends, not now, so end the turn after calling this. \
News from the engine waits until it is done. Then you are told, and should \
call `status`."
    '((:name "focus" :type string :optional t
       :description "A line saying what the summary should keep, e.g. \
\"the open stories and what the user asked last\"."))
  (rat-kingdom-king-compact-schedule space (arg 'focus)))

(provide 'rat-kingdom-king)
;;; rat-kingdom-king.el ends here
