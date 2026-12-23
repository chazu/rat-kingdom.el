;;; rat-kingdom-agent-shell.el --- Run agents in agent-shell -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chaz Straney

;; Author: Chaz Straney <chaz.straney@gmail.com>
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is not part of GNU Emacs.

;;; Commentary:

;; The backend that runs each agent as an agent-shell buffer, which
;; speaks the Agent Client Protocol to Claude Code or to Codex.  Every
;; use of an agent-shell or shell-maker internal, such as
;; `agent-shell--start' and `agent-shell--state', is in this file.
;; Other files, such as the agent view's store, use agent-shell's public
;; functions and the helpers here.
;;
;; agent-shell is not a dependency of the package.  It is loaded when the
;; first agent is started, and that fails with a clear error without it.
;; agent-shell-anthropic or agent-shell-openai is loaded only when an
;; agent of its kind is started.
;;
;; Which agent a run gets is its `:agent', the name of an agent kind:
;; "claude" or "codex" built in, more with
;; `rat-kingdom-agent-shell-define-agent'.  A run that names none, such as
;; the king's, gets Claude Code.  A story's workers run the agent the
;; story was started with, `rat-kingdom-default-agent' unless it named
;; one.  A worker or foreman that runs Claude Code runs the model its
;; story was started with, else `rat-kingdom-worker-model', else
;; agent-shell's default; the king always runs agent-shell's default.  Codex runs in its full-access mode, approval policy never and
;; no sandbox, the equivalent of `codex --yolo'.
;;
;; Each run's shell is given the rat-kingdom tool endpoint with the run's
;; own token, ahead of the servers in `agent-shell-mcp-servers'.  Requests
;; to use rat-kingdom's tools are approved without asking.
;;
;; No agent rat-kingdom starts can push, in three layers (DESIGN.md,
;; section 12):
;;
;; 1. The agent's process gets Git configuration in its environment,
;;    through GIT_CONFIG_COUNT, that rewrites every push URL to one Git
;;    cannot use.  This holds whatever the agent's permission mode, and
;;    `git push --no-verify' too.  Nothing is written to any Git config
;;    file, so the user's own pushes are not affected.  It is the same
;;    for every agent kind, and for Codex it is the only layer.
;; 2. The session is started with Claude tool rules that deny `git push'
;;    and `gh'.  Deny rules apply in every permission mode.  Only
;;    Claude's adapter reads them.
;; 3. A permission request to run such a command is refused here,
;;    before any other responder sees it.  Codex in full-access mode
;;    never asks.
;;
;; The king alone may use gh, for everything but merging a pull request:
;; its rules, `rat-kingdom-agent-shell-king-denied-tools', and layer 3
;; deny only `git push' and gh's merges.  Layer 1 is the same for it.
;;
;; Pushing is left to the king's `publish' tool, which runs Git in Emacs
;; itself (rat-kingdom-git.el).  For reading GitHub, the other agents
;; are given bin/rk-gh-read on their PATH: it runs gh only for an
;; explicit list of read-only subcommands, such as `pr view', and
;; refuses all others.
;;
;; Stopping an agent kills its buffer, and with it Claude Code's process,
;; so Claude Code's own SessionEnd hooks never run for it.  In their
;; place `rat-kingdom-agent-shell-session-end-command' is started,
;; detached, with the session's transcript file.
;;
;; In the king's shell and in the shells of consuls, each doc id that
;; names a live doc is a button that opens the doc
;; (`rat-kingdom-doc-links-mode', in rat-kingdom-docs.el).

;;; Code:

(require 'cl-lib)
(require 'map)
(require 'seq)
(require 'rat-kingdom-space)
(require 'rat-kingdom-mcp)

(defvar agent-shell-mcp-servers)
(defvar agent-shell-cwd-function)
(defvar agent-shell-prefer-viewport-interaction)
(defvar agent-shell-permission-responder-function)
(defvar agent-shell--state)
(declare-function agent-shell--start "agent-shell")
(declare-function agent-shell-insert "agent-shell")
(declare-function agent-shell-subscribe-to "agent-shell")
(declare-function agent-shell--resolve-session-mode-name "agent-shell")
(declare-function agent-shell--send-permission-response "agent-shell")
(declare-function shell-maker-busy "shell-maker")
(declare-function agent-shell-anthropic-make-claude-code-config
                  "agent-shell-anthropic")
(declare-function agent-shell-openai-make-codex-config "agent-shell-openai")
(declare-function rat-kingdom-run-exited "rat-kingdom-run")
(declare-function rat-kingdom-run-update "rat-kingdom-run")
(declare-function rat-kingdom-run-label "rat-kingdom-run")
(autoload 'rat-kingdom-doc-links-mode "rat-kingdom-docs")
(defvar rat-kingdom-run-idle-functions)
(defvar rat-kingdom-run-buffer-id)

(defun rat-kingdom-agent-shell--servers (token)
  "Return the MCP servers for a run holding TOKEN.
The rat-kingdom endpoint comes first, then the user's own servers."
  (cons `((name . ,rat-kingdom-mcp-server-name)
          (type . "http")
          (headers . [])
          (url . ,(rat-kingdom-mcp-url token)))
        (seq-remove (lambda (server)
                      (equal (alist-get 'name server)
                             rat-kingdom-mcp-server-name))
                    (bound-and-true-p agent-shell-mcp-servers))))

(defun rat-kingdom-agent-shell--approve (permission)
  "Approve PERMISSION if it asks to use a rat-kingdom tool.
Return non-nil if it was answered."
  (let ((title (format "%s" (map-elt (map-elt permission :tool-call) :title))))
    (when (string-search (format "mcp__%s__" rat-kingdom-mcp-server-name) title)
      (when-let* ((choice (seq-find
                           (lambda (option)
                             (equal (map-elt option :kind) "allow_once"))
                           (map-elt permission :options))))
        (funcall (map-elt permission :respond) (map-elt choice :option-id))
        t))))

;;;; Agent kinds

(defcustom rat-kingdom-default-agent 'claude
  "The agent a story's workers run when the story names none.
A name from `rat-kingdom-agent-shell-agents': `claude' for Claude Code
or `codex' for OpenAI Codex, in full-access mode.  It is read when a
story starts, and the story keeps the agent it was given.  The king is
always Claude Code."
  :type '(choice (const :tag "Claude Code" claude)
                 (const :tag "Codex, in full-access mode" codex)
                 (symbol :tag "Another defined agent kind"))
  :group 'rat-kingdom)

(defcustom rat-kingdom-worker-model nil
  "The Claude model id the workers run, or nil for agent-shell's default.
An id such as \"claude-opus-5-5\".  It applies to the workers and
foremen that run the `claude' agent kind only: other kinds, such as
Codex, are left alone, and the king is never affected.  A story
started with a model of its own runs that model instead."
  :type '(choice (const :tag "The agent-shell default" nil)
                 (string :tag "Model id"))
  :group 'rat-kingdom)

(defconst rat-kingdom-agent-shell-fallback-agent "claude"
  "The agent of a run that names none.
That is the king's, and any run recorded before agents could be chosen.")

(defconst rat-kingdom-agent-shell-codex-mode "agent-full-access"
  "The codex-acp session mode Codex runs in: approval never, no sandbox.
It is what `codex --yolo' does.  codex-acp's other modes are
read-only, workspace-write and agent.")

(defconst rat-kingdom-agent-shell-builtin-agents
  '((claude . rat-kingdom-agent-shell-claude-config)
    (codex . rat-kingdom-agent-shell-codex-config))
  "The agent kinds built in, as an alist from name to config function.
Each function takes no arguments and returns an agent-shell config.")

(defvar rat-kingdom-agent-shell--defined-agents nil
  "Agent kinds defined by `rat-kingdom-agent-shell-define-agent'.
An alist like `rat-kingdom-agent-shell-builtin-agents', whose entries
come before, and hide, built-in ones of the same name.")

(defun rat-kingdom-agent-shell-define-agent (name function)
  "Define the agent kind NAME, a symbol, whose config FUNCTION returns.
FUNCTION takes no arguments and returns an agent-shell config, such as
`agent-shell-anthropic-make-claude-code-config' does.  A kind of the
same name, built in or defined before, is replaced."
  (setf (alist-get name rat-kingdom-agent-shell--defined-agents) function)
  name)

(defun rat-kingdom-agent-shell-agents ()
  "Return every agent kind, as an alist from name to config function.
Defined kinds come first; a built-in one they replace is left out."
  (append rat-kingdom-agent-shell--defined-agents
          (cl-remove-if (lambda (entry)
                          (assq (car entry)
                                rat-kingdom-agent-shell--defined-agents))
                        rat-kingdom-agent-shell-builtin-agents)))

(defun rat-kingdom-agent-names ()
  "Return the names of the agent kinds, as strings."
  (mapcar (lambda (entry) (symbol-name (car entry)))
          (rat-kingdom-agent-shell-agents)))

(defun rat-kingdom-agent-name (agent)
  "Return the agent AGENT, a string or symbol, as a known agent's name.
Nil and the empty string mean `rat-kingdom-default-agent'.  Signal an
error naming the known agents if there is no such agent."
  (let ((name (format "%s" (if (or (null agent) (equal agent ""))
                               rat-kingdom-default-agent
                             agent))))
    (if (member name (rat-kingdom-agent-names))
        name
      (error "There is no agent called %s; there are: %s"
             name (string-join (rat-kingdom-agent-names) ", ")))))

(defun rat-kingdom-agent-shell--override (config &rest pairs)
  "Return CONFIG with the entries of the property list PAIRS set.
CONFIG is an agent config, an alist; it is not changed."
  (let ((keys (cl-loop for (key) on pairs by #'cddr collect key)))
    (append (cl-loop for (key value) on pairs by #'cddr
                     collect (cons key value))
            (cl-remove-if (lambda (entry) (memq (car-safe entry) keys))
                          config))))

(defun rat-kingdom-agent-shell-claude-config ()
  "Return the agent-shell config for Claude Code."
  (require 'agent-shell-anthropic)
  (agent-shell-anthropic-make-claude-code-config))

(defun rat-kingdom-agent-shell-codex-config ()
  "Return the agent-shell config for Codex, in full-access mode.
The session is put in `rat-kingdom-agent-shell-codex-mode' twice over:
the config's default session mode is it, which agent-shell sets once
the session is up, and the client's environment has INITIAL_AGENT_MODE
set to it, which codex-acp reads when it makes, loads or resumes a
session.  `agent-shell-openai-default-session-mode-id' is left alone."
  (require 'agent-shell-openai)
  (let* ((config (agent-shell-openai-make-codex-config))
         (maker (map-elt config :client-maker)))
    (rat-kingdom-agent-shell--override
     config
     :default-session-mode-id (lambda () rat-kingdom-agent-shell-codex-mode)
     :client-maker
     (lambda (buffer)
       (let ((client (funcall maker buffer)))
         (setf (map-elt client :environment-variables)
               (cons (concat "INITIAL_AGENT_MODE="
                             rat-kingdom-agent-shell-codex-mode)
                     (map-elt client :environment-variables)))
         client)))))

(defun rat-kingdom-agent-shell-config (agent)
  "Return the agent-shell config of the agent kind AGENT, a name.
Nil means `rat-kingdom-agent-shell-fallback-agent'."
  (let* ((name (intern (rat-kingdom-agent-name
                        (or agent rat-kingdom-agent-shell-fallback-agent))))
         (function (alist-get name (rat-kingdom-agent-shell-agents))))
    (funcall function)))

;;;; Keeping agents from pushing

(defconst rat-kingdom-agent-shell-push-block "rat-kingdom-refuses-to-push::"
  "What every push URL in an agent's session is rewritten to begin with.
Git reads the part before \"::\" as the name of a remote helper,
git-remote-rat-kingdom-refuses-to-push, which does not exist, so the
push fails and the error names rat-kingdom.  No path is involved, so
no relative remote can make the rewritten URL point somewhere real.")

(defconst rat-kingdom-agent-shell-push-prefixes
  '("https://" "http://" "ssh://" "git+ssh://" "ssh+git://" "git://"
    "file://" "git@" "/" "./" "../" "~" "")
  "The URL prefixes whose pushes are rewritten in an agent's session.
The empty prefix alone matches every URL, host:path forms and relative
paths included.  The others are kept in case a Git ignores an empty
one.  Git does not rewrite the URL of a remote with an explicit
pushurl; layers 2 and 3 cover that case.")

(defconst rat-kingdom-agent-shell-denied-tools
  ["Bash(git push:*)" "Bash(git -C * push:*)" "Bash(gh:*)"]
  "Claude tool rules every agent's session but the king's is started with.
They are denied.  Deny rules apply in every permission mode, bypass
included.  The king's are `rat-kingdom-agent-shell-king-denied-tools'.")

(defcustom rat-kingdom-agent-shell-king-denied-tools
  '("Bash(git push:*)" "Bash(git -C * push:*)"
    "Bash(gh pr merge:*)" "Bash(gh * pr merge:*)"
    "Bash(gh api *merge*)" "Bash(gh api *Merge*)")
  "Claude tool rules the king's session is started with as denied.
The other agents' sessions get `rat-kingdom-agent-shell-denied-tools',
which denies gh altogether.  The king may use gh, but not merge a pull
request with it, and not push with git: it pushes only through its
`publish' tool.

The rules are Claude Code's Bash rules, in which `*' matches any
text, spaces included, anywhere in the rule, and a trailing `:*' is
the same as a trailing ` *', which also matches the bare command.
\"Bash(gh * pr merge:*)\" catches options before `pr', as in `gh -R
o/r pr merge'.  The `gh api' rules catch the REST endpoint
pulls/N/merge, and GraphQL's mergePullRequest and
enablePullRequestAutoMerge; there are two, in case Claude Code
matches with case.

Changes apply to the king's next session."
  :type '(repeat string)
  :group 'rat-kingdom)

(defun rat-kingdom-agent-shell--king-p (run)
  "Return non-nil if RUN is the king's."
  (equal (format "%s" (plist-get run :role)) "king"))

(defun rat-kingdom-agent-shell-bin-directory ()
  "Return the package's bin directory, which holds rk-gh-read, or nil.
rk-gh-read runs gh for read-only queries only, so that agents, denied
gh, can still read pull requests, issues and CI runs.  The directory
is looked for beside the file this function was loaded from, and
beside the source rat-kingdom-agent-shell.el on `load-path', each
with symbolic links followed, since a package manager may build the
package elsewhere and link only its Lisp files there."
  (cl-loop for file in (list (symbol-file 'rat-kingdom-agent-shell-bin-directory
                                          'defun)
                             (locate-library "rat-kingdom-agent-shell.el" t))
           for directory = (and file
                                (expand-file-name
                                 "bin" (file-name-directory (file-truename file))))
           when (and directory
                     (file-executable-p (expand-file-name "rk-gh-read" directory)))
           return directory))

(defun rat-kingdom-agent-shell-environment-entries (run-id &optional environment)
  "Return the variables an agent's session for RUN-ID adds to ENVIRONMENT.
ENVIRONMENT is a list like `process-environment', which it defaults
to.  The variables are, first, GIT_CONFIG_COUNT and the
GIT_CONFIG_KEY_n and GIT_CONFIG_VALUE_n pairs that make Git rewrite
every push URL to `rat-kingdom-agent-shell-push-block'.  They are
numbered after the pairs ENVIRONMENT already has, which are kept.
Then GH_PROMPT_DISABLED, and RAT_KINGDOM_RUN with RUN-ID, so that
tools can tell they run in a managed session.  Last, PATH, with
`rat-kingdom-agent-shell-bin-directory' put before ENVIRONMENT's PATH,
so that the agent finds rk-gh-read; it is left out if there is no
such directory."
  (let* ((environment (or environment process-environment))
         (given (getenv-internal "GIT_CONFIG_COUNT" environment))
         (index (if (and given (string-match-p "\\`[0-9]+\\'" given))
                    (string-to-number given)
                  0))
         (bin (rat-kingdom-agent-shell-bin-directory))
         (path (getenv-internal "PATH" environment))
         (pairs nil))
    (dolist (prefix rat-kingdom-agent-shell-push-prefixes)
      (push (format "GIT_CONFIG_KEY_%d=url.%s%s.pushInsteadOf"
                    index rat-kingdom-agent-shell-push-block prefix)
            pairs)
      (push (format "GIT_CONFIG_VALUE_%d=%s" index prefix) pairs)
      (cl-incf index))
    (append (list (format "GIT_CONFIG_COUNT=%d" index)
                  "GH_PROMPT_DISABLED=1"
                  (format "RAT_KINGDOM_RUN=%s" run-id))
            (nreverse pairs)
            (and bin
                 (list (concat "PATH=" (directory-file-name bin)
                               (and path (not (string-empty-p path))
                                    (concat path-separator path))))))))

(defun rat-kingdom-agent-shell-environment (run-id &optional environment)
  "Return ENVIRONMENT as an agent's session for RUN-ID sees it.
ENVIRONMENT defaults to `process-environment'.  See
`rat-kingdom-agent-shell-environment-entries'."
  (let ((environment (or environment process-environment)))
    (append (rat-kingdom-agent-shell-environment-entries run-id environment)
            environment)))

(defun rat-kingdom-agent-shell--session-meta (meta &optional king)
  "Return the session META with `rat-kingdom-agent-shell-denied-tools' added.
If KING is non-nil, it is the king's session, which gets
`rat-kingdom-agent-shell-king-denied-tools' instead.  META is an agent
config's `:session-meta'; it is not changed.  The rules go to
`_meta.claudeCode.options.disallowedTools', which Claude's ACP adapter
hands to Claude Code."
  (let* ((claude (alist-get 'claudeCode meta))
         (options (alist-get 'options claude))
         (denied (seq-uniq (append (alist-get 'disallowedTools options)
                                   (if king
                                       rat-kingdom-agent-shell-king-denied-tools
                                     rat-kingdom-agent-shell-denied-tools)
                                   nil))))
    (cons (cons 'claudeCode
                (cons (cons 'options
                            (cons (cons 'disallowedTools (vconcat denied))
                                  (cl-remove 'disallowedTools options :key #'car)))
                      (cl-remove 'options claude :key #'car)))
          (cl-remove 'claudeCode meta :key #'car))))

(defun rat-kingdom-agent-shell--guard (config run-id &optional king)
  "Return the agent CONFIG with the push guards for RUN-ID.
Its client is given `rat-kingdom-agent-shell-environment-entries' as
environment variables, which the client's process is started with,
and its session meta the denied tools, the king's if KING is non-nil;
see `rat-kingdom-agent-shell--session-meta'.  CONFIG is not changed.
It is the same for every agent kind: a Codex session's meta carries
the Claude rules too, which codex-acp ignores."
  (let ((maker (map-elt config :client-maker)))
    (append
     (list (cons :client-maker
                 (lambda (buffer)
                   (let* ((client (funcall maker buffer))
                          (own (map-elt client :environment-variables)))
                     (setf (map-elt client :environment-variables)
                           (append (rat-kingdom-agent-shell-environment-entries
                                    run-id (append own process-environment))
                                   own))
                     client)))
           (cons :session-meta (rat-kingdom-agent-shell--session-meta
                                (map-elt config :session-meta) king)))
     (cl-remove-if (lambda (entry)
                     (memq (car-safe entry) '(:client-maker :session-meta)))
                   config))))

(defun rat-kingdom-agent-shell--shell-commands (text)
  "Split the shell TEXT, roughly, into simple commands.
Return a list of commands, each a list of words.  Quotes and
backslashes are honoured.  A newline, `;', `&', `|', a parenthesis, a
backquote and `$(' end a command."
  (let ((commands nil) (words nil) (word nil) (started nil) (quote nil)
        (i 0) (n (length text)))
    (cl-flet* ((end-word ()
                 (when started
                   (push (concat (nreverse word)) words)
                   (setq word nil started nil)))
               (end-command ()
                 (end-word)
                 (when words
                   (push (nreverse words) commands)
                   (setq words nil))))
      (while (< i n)
        (let ((c (aref text i)))
          (cond
           ((eq quote ?\')
            (if (eq c ?\') (setq quote nil) (push c word)))
           ((eq quote ?\")
            (cond ((eq c ?\") (setq quote nil))
                  ((and (eq c ?\\) (< (1+ i) n))
                   (cl-incf i)
                   (push (aref text i) word))
                  (t (push c word))))
           ((memq c '(?\' ?\")) (setq quote c started t))
           ((eq c ?\\)
            (cl-incf i)
            (when (< i n)
              (push (aref text i) word)
              (setq started t)))
           ((memq c '(?\s ?\t)) (end-word))
           ((memq c '(?\n ?\; ?& ?| ?\( ?\) ?`)) (end-command))
           ((and (eq c ?$) (< (1+ i) n) (eq (aref text (1+ i)) ?\())
            (end-command)
            (cl-incf i))
           (t (push c word) (setq started t))))
        (cl-incf i))
      (end-command))
    (nreverse commands)))

(defconst rat-kingdom-agent-shell--prefix-words
  '("env" "sudo" "doas" "command" "builtin" "exec" "nohup" "time" "nice"
    "timeout" "xargs" "then" "do" "else" "if" "elif" "while" "until" "!" "{")
  "Words that can come before the name of the command a shell runs.")

(defconst rat-kingdom-agent-shell--git-options-with-argument
  '("-C" "-c" "--git-dir" "--work-tree" "--namespace" "--super-prefix"
    "--config-env")
  "Git's global options that take the next word as their argument.")

(defun rat-kingdom-agent-shell--git-pushes-p (words)
  "Return non-nil if WORDS, the arguments after `git', run a push."
  (while (and words (string-prefix-p "-" (car words)))
    (when (member (car words) rat-kingdom-agent-shell--git-options-with-argument)
      (pop words))
    (pop words))
  (member (car words) '("push" "send-pack")))

(defun rat-kingdom-agent-shell--gh-merges-p (words)
  "Return non-nil if WORDS, the arguments after `gh', merge a pull request.
That is `pr merge', with options before either word, or `api' with
\"merge\", in any case, in one of its arguments, as the REST endpoint
pulls/N/merge and GraphQL's mergePullRequest have it."
  (cl-flet ((skip-options ()
              (while (and words (string-prefix-p "-" (car words)))
                (when (member (car words) '("-R" "--repo"))
                  (pop words))
                (pop words))))
    (skip-options)
    (pcase (pop words)
      ("pr" (skip-options) (equal (car words) "merge"))
      ("api" (let ((case-fold-search t))
               (seq-some (lambda (word) (string-match-p "merge" word))
                         words))))))

(defun rat-kingdom-agent-shell--gh-makes-refs-p (words)
  "Return non-nil if WORDS, the arguments after `gh', can make a ref.
That is `release create' (or its alias `new') without `--verify-tag',
which makes the tag on GitHub if it does not exist, with options before
either word, or `api' with \"git/refs\" or \"git/tags\", in any
case, in one of its arguments."
  (cl-flet ((skip-options ()
              (while (and words (string-prefix-p "-" (car words)))
                (when (member (car words) '("-R" "--repo"))
                  (pop words))
                (pop words))))
    (skip-options)
    (pcase (pop words)
      ("release" (skip-options)
       (and (member (car words) '("create" "new"))
            (not (seq-some (lambda (word)
                             (member word '("--verify-tag" "--verify-tag=true")))
                           (cdr words)))))
      ("api" (let ((case-fold-search t))
               (seq-some (lambda (word)
                           (string-match-p "git/\\(refs\\|tags\\)" word))
                         words))))))

(defun rat-kingdom-agent-shell--publishes-p (words depth &optional king)
  "Return non-nil if the simple command WORDS pushes or runs gh.
DEPTH is how many shells deep WORDS is.  If KING is non-nil, gh counts
only if it merges a pull request or can make a ref; see
`rat-kingdom-agent-shell--gh-merges-p' and
`rat-kingdom-agent-shell--gh-makes-refs-p'."
  (let ((all words))
    ;; Skip assignments, and the words that come before a command's name.
    (while (and words
                (or (string-match-p "\\`[A-Za-z_][A-Za-z0-9_]*=" (car words))
                    (member (car words) rat-kingdom-agent-shell--prefix-words)
                    (and (not (eq words all))
                         (string-match-p "\\`\\(-.*\\|[0-9.]+[smhd]?\\)\\'"
                                         (car words)))))
      (pop words))
    (let ((name (and words (file-name-nondirectory (car words)))))
      (or (and (equal name "gh")
               (or (not king)
                   (rat-kingdom-agent-shell--gh-merges-p (cdr words))
                   (rat-kingdom-agent-shell--gh-makes-refs-p (cdr words))))
          ;; git anywhere, so that `xargs -n1 git push' is seen too.
          (cl-loop for tail on all
                   thereis (and (equal (file-name-nondirectory (car tail)) "git")
                                (rat-kingdom-agent-shell--git-pushes-p
                                 (cdr tail))))
          (and (member name '("sh" "bash" "zsh" "dash" "ksh"))
               (cl-loop for tail on (cdr words)
                        thereis (and (string-match-p "\\`-[[:alpha:]]*c[[:alpha:]]*\\'"
                                                     (car tail))
                                     (cadr tail)
                                     (rat-kingdom-agent-shell-publishing-command-p
                                      (cadr tail) (1+ depth) king))))
          (and (equal name "eval")
               (rat-kingdom-agent-shell-publishing-command-p
                (string-join (cdr words) " ") (1+ depth) king))))))

(defun rat-kingdom-agent-shell-publishing-command-p (text &optional depth king)
  "Return non-nil if the shell command TEXT would push or run gh.
This is a guard, not a parser: it sees `git push' with Git's global
options before it, after `cd x &&', in a pipe, in `$(...)', and in
`sh -c'.  DEPTH is how many shells deep TEXT is.  If KING is non-nil,
TEXT is the king's, and gh counts only if it merges a pull request or
can make a ref; see `rat-kingdom-agent-shell--gh-merges-p' and
`rat-kingdom-agent-shell--gh-makes-refs-p'."
  (let ((depth (or depth 0)))
    (and (< depth 4)
         (or (cl-some (lambda (words)
                        (rat-kingdom-agent-shell--publishes-p words depth king))
                      (rat-kingdom-agent-shell--shell-commands text))
             ;; A command substituted inside double quotes.
             (let ((start 0) (found nil))
               (while (and (not found)
                           (string-match "\\$(\\|`" text start))
                 (setq start (match-end 0))
                 (setq found (when-let* ((words (car (rat-kingdom-agent-shell--shell-commands
                                                      (substring text start)))))
                               (rat-kingdom-agent-shell--publishes-p
                                words (1+ depth) king))))
               found)))))

(defun rat-kingdom-agent-shell--command (permission)
  "Return the shell command PERMISSION asks to run, or nil."
  (let* ((call (map-elt permission :tool-call))
         (input (map-elt call :raw-input))
         (command (and (mapp input)
                       (or (map-elt input 'command) (map-elt input "command")))))
    (cond ((stringp command) command)
          ((equal (map-elt call :kind) "execute")
           (format "%s" (or (map-elt call :title) ""))))))

(defun rat-kingdom-agent-shell--refuse (permission &optional king)
  "Refuse PERMISSION if it asks to run a command that pushes or runs gh.
If KING is non-nil, it is the king's, and a gh command is refused only
if it merges a pull request or can make a ref.  Return `refused' if it
was refused,
`unanswered' if it should have been but offers no way to refuse, and
nil if it is none of these."
  (when-let* ((command (rat-kingdom-agent-shell--command permission))
              ((rat-kingdom-agent-shell-publishing-command-p command 0 king)))
    (let* ((options (map-elt permission :options))
           (choice (or (seq-find (lambda (option)
                                   (equal (map-elt option :kind) "reject_once"))
                                 options)
                       (seq-find (lambda (option)
                                   (string-prefix-p
                                    "reject" (format "%s" (map-elt option :kind))))
                                 options))))
      (if (not choice)
          'unanswered
        (funcall (map-elt permission :respond) (map-elt choice :option-id))
        'refused))))

(defun rat-kingdom-agent-shell--respond (permission previous &optional king)
  "Answer PERMISSION in a rat-kingdom session, or leave it to PREVIOUS.
A command that pushes or runs gh is refused, or in the king's session,
KING non-nil, one that pushes or merges with gh; a rat-kingdom tool is
approved.  Anything else goes to PREVIOUS, the responder the session
had before, if it is a function.  Return non-nil if it was answered."
  (pcase (rat-kingdom-agent-shell--refuse permission king)
    ('refused t)
    ;; Show it to the user rather than let another responder approve it.
    ('unanswered nil)
    (_ (or (rat-kingdom-agent-shell--approve permission)
           (and (functionp previous)
                (funcall previous permission))))))

(defun rat-kingdom-agent-shell--buffer-name (run)
  "Return the name for the shell buffer of RUN.
A rat's starts with its role and has its name and id, as \"rat
Pip-3a9c (S-3a9c.1)\"; see `rat-kingdom-run-label'.  So does a run's in
a conversational role (`rat-kingdom-consul-role-p').  The king's is its
id."
  (if (or (member (plist-get run :role) '("rat" "researcher" "foreman"))
          (rat-kingdom-consul-role-p (plist-get run :role)))
      (format "%s %s" (plist-get run :role) (rat-kingdom-run-label run))
    (plist-get run :id)))

(defun rat-kingdom-agent-shell--model (run)
  "Return the Claude model id RUN is to run, or nil for the default.
It is RUN's `:model', the model of its story, or else
`rat-kingdom-worker-model'.  It is nil for the king's run and for a
run whose agent kind is not `claude'."
  (let ((model (seq-find (lambda (model)
                           (and (stringp model) (not (string-empty-p model))))
                         (list (plist-get run :model)
                               rat-kingdom-worker-model))))
    (and model
         (not (equal (format "%s" (plist-get run :role)) "king"))
         (equal (rat-kingdom-agent-name
                 (or (plist-get run :agent)
                     rat-kingdom-agent-shell-fallback-agent))
                "claude")
         model)))

(defun rat-kingdom-agent-shell-run-config (run token)
  "Return the agent config for RUN, whose tool endpoint token is TOKEN.
It is the config of RUN's `:agent', with the push guards, the king's
if RUN is the king's, the run's buffer name and its MCP servers.  A
worker's or foreman's Claude Code is given its model, if one is
chosen; see `rat-kingdom-agent-shell--model'."
  (let ((config (rat-kingdom-agent-shell--override
                 (rat-kingdom-agent-shell--guard
                  (rat-kingdom-agent-shell-config (plist-get run :agent))
                  (plist-get run :id)
                  (rat-kingdom-agent-shell--king-p run))
                 :buffer-name (rat-kingdom-agent-shell--buffer-name run)
                 :mcp-servers (rat-kingdom-agent-shell--servers token))))
    (if-let* ((model (rat-kingdom-agent-shell--model run)))
        (rat-kingdom-agent-shell--override
         config :default-model-id (lambda () model))
      config)))

(defun rat-kingdom-agent-shell-doc-links-p (run)
  "Return non-nil if the shell of RUN shows doc ids as buttons.
That is the king's shell and the shell of a run in a conversational
role, such as a consul (`rat-kingdom-consul-role-p').  See
`rat-kingdom-doc-links-mode'."
  (or (rat-kingdom-agent-shell--king-p run)
      (rat-kingdom-consul-role-p (plist-get run :role))))

(defun rat-kingdom-agent-shell-start (run prompt)
  "Start an agent-shell for RUN, send it PROMPT and return its buffer.
The agent is RUN's `:agent'; see `rat-kingdom-agent-shell-config'.  If
RUN has `:resume', take that session up again, with the same agent."
  (unless (require 'agent-shell nil t)
    (error "Starting an agent needs the agent-shell package"))
  (let* ((id (plist-get run :id))
         (worktree (file-name-as-directory (plist-get run :worktree)))
         (token (rat-kingdom-mcp-grant id (intern (plist-get run :role))))
         (king (rat-kingdom-agent-shell--king-p run))
         (config (rat-kingdom-agent-shell-run-config run token))
         (buffer (with-temp-buffer
                   (setq default-directory worktree)
                   (let ((agent-shell-cwd-function (lambda () worktree)))
                     (if-let* ((session (plist-get run :resume)))
                         (agent-shell--start :config config :no-focus t
                                             :new-session t
                                             :session-id session)
                       (agent-shell--start :config config :no-focus t
                                           :new-session t
                                           :session-strategy 'new)))))
         (sent nil))
    (with-current-buffer buffer
      (setq-local rat-kingdom-run-buffer-id id)
      (when (rat-kingdom-agent-shell-doc-links-p run)
        (rat-kingdom-doc-links-mode 1))
      (let ((previous (bound-and-true-p
                       agent-shell-permission-responder-function)))
        (setq-local agent-shell-permission-responder-function
                    (lambda (permission)
                      (rat-kingdom-agent-shell--respond permission
                                                        previous king)))))
    (agent-shell-subscribe-to
     :shell-buffer buffer :event 'prompt-ready
     :on-event
     (lambda (_event)
       (unless sent
         (setq sent t)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (when-let* ((session (map-nested-elt agent-shell--state
                                                  '(:session :id))))
               (rat-kingdom-run-update (rat-kingdom-space-default) id
                                       :session-id session))
             (let ((agent-shell-prefer-viewport-interaction nil))
               (agent-shell-insert :text prompt :submit t :no-focus t
                                   :shell-buffer buffer)))))))
    (agent-shell-subscribe-to
     :shell-buffer buffer :event 'turn-complete
     :on-event (lambda (_event)
                 ;; Not from inside agent-shell's own handling of the turn.
                 (run-at-time 0 nil #'run-hook-with-args
                              'rat-kingdom-run-idle-functions id)))
    (agent-shell-subscribe-to
     :shell-buffer buffer :event 'clean-up
     :on-event (lambda (_event) (rat-kingdom-run-exited id)))
    buffer))

(defun rat-kingdom-agent-shell--input-pending-p ()
  "Return non-nil if the current shell has text typed but not sent."
  (when-let* ((process (get-buffer-process (current-buffer)))
              (mark (process-mark process))
              ((marker-position mark)))
    (not (string-blank-p
          (buffer-substring-no-properties mark (point-max))))))

(defun rat-kingdom-agent-shell-in-turn-p (buffer)
  "Return non-nil if shell-maker reports the shell in BUFFER as busy.
That is while the agent is in a turn.  A buffer that is gone is not
in a turn."
  (and (buffer-live-p buffer)
       (fboundp 'shell-maker-busy)
       (with-current-buffer buffer
         (ignore-errors (shell-maker-busy)))))

(defun rat-kingdom-agent-shell-busy-p (buffer)
  "Return non-nil if the agent in BUFFER is in a turn or has input not sent.
Input not sent is text the user has typed in BUFFER.  A buffer that is
gone is not busy."
  (and (buffer-live-p buffer)
       (or (rat-kingdom-agent-shell-in-turn-p buffer)
           (with-current-buffer buffer
             (rat-kingdom-agent-shell--input-pending-p)))))

(defun rat-kingdom-agent-shell-send (buffer text)
  "Give the agent in BUFFER TEXT as its next prompt.
Return non-nil if it was sent.  Nothing is sent, and nil is returned,
while the agent is in a turn, has no session yet, or the user has
typed something there that is not yet sent."
  (when (and (buffer-live-p buffer)
             (not (rat-kingdom-agent-shell-busy-p buffer)))
    (with-current-buffer buffer
      (when (map-nested-elt agent-shell--state '(:session :id))
        (let ((agent-shell-prefer-viewport-interaction nil))
          (agent-shell-insert :text text :submit t :no-focus t
                              :shell-buffer buffer))
        t))))

;;;; Reading and answering a shell
;;
;; For code that watches agent-shell buffers it did not start, such as
;; the agent view's store (rat-kingdom-agent-view-store.el).

(defun rat-kingdom-agent-shell-state (buffer)
  "Return the agent-shell state alist of BUFFER, or nil.
nil when BUFFER is dead or is not an agent-shell buffer."
  (and (buffer-live-p buffer)
       (local-variable-p 'agent-shell--state buffer)
       (buffer-local-value 'agent-shell--state buffer)))

(defun rat-kingdom-agent-shell-session-mode-name (mode-id modes)
  "Return the display name of session mode MODE-ID among MODES, or nil.
MODES is the `:modes' list of a shell's session.  nil when
agent-shell cannot resolve the name."
  (and (fboundp 'agent-shell--resolve-session-mode-name)
       (ignore-errors
         (agent-shell--resolve-session-mode-name mode-id modes))))

(defun rat-kingdom-agent-shell-send-permission-response
    (buffer request-id tool-call-id option-id)
  "Answer the permission request of the shell in BUFFER with OPTION-ID.
REQUEST-ID is the request's ACP id and TOOL-CALL-ID the tool call it
asks about.  The answer goes through BUFFER's own client and state."
  (let ((state (rat-kingdom-agent-shell-state buffer)))
    (with-current-buffer buffer
      (agent-shell--send-permission-response
       :client (map-elt state :client)
       :request-id request-id
       :option-id option-id
       :state state
       :tool-call-id tool-call-id))))

;;;; The session's transcript

(defcustom rat-kingdom-agent-shell-session-end-command
  '("cm" "hook" "session-end" "--transcript")
  "The command given a stopped agent's Claude Code transcript, or nil.
A list of a program and its arguments; the transcript's path is
appended as the last argument.  The command runs detached when an
agent is stopped, in the user's home directory, and is not waited
for.  It stands in for Claude Code's SessionEnd hooks, which do not
run when the agent's process is killed with its buffer.  Nothing
happens when the program is not found through the variable
`exec-path', or when no transcript is found.  nil turns this off."
  :type '(choice (const :tag "Off" nil)
                 (repeat :tag "Program and arguments" string))
  :group 'rat-kingdom)

(defun rat-kingdom-agent-shell-project-slug (directory)
  "Return the name Claude Code keeps DIRECTORY's transcripts under.
That is DIRECTORY made absolute, without a trailing slash, with every
character that is not a letter or a digit replaced by `-'."
  (replace-regexp-in-string "[^a-zA-Z0-9]" "-"
                            (directory-file-name
                             (expand-file-name directory))))

(defun rat-kingdom-agent-shell--transcript-root ()
  "Return the directory Claude Code keeps every project's transcripts in."
  (expand-file-name "projects"
                    (or (getenv "CLAUDE_CONFIG_DIR") "~/.claude")))

(defun rat-kingdom-agent-shell-transcript (buffer)
  "Return the Claude Code transcript of the agent in BUFFER, or nil.
The transcript is <session id>.jsonl under the project's slug in
`CLAUDE_CONFIG_DIR', or ~/.claude, where the session id is the ACP
session's and the project is BUFFER's directory.  Without a session id
it is the most recently modified transcript there.  nil when BUFFER is
dead or no such file exists."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let* ((directory (expand-file-name
                         (rat-kingdom-agent-shell-project-slug default-directory)
                         (rat-kingdom-agent-shell--transcript-root)))
             (session (map-nested-elt (bound-and-true-p agent-shell--state)
                                      '(:session :id)))
             (named (and session
                         (expand-file-name (concat session ".jsonl")
                                           directory))))
        (cond ((and named (file-regular-p named)) named)
              ((file-directory-p directory)
               (seq-reduce (lambda (newest file)
                             (if (or (null newest)
                                     (file-newer-than-file-p file newest))
                                 file
                               newest))
                           (directory-files directory t "\\.jsonl\\'" t)
                           nil)))))))

(defun rat-kingdom-agent-shell--end-session (buffer)
  "Give the transcript of the agent in BUFFER to the session-end command.
See `rat-kingdom-agent-shell-session-end-command'.  Nothing is run
when it is nil, its program is not found or there is no transcript,
and nothing that goes wrong is signalled, so that stopping the agent
cannot be held up."
  (condition-case err
      (when-let* ((command rat-kingdom-agent-shell-session-end-command)
                  ((executable-find (car command)))
                  (transcript (rat-kingdom-agent-shell-transcript buffer)))
        (let ((default-directory (expand-file-name "~/")))
          (apply #'call-process (car command) nil 0 nil
                 (append (cdr command) (list transcript)))))
    (error (message "rat-kingdom: session-end command not run: %s"
                    (error-message-string err)))))

(defun rat-kingdom-agent-shell-stop (buffer)
  "Stop the agent in BUFFER by killing the buffer.
Its transcript is given to the session-end command first."
  (when (buffer-live-p buffer)
    (rat-kingdom-agent-shell--end-session buffer)
    (let ((kill-buffer-query-functions nil))
      (kill-buffer buffer))))

(provide 'rat-kingdom-agent-shell)
;;; rat-kingdom-agent-shell.el ends here
