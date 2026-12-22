;;; rat-kingdom-naur.el --- naur.el's tools for the naur roles -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chaz Straney

;; Author: Chaz Straney <chaz.straney@gmail.com>
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is not part of GNU Emacs.

;;; Commentary:

;; naur.el (a separate package) helps a human and an agent build the
;; theory of a codebase, in the sense of Peter Naur's "Programming as
;; Theory Building".  It knows nothing of rat-kingdom.  Its agents run
;; as rat-kingdom runs in the roles of `rat-kingdom-naur-roles'.
;;
;; naur.el is optional.  This file loads it if it can.  If naur.el is
;; not on the load path, or fails to load (as when one of its own
;; dependencies is missing), rat-kingdom works as it does without it,
;; and `rat-kingdom-naur-available-p' returns nil.
;;
;; When naur.el is loaded, this file:
;;
;; - offers each tool of `naur-tool-specs' to the roles its spec names.
;;   A tool's function gets an environment built from the calling run
;;   (`rat-kingdom-naur-env');
;; - offers the naur roles the tools a consul has for reading docs and
;;   recording facts, read_doc and note_fact, with
;;   `rat-kingdom-mcp-share-tool'.  They get no other consul tool: a
;;   naur run does not write docs with write_doc;
;; - turns on `naur-focus-mode' when `rat-kingdom-mode' turns on, so
;;   that naur knows where the user is looking.
;;
;; The naur roles are conversational roles (`rat-kingdom-consul-roles'),
;; whether naur.el loaded or not, so that their runs are listed, shown
;; and dismissed as consuls are.  A naur run lives as a consul does
;; (rat-kingdom-consul.el): its own worktree and branch, cut from the
;; target, push guards, its own agent-shell buffer, and at dismissal a
;; story if its branch has commits, else its worktree and branch are
;; removed.  It is told rk's workspace part, `rat-kingdom-naur-instructions'
;; for `naur' or `rat-kingdom-naur-theory-instructions' for the other
;; two, followed by naur.el's `naur-role-instructions'.
;;
;; Starting one needs naur.el.  The user starts one with
;; `rat-kingdom-naur-start', and the king with `naur_start'.  Both end
;; one as they end a consul: `rat-kingdom-consul-dismiss' and
;; `consul_dismiss'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'rat-kingdom-space)
(require 'rat-kingdom-mcp)
(require 'rat-kingdom-run)
(require 'rat-kingdom-git)
(require 'rat-kingdom-fact)
(require 'rat-kingdom-doc)
(require 'rat-kingdom-reaction)
(require 'rat-kingdom-king)
(require 'rat-kingdom-consul)

(defvar rat-kingdom-mode)
(declare-function rat-kingdom-mode "rat-kingdom")
(declare-function naur-tool-specs "naur-tools" ())
(declare-function naur-focus-mode "naur-focus" (&optional arg))
(declare-function naur-role-instructions "naur-roles" (role))

(defconst rat-kingdom-naur-roles '(naur naur-survey naur-explore)
  "The roles of naur.el's agents.
`naur': the project owner designs forward, from theory to code.
`naur-survey': the owner writes down the theory of existing code.
`naur-explore': a newcomer learns an unfamiliar codebase.")

(defconst rat-kingdom-naur-shared-tools '("read_doc" "note_fact")
  "The tools of a consul that the naur roles are offered too.")

;;;; Loading naur.el

(defvar rat-kingdom-naur-load-error nil
  "Why naur.el did not load, as an error object, or nil.
It is nil when naur.el loaded, and when it is not on the load path.")

(defun rat-kingdom-naur--load ()
  "Load naur.el if it is there.  Return non-nil if it is loaded.
A missing naur.el is not an error.  Nor is a naur.el that fails to
load: the error is kept in `rat-kingdom-naur-load-error'."
  (setq rat-kingdom-naur-load-error nil)
  (condition-case err
      (require 'naur nil t)
    (error (setq rat-kingdom-naur-load-error err)
           nil)))

(defun rat-kingdom-naur-available-p ()
  "Return non-nil if naur.el is loaded, with the functions used here."
  (and (featurep 'naur)
       (fboundp 'naur-tool-specs)
       (fboundp 'naur-focus-mode)))

;;;; The environment of a tool

(defun rat-kingdom-naur-env (context)
  "Return the naur environment of the run that CONTEXT says is calling.
CONTEXT is a tool's caller context, with `:run' and `:role'.  The
environment is the property list (:root WORKTREE :checkout CHECKOUT
:role ROLE :send SEND).  WORKTREE is the run's worktree.  CHECKOUT is
the path of the run's repository as it is registered.  ROLE is the
caller's role, a symbol of `rat-kingdom-naur-roles', since naur.el
compares roles with `eq'.  SEND is a function of one text: it gives
the run's agent the text as its next prompt, and returns non-nil if
the agent took it."
  (pcase-let* ((`(,space ,run) (rat-kingdom-run--calling context))
               (id (plist-get run :id))
               (role (or (plist-get context :role) (plist-get run :role)))
               (repo (rat-kingdom-repo-get space (plist-get run :repo))))
    (list :root (plist-get run :worktree)
          :checkout (plist-get repo :path)
          :role (if (stringp role) (intern role) role)
          :send (lambda (text) (rat-kingdom-run-send id text)))))

(defun rat-kingdom-naur--tool-function (function)
  "Return a tool function that calls the naur tool FUNCTION.
The tool function takes a caller context and arguments.  It calls
FUNCTION with the environment of the context and the arguments.  An
error FUNCTION signals goes back to the agent as a failed call."
  (lambda (context arguments)
    (funcall function (rat-kingdom-naur-env context) arguments)))

;;;; Registration

(defun rat-kingdom-naur-register-tools ()
  "Offer the naur roles naur.el's tools and the shared rk tools.
Do nothing, and return nil, if naur.el is not available.  Otherwise
return the names of naur.el's tools.  Each spec of `naur-tool-specs'
is offered to the roles it names.  It is safe to call again, as a
reload does: each definition replaces the one before it."
  (when (rat-kingdom-naur-available-p)
    (dolist (name rat-kingdom-naur-shared-tools)
      (rat-kingdom-mcp-share-tool name 'consul rat-kingdom-naur-roles))
    (mapcar (lambda (spec)
              (rat-kingdom-mcp-define-tool
               (plist-get spec :name)
               :description (plist-get spec :description)
               :args (plist-get spec :args)
               :roles (plist-get spec :roles)
               :function (rat-kingdom-naur--tool-function
                          (plist-get spec :function)))
              (plist-get spec :name))
            (naur-tool-specs))))

(defun rat-kingdom-naur-mode-on ()
  "Turn on `naur-focus-mode' if naur.el is available.
`rat-kingdom-mode' calls this when it turns on."
  (when (rat-kingdom-naur-available-p)
    (naur-focus-mode 1)))

(defun rat-kingdom-naur--require-available (what)
  "Signal a `user-error' that WHAT needs naur.el, unless it is available."
  (unless (rat-kingdom-naur-available-p)
    (user-error "%s needs naur.el, which is not loaded%s. Put naur.el on \
the load-path and run M-x rat-kingdom-reload"
                what
                (if rat-kingdom-naur-load-error
                    (format " (it failed to load: %s)"
                            (error-message-string rat-kingdom-naur-load-error))
                  ""))))

;;;; The roles

(dolist (role rat-kingdom-naur-roles)
  (add-to-list 'rat-kingdom-consul-roles role t))

(defun rat-kingdom-naur--role (role)
  "Return ROLE, a symbol or string, as a symbol of `rat-kingdom-naur-roles'.
Signal an error if it is not one."
  (let ((symbol (if (stringp role) (intern (string-trim role)) role)))
    (unless (memq symbol rat-kingdom-naur-roles)
      (error "%s is not a naur role; the roles are %s" role
             (mapconcat #'symbol-name rat-kingdom-naur-roles ", ")))
    symbol))

;;;; What a naur run is told

(defcustom rat-kingdom-naur-instructions
  "You are {name}, a {role} agent for the repository {repo}, in a \
rat-kingdom swarm running inside the user's Emacs. The user works with you \
directly, in your own buffer. The king, the agent that runs the swarm, does \
not read this conversation or pass messages to you.{topic}

Your workspace:
- Your worktree is {worktree}, on your own branch {branch}, cut from \
{target}. Both are yours alone. The theory document and its logs are files \
in your worktree.
- The user's own checkout of {repo} is {checkout}. Never edit it. A file \
the user looks at in the checkout has the same relative path in your \
worktree.

What you may change:
- The theory document, its logs, and the code, in your worktree, as your \
role below says. Commit them on your branch. When the user dismisses you, \
the commits on your branch become a story, which the king reviews and \
merges as usual.
- Record with note_fact anything durable and non-obvious a later worker in \
{repo} would want to know. Read a doc of {repo} with read_doc.

Rules:
- Never push, with git, gh or any other way: pushing is blocked in your \
session and will fail, so do not try to work around it.
- gh is denied; for read-only GitHub queries run `rk-gh-read` instead, \
for example `rk-gh-read pr view 12 -R owner/repo --comments`.
- Never start stories or epics, and do not try to direct the king or its \
workers. If the user wants work done by the swarm, tell them to ask the king.
- Commit or remove what you change before the user is done: uncommitted \
changes stop a dismissal.
- When the user is done, they dismiss you. Until then, wait for the user.

Your tools are those of the rat-kingdom server: {tools}."
  "The workspace part of what a run in the role `naur' is told.
naur.el's `naur-role-instructions' follow it.  The places to fill in
are those of `rat-kingdom-consul-instructions', and {role}, the run's
role."
  :type 'string
  :group 'rat-kingdom)

(defcustom rat-kingdom-naur-theory-instructions
  "You are {name}, a {role} agent for the repository {repo}, in a \
rat-kingdom swarm running inside the user's Emacs. The user works with you \
directly, in your own buffer. The king, the agent that runs the swarm, does \
not read this conversation or pass messages to you.{topic}

Your workspace:
- Your worktree is {worktree}, on your own branch {branch}, cut from \
{target}. Both are yours alone. The theory document and its logs are files \
in your worktree.
- The user's own checkout of {repo} is {checkout}. Never edit it. A file \
the user looks at in the checkout has the same relative path in your \
worktree.

What you may change:
- Only the theory document and its logs, and the learning records if your \
role below writes them. Do not change code, tests, build files or other \
docs. Commit what you write on your branch. When the user dismisses you, \
the commits on your branch become a story, which the king reviews and \
merges as usual; if you commit nothing, your worktree and branch are \
removed.
- Record with note_fact anything durable and non-obvious a later worker in \
{repo} would want to know. Read a doc of {repo} with read_doc.

Rules:
- Never push, with git, gh or any other way: pushing is blocked in your \
session and will fail, so do not try to work around it.
- gh is denied; for read-only GitHub queries run `rk-gh-read` instead, \
for example `rk-gh-read pr view 12 -R owner/repo --comments`.
- Never start stories or epics, and do not try to direct the king or its \
workers. If the user wants work done by the swarm, tell them to ask the king.
- Commit or remove what you write before the user is done: uncommitted \
changes stop a dismissal.
- When the user is done, they dismiss you. Until then, wait for the user.

Your tools are those of the rat-kingdom server: {tools}."
  "The workspace part of what a run in `naur-survey' or `naur-explore' is told.
It does not invite code changes: those roles write the theory document
and its logs only.  naur.el's `naur-role-instructions' follow it.  The
places to fill in are those of `rat-kingdom-consul-instructions', and
{role}, the run's role."
  :type 'string
  :group 'rat-kingdom)

(defun rat-kingdom-naur-instructions (space run)
  "Return what the naur RUN in SPACE is told when its session starts.
That is the workspace part for its role, filled in by
`rat-kingdom-consul-instructions', followed by naur.el's
`naur-role-instructions' for the role.  A run in `naur' is told
`rat-kingdom-naur-instructions'; one in `naur-survey' or
`naur-explore', `rat-kingdom-naur-theory-instructions'.  Signal an
error if naur.el is not available."
  (let* ((role (rat-kingdom-naur--role (plist-get run :role)))
         (template (if (eq role 'naur)
                       rat-kingdom-naur-instructions
                     rat-kingdom-naur-theory-instructions)))
    (rat-kingdom-naur--require-available
     (format "The %s %s" role (rat-kingdom-run-display-name run)))
    (concat (rat-kingdom-consul-instructions
             space run (string-replace "{role}" (symbol-name role) template))
            "\n\n"
            (naur-role-instructions role))))

;;;; Starting

(cl-defun rat-kingdom-naur-begin (space repo role &key topic agent model)
  "Start a naur run in ROLE in SPACE for the registered repository REPO.
ROLE is a symbol or string of `rat-kingdom-naur-roles'.  TOPIC, AGENT
and MODEL are as for `rat-kingdom-consul-begin'.  Signal a
`user-error' if naur.el is not available.  Return the run's id."
  (let ((role (rat-kingdom-naur--role role)))
    (rat-kingdom-naur--require-available (format "Starting a %s run" role))
    (rat-kingdom-consul-begin space repo :role role :topic topic
                              :agent agent :model model
                              :instructions 'rat-kingdom-naur-instructions)))

(rat-kingdom-king--deftool "naur_start"
    "Start a naur session: a rat in one registered repository that works \
with the user, directly, in its own buffer, on the theory of the project \
(naur.el). The role naur designs forward from theory to code with the \
owner; naur-survey writes down the theory of existing code with the owner; \
naur-explore helps a newcomer learn the codebase. You do not drive it, \
review it or relay messages to it. Its commits become a story for you to \
review when it is dismissed with consul_dismiss. Start one when the user \
asks for one. It needs naur.el."
    '((:name "repo" :type string :description "The repository's name.")
      (:name "role" :type string
       :description "naur, naur-survey or naur-explore.")
      (:name "topic" :type string :optional t
       :description "What the user wants to work on, in a line.")
      (:name "agent" :type string :optional t
       :description "The agent it runs, claude or codex. Default the \
configured :agents :consul for the repository."))
  (let ((id (rat-kingdom-naur-begin space (arg 'repo) (arg 'role)
                                    :topic (arg 'topic) :agent (arg 'agent))))
    (unless (memq space rat-kingdom-reaction--running)
      (rat-kingdom-reaction-run space))
    (rat-kingdom-consul-start-answer space id)))

;;;###autoload
(defun rat-kingdom-naur-start (repo role &optional topic)
  "Start a naur run in ROLE for REPO, and show its buffer.
ROLE is `naur', `naur-survey' or `naur-explore'; see
`rat-kingdom-naur-roles'.  TOPIC, if not empty, is what you want to
work on.  End the run with `rat-kingdom-consul-dismiss'.  This needs
naur.el."
  (interactive
   (progn
     (rat-kingdom-naur--require-available "rat-kingdom-naur-start")
     (let ((names (mapcar (lambda (repo) (plist-get repo :name))
                          (rat-kingdom-repo-list (rat-kingdom-space-default)))))
       (unless names
         (user-error "Register a repository first: M-x rat-kingdom-add-repo"))
       (list (completing-read "Repository: " names nil t)
             (intern (completing-read "Role: "
                                      (mapcar #'symbol-name
                                              rat-kingdom-naur-roles)
                                      nil t nil nil "naur"))
             (read-string "Topic (may be empty): ")))))
  (rat-kingdom-naur--require-available "rat-kingdom-naur-start")
  (unless rat-kingdom-mode
    (rat-kingdom-mode 1))
  (let* ((space (rat-kingdom-space-default))
         (id (rat-kingdom-naur-begin space repo role :topic topic)))
    (rat-kingdom-reaction-run space)
    (if-let* ((buffer (rat-kingdom-consul--buffer id)))
        (pop-to-buffer buffer)
      (message "Started the %s %s, but it has no buffer: %s"
               (rat-kingdom-naur--role role)
               (rat-kingdom-run-label (rat-kingdom-run-get space id))
               (or (plist-get (rat-kingdom-run-get space id) :error)
                   "no reason was recorded")))
    id))

(rat-kingdom-naur--load)
(rat-kingdom-naur-register-tools)

(provide 'rat-kingdom-naur)
;;; rat-kingdom-naur.el ends here
