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
;;   recording facts, read_doc and note_fact;
;; - turns on `naur-focus-mode' when `rat-kingdom-mode' turns on, so
;;   that naur knows where the user is looking.
;;
;; The roles' lifecycle and their start command are not here.

;;; Code:

(require 'cl-lib)
(require 'rat-kingdom-space)
(require 'rat-kingdom-mcp)
(require 'rat-kingdom-run)
(require 'rat-kingdom-git)
(require 'rat-kingdom-fact)
(require 'rat-kingdom-doc)

(declare-function naur-tool-specs "naur-tools" ())
(declare-function naur-focus-mode "naur-focus" (&optional arg))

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

(rat-kingdom-naur--load)
(rat-kingdom-naur-register-tools)

(provide 'rat-kingdom-naur)
;;; rat-kingdom-naur.el ends here
