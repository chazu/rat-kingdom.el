;;; rat-kingdom-git.el --- Git, and the repositories in use -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chaz Straney

;; Author: Chaz Straney <chaz.straney@gmail.com>
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is not part of GNU Emacs.

;;; Commentary:

;; Short Git commands, run synchronously, and the registry of
;; repositories rat-kingdom works in.
;;
;; A registered repository is a `repo' tuple.  Registering one creates
;; its target branch, by default rk/integration, from HEAD, and its br
;; workspace, kept out of Git, if it has none (see rat-kingdom-task.el).
;; Finished work is merged into the target and nowhere else: the user's
;; checkout, index, stash and hooks are never touched.
;;
;; The one push is `rat-kingdom-git-publish', which the user, or the king
;; on the user's explicit request, calls to push one branch to one
;; remote.  `rat-kingdom-git-publish-tag' pushes one tag the same way,
;; after it checks a version tag against the version files at its
;; commit (`rat-kingdom-git-version-check').  Neither forces, and each
;; writes a `published' tuple as a receipt.  The branches rat-kingdom
;; makes are guarded, in the repository's Git configuration, from a
;; push that names no remote (`rat-kingdom-git-push-guard'), so that the
;; user does not push them by accident; `publish' names its remote, and
;; is not affected.
;;
;; Everything here returns quickly, except a push, which waits for the
;; remote.  A repository's own check is run as a separate process by
;; rat-kingdom-story.el.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'rat-kingdom-space)

(defcustom rat-kingdom-git-program "git"
  "The Git executable."
  :type 'string
  :group 'rat-kingdom)

(defcustom rat-kingdom-git-default-target "rk/integration"
  "The branch finished work is merged into, unless a repository says otherwise."
  :type 'string
  :group 'rat-kingdom)

(define-error 'rat-kingdom-git-error "Git failed")

(defvar json-object-type)
(declare-function json-read-from-string "json" (string))

;;;; Running Git

(defun rat-kingdom-git--run (directory args)
  "Run Git with ARGS in DIRECTORY.
Return (EXIT OUTPUT ERRORS), the texts trimmed."
  (let ((default-directory (file-name-as-directory (expand-file-name directory)))
        (process-environment
         (append '("GIT_TERMINAL_PROMPT=0" "GIT_EDITOR=true" "LC_ALL=C")
                 (cl-remove-if
                  (lambda (entry)
                    (string-match-p
                     "\\`GIT_\\(DIR\\|WORK_TREE\\|INDEX_FILE\\|COMMON_DIR\\)="
                     entry))
                  process-environment)))
        (errors (make-temp-file "rat-kingdom-git")))
    (unwind-protect
        (with-temp-buffer
          (let ((exit (apply #'call-process rat-kingdom-git-program nil
                             (list t errors) nil args)))
            (list exit
                  (string-trim (buffer-string))
                  (with-temp-buffer
                    (insert-file-contents errors)
                    (string-trim (buffer-string))))))
      (delete-file errors))))

(defun rat-kingdom-git (directory &rest args)
  "Run Git with ARGS in DIRECTORY and return what it printed.
Signal `rat-kingdom-git-error' if it fails."
  (pcase-let ((`(,exit ,output ,errors) (rat-kingdom-git--run directory args)))
    (unless (eql exit 0)
      (signal 'rat-kingdom-git-error
              (list (format "git %s: %s" (string-join args " ")
                            (if (string-empty-p errors) output errors)))))
    output))

(defun rat-kingdom-git-ok-p (directory &rest args)
  "Run Git with ARGS in DIRECTORY and return non-nil if it succeeds."
  (eql (car (rat-kingdom-git--run directory args)) 0))

(defun rat-kingdom-git-rev (directory revision)
  "Return the commit REVISION names in DIRECTORY."
  (rat-kingdom-git directory "rev-parse" "--verify" "--quiet"
                   (concat revision "^{commit}")))

(defun rat-kingdom-git-checked-out-p (directory branch)
  "Return non-nil if BRANCH is checked out in any worktree of DIRECTORY."
  (member (concat "branch refs/heads/" branch)
          (split-string (rat-kingdom-git directory "worktree" "list" "--porcelain")
                        "\n")))

(defun rat-kingdom-git-ancestor-p (directory ancestor descendant)
  "Return non-nil if ANCESTOR is DESCENDANT or one of its ancestors."
  (rat-kingdom-git-ok-p directory "merge-base" "--is-ancestor"
                        ancestor descendant))

;;;; info/exclude

;; rat-kingdom keeps its own directories out of Git with lines in
;; info/exclude, never in .gitignore.  These functions add and remove
;; one exact line and leave every other byte of the file as it was: the
;; file is read and written without any decoding or conversion.

(defun rat-kingdom-git-exclude-file (directory)
  "Return the info/exclude file of the Git repository DIRECTORY is in.
It is in the common Git directory, which linked worktrees share."
  (let ((top (rat-kingdom-git directory "rev-parse" "--show-toplevel")))
    (expand-file-name "info/exclude"
                      (expand-file-name
                       (rat-kingdom-git top "rev-parse" "--git-common-dir")
                       top))))

(defun rat-kingdom-git--exclude-read (file)
  "Insert the bytes of FILE, if it exists, into a unibyte current buffer."
  (set-buffer-multibyte nil)
  (when (file-exists-p file)
    (insert-file-contents-literally file)))

(defun rat-kingdom-git--exclude-write (file)
  "Write the current buffer's bytes to FILE as they are."
  (let ((coding-system-for-write 'no-conversion))
    (write-region nil nil file nil 'silent)))

(defun rat-kingdom-git-excluded-p (file line)
  "Return non-nil if the exclude FILE has LINE, exactly, as one of its lines."
  (and (file-exists-p file)
       (with-temp-buffer
         (rat-kingdom-git--exclude-read file)
         (member (encode-coding-string line 'utf-8)
                 (split-string (buffer-string) "\n")))))

(defun rat-kingdom-git-exclude (file line)
  "Add LINE to the end of the exclude FILE unless it has it.
Create FILE and its directory if need be.  If FILE does not end in a
newline, one is added before LINE.  Nothing else changes.  Return
non-nil if LINE was added."
  (unless (rat-kingdom-git-excluded-p file line)
    (make-directory (file-name-directory file) t)
    (with-temp-buffer
      (rat-kingdom-git--exclude-read file)
      (goto-char (point-max))
      (unless (or (bobp) (eq (char-before) ?\n))
        (insert "\n"))
      (insert (encode-coding-string line 'utf-8) "\n")
      (rat-kingdom-git--exclude-write file))
    t))

(defun rat-kingdom-git-unexclude (file line)
  "Take every line of the exclude FILE that is exactly LINE out of it.
Each goes with its newline; nothing else changes.  Return non-nil if
there was one."
  (when (file-exists-p file)
    (with-temp-buffer
      (rat-kingdom-git--exclude-read file)
      (goto-char (point-min))
      (let ((pattern (concat "^" (regexp-quote (encode-coding-string line 'utf-8))
                             "\\(?:\n\\|\\'\\)"))
            (case-fold-search nil)
            (removed nil))
        (while (re-search-forward pattern nil t)
          (replace-match "" t t)
          (setq removed t))
        (when removed
          (rat-kingdom-git--exclude-write file))
        removed))))

;;;; Guarding branches from the user's pushes

;; The agents cannot push (rat-kingdom-agent-shell.el), but the user
;; can, from their own checkout.  So that a bare `git push', or magit's
;; push to the push-remote, on the target or a worker's branch fails
;; instead of sending it to the work repository's remote, the branch's
;; pushRemote, in the repository's own configuration in the common Git
;; directory, is a URL Git cannot use.  A push that names its remote,
;; as `rat-kingdom-git-publish' does, is unaffected.

(defconst rat-kingdom-git-push-guard-prefix "rat-kingdom-refuses-to-push::"
  "What a guarded branch's pushRemote begins with; the branch's name follows.
It is `rat-kingdom-agent-shell-push-block': Git reads the part before
\"::\" as the name of a remote helper, which does not exist, so the
push fails and the error names rat-kingdom.")

(defun rat-kingdom-git-push-guard-url (branch)
  "Return the pushRemote that guards BRANCH."
  (concat rat-kingdom-git-push-guard-prefix branch))

(defun rat-kingdom-git--push-remote (directory branch)
  "Return BRANCH's pushRemote in the repository's own configuration, or nil.
DIRECTORY is in the repository."
  (pcase-let ((`(,exit ,output ,_)
               (rat-kingdom-git--run
                directory (list "config" "--local" "--get"
                                (format "branch.%s.pushRemote" branch)))))
    (and (eql exit 0) output)))

(defun rat-kingdom-git-push-guarded-p (directory branch)
  "Return non-nil if BRANCH of the repository DIRECTORY is in is guarded."
  (equal (rat-kingdom-git--push-remote directory branch)
         (rat-kingdom-git-push-guard-url branch)))

(defun rat-kingdom-git-push-guard (directory branch)
  "Guard BRANCH of the repository DIRECTORY is in from a push with no remote.
Set its branch.BRANCH.pushRemote, in the repository's configuration
in the common Git directory, to `rat-kingdom-git-push-guard-url'.
Nothing else in the configuration changes.  Return non-nil if it was
not guarded before."
  (unless (rat-kingdom-git-push-guarded-p directory branch)
    (rat-kingdom-git directory "config" "--local"
                     (format "branch.%s.pushRemote" branch)
                     (rat-kingdom-git-push-guard-url branch))
    t))

(defun rat-kingdom-git-push-unguard (directory branch)
  "Take the guard of `rat-kingdom-git-push-guard' off BRANCH.
DIRECTORY is in the repository.  A pushRemote that is not the guard
is left alone.  If the branch's section of the configuration is then
empty, it goes too, so that guarding and unguarding a branch leaves
the configuration as it was.  Return non-nil if BRANCH was guarded."
  (when (rat-kingdom-git-push-guarded-p directory branch)
    (let ((section (format "branch.%s." branch)))
      (rat-kingdom-git directory "config" "--local" "--unset"
                       (concat section "pushRemote"))
      (unless (cl-some (lambda (name) (string-prefix-p section name t))
                       (split-string (rat-kingdom-git directory "config"
                                                      "--local" "--list"
                                                      "--name-only")
                                     "\n" t))
        (rat-kingdom-git-ok-p directory "config" "--local" "--remove-section"
                              (substring section 0 -1))))
    t))

(defun rat-kingdom-git-push-guarded-branches (directory)
  "Return the branches of the repository DIRECTORY is in that are guarded.
They are those whose pushRemote is the guard of their own name."
  (pcase-let ((`(,_ ,output ,_)
               (rat-kingdom-git--run
                directory (list "config" "--local" "--get-regexp"
                                "^branch\\..*\\.pushremote$"))))
    (cl-loop for line in (split-string output "\n" t)
             for (key value) = (split-string line " ")
             for branch = (and (string-prefix-p "branch." key)
                               (string-suffix-p ".pushremote" key)
                               (substring key 7 -11))
             when (and branch
                       (equal value (rat-kingdom-git-push-guard-url branch)))
             collect branch)))

;;;; Repositories

(declare-function rat-kingdom-task-br-ensure "rat-kingdom-task"
                  (repo &optional space))
(declare-function rat-kingdom-config-validate "rat-kingdom-config"
                  (plist layer))
(declare-function rat-kingdom-config-track-apply "rat-kingdom-config"
                  (space repo))
(declare-function rat-kingdom-config-push-guard-apply "rat-kingdom-config"
                  (space repo))

(cl-defun rat-kingdom-repo-add (space path
                                      &key name target check setup workflow
                                      task-prefix git mixins)
  "Register the repository at PATH in SPACE and return its record.
NAME defaults to the directory's name.  TARGET is the branch finished
work is merged into, by default `rat-kingdom-git-default-target'; it
is created from HEAD if it does not exist.  CHECK is the command, a
list of strings, that must succeed before work is merged; it is run
without a shell.  SETUP is a command of the same kind run in each new
worktree before a worker starts in it and before the check, for example
to install dependencies.  WORKFLOW names the workflow its stories follow
unless they say otherwise.  GIT is the :git configuration of the
registration layer, a property list with `:branch' and `:integrate'
\(rat-kingdom-config.el).  MIXINS is a list of mixin names, symbols,
applied to every workflow its stories follow (the registration layer's
`:mixins').  Registering a name again replaces its record.

Every registered repository has a br workspace for its tasks.  If the
checkout has none, one is created by `rat-kingdom-task-br-ensure',
with TASK-PREFIX, by default NAME, as its issue prefix, and kept out of
Git unless the configuration's :track :beads says to track it; the
record returned then has `:task-initialized' t, which is not stored.
If that fails, nothing is registered, no target branch is created, and
the error is signalled.

The configuration's :track is then applied, by
`rat-kingdom-config-track-apply': /.rk/ and /.beads/ are added to or
taken out of the repository's info/exclude.  If it warns that Git
already tracks files in a directory meant to be kept out, the record
returned has the warnings as `:track-warnings', which is not stored.

Last, the configuration's :git :push-guard is applied, by
`rat-kingdom-config-push-guard-apply': the target, whether it was
created now or was there already, and every rats/* branch are guarded
from a push that names no remote, or not."
  (require 'rat-kingdom-task)
  (require 'rat-kingdom-config)
  (let* ((top (rat-kingdom-git path "rev-parse" "--show-toplevel"))
         (name (or name (file-name-nondirectory (directory-file-name top))))
         (target (or target rat-kingdom-git-default-target))
         (task-prefix (and task-prefix (format "%s" task-prefix))))
    (unless (string-match-p "\\`[[:alnum:]][[:alnum:]._-]*\\'" name)
      (error "A repository name is letters, digits, dots, dashes: %S" name))
    (unless (and (listp check) (cl-every #'stringp check))
      (error "A check is a list of strings: %S" check))
    (unless (and (listp setup) (cl-every #'stringp setup))
      (error "A setup is a list of strings: %S" setup))
    (unless (and (proper-list-p mixins)
                 (cl-every (lambda (name)
                             (and name (symbolp name) (not (eq name t))
                                  (not (keywordp name))))
                           mixins))
      (error "Mixins are a list of names such as (no-review): %S" mixins))
    (when (and task-prefix (string-empty-p task-prefix))
      (error "A task prefix may not be empty"))
    (when-let* ((problems (and git (rat-kingdom-config-validate
                                    (list :git git) 'registration))))
      (error "%s" (string-join problems "; ")))
    (unless (rat-kingdom-git-ok-p top "rev-parse" "--verify" "--quiet" "HEAD")
      (error "%s has no commits yet" top))
    (let* ((record (list :name name :path top :task-prefix task-prefix))
           (initialized (rat-kingdom-task-br-ensure record space))
           (warnings (plist-get (rat-kingdom-config-track-apply space record)
                                :warnings)))
      (unless (rat-kingdom-git-ok-p top "rev-parse" "--verify" "--quiet"
                                    (concat "refs/heads/" target))
        (rat-kingdom-git top "branch" target "HEAD"))
      (rat-kingdom-space-put space 'repo :scope name :identity name
                             :payload (append
                                       (list :path top :target target
                                             :check check :setup setup
                                             :workflow (and workflow
                                                            (format "%s"
                                                                    workflow))
                                             :task-prefix task-prefix
                                             :mixins (mapcar #'symbol-name
                                                             mixins))
                                       (and git (list :git git)))
                             :actor "user")
      (rat-kingdom-config-push-guard-apply space name)
      (append (rat-kingdom-repo-get space name)
              (and initialized (list :task-initialized t))
              (and warnings (list :track-warnings warnings))))))

(defun rat-kingdom-repo-get (space name)
  "Return the record of the repository NAME in SPACE, or nil.
The record is a property list: `:name', `:path', `:target', `:check',
`:setup', `:workflow', `:git' and `:task-prefix', the issue prefix its br
workspace was created with, or nil for its name."
  (when-let* ((tuple (rat-kingdom-space-rd
                      space (list 'repo :scope name :identity name))))
    (append (list :name (plist-get tuple :identity))
            (plist-get tuple :payload))))

(defun rat-kingdom-repo-list (space)
  "Return the records of every repository registered in SPACE."
  (mapcar (lambda (tuple)
            (append (list :name (plist-get tuple :identity))
                    (plist-get tuple :payload)))
          (rat-kingdom-space-scan space '(repo))))

(defun rat-kingdom-repo-remove (space name)
  "Forget the repository NAME in SPACE.  Its files are not touched."
  (rat-kingdom-space-retract space (list 'repo :scope name :identity name)
                             :actor "user"))

;;;; Publishing

(defun rat-kingdom-git--remote-commit (path remote branch)
  "Return the commit BRANCH is at on REMOTE of the repository at PATH.
Return nil if REMOTE has no such branch."
  (when-let* ((line (car (split-string
                          (rat-kingdom-git path "ls-remote" "--heads" remote
                                           (concat "refs/heads/" branch))
                          "\n" t))))
    (car (split-string line))))

(cl-defun rat-kingdom-git-publish (space name branch &key remote actor)
  "Push BRANCH of the repository NAME in SPACE to REMOTE, and return a receipt.
BRANCH is a local branch.  REMOTE is one of the repository's remotes,
by default \"origin\".  The commit BRANCH is at is pushed to the
branch of the same name on REMOTE.  No tag is pushed with it, even
if the user's push.followTags is true.  The push is never forced: if Git
refuses it, for example because it is not a fast-forward, Git's error
is signalled as `rat-kingdom-git-error'.

Git is run here, in Emacs, with the user's own configuration, hooks
and credentials.  It waits for the remote.

The receipt is a `published' tuple in SPACE, scoped to NAME, with
`:remote', `:url', `:branch', `:old' (the commit the remote had, or nil
if the branch is new there), `:new', `:actor' (ACTOR, by default
\"user\") and `:time'."
  (let* ((repo (or (rat-kingdom-repo-get space name)
                   (error "There is no repository called %s" name)))
         (path (plist-get repo :path))
         (remote (or remote "origin"))
         (actor (or actor "user"))
         (ref (concat "refs/heads/" (or branch ""))))
    (unless (and (stringp branch)
                 (not (string-empty-p branch))
                 (rat-kingdom-git-ok-p path "check-ref-format" ref))
      (error "Not a branch name: %S" branch))
    (unless (member remote (split-string (rat-kingdom-git path "remote") "\n" t))
      (error "%s has no remote called %s" name remote))
    (let ((new (if (rat-kingdom-git-ok-p path "rev-parse" "--verify" "--quiet" ref)
                   (rat-kingdom-git-rev path ref)
                 (error "%s has no branch %s" name branch)))
          (old (rat-kingdom-git--remote-commit path remote branch)))
      ;; The commit, not the branch, so that exactly what was looked at
      ;; is pushed.  No `+', no --force.  --no-follow-tags, so that the
      ;; user's push.followTags does not also push tags nobody named.
      (pcase-let ((`(,exit ,output ,errors)
                   (rat-kingdom-git--run path (list "push" "--no-follow-tags"
                                                    remote
                                                    (concat new ":" ref)))))
        (unless (eql exit 0)
          (signal 'rat-kingdom-git-error
                  (list (format "Pushing %s of %s to %s failed; nothing was \
forced:\n%s"
                                branch name remote
                                (string-trim
                                 (string-join (list errors output) "\n")))))))
      (rat-kingdom-space-out
       space 'published :scope name :identity branch
       :payload (list :remote remote
                      :url (ignore-errors
                             (rat-kingdom-git path "remote" "get-url" "--push"
                                              remote))
                      :branch branch :old old :new new :actor actor
                      :time (format-time-string "%FT%T%z"))
       :actor actor))))

(defun rat-kingdom-git--remote-tag (path remote tag)
  "Return what TAG is at on REMOTE of the repository at PATH, or nil.
The value is (OBJECT . COMMIT).  OBJECT is the object the remote's tag
names.  COMMIT is the commit it peels to, as the remote says.  For a
lightweight tag, the two are the same.  Return nil if REMOTE has no
such tag."
  (let* ((ref (concat "refs/tags/" tag))
         (pairs (mapcar (lambda (line) (split-string line "\t"))
                        (split-string
                         (rat-kingdom-git path "ls-remote" "--tags" remote ref)
                         "\n" t)))
         (object (car (cl-find ref pairs :key #'cadr :test #'equal)))
         (peeled (car (cl-find (concat ref "^{}") pairs :key #'cadr
                               :test #'equal))))
    (and object (cons object (or peeled object)))))

(defun rat-kingdom-git--on-remote-branch (path remote commit)
  "Check that COMMIT is on a branch of REMOTE of the repository at PATH.
Return nil if it is.  Else return :missing if some of the remote's
branch tips are not in the local repository, or :no if all are.  No
fetch is done: each tip that exists locally is checked with
`git merge-base --is-ancestor'."
  (let ((missing nil))
    (cl-dolist (line (split-string (rat-kingdom-git path "ls-remote" "--heads"
                                                    remote)
                                   "\n" t)
                     (if missing :missing :no))
      (let ((tip (car (split-string line))))
        (if (rat-kingdom-git-ok-p path "cat-file" "-e" (concat tip "^{commit}"))
            (when (rat-kingdom-git-ancestor-p path commit tip)
              (cl-return nil))
          (setq missing t))))))

;;;; Version check

;; A version tag must agree with the version files at its commit (doc
;; D-5946, refusal R8).  The files are read with `git show COMMIT:PATH',
;; never from the working tree, and only in the top directory.  The
;; parsing is simple on purpose: a line-based scan for headers and TOML
;; tables, and the built-in reader and JSON parser.

(defconst rat-kingdom-git--version-name-regexp
  (concat "\\`v?\\([0-9]+\\)\\.[0-9]+\\(?:\\.[0-9]+\\)?"
          "\\(?:-[0-9A-Za-z.-]+\\)?\\(?:\\+[0-9A-Za-z.-]+\\)?\\'")
  "A version name: v?MAJOR.MINOR[.PATCH][-PRE][+BUILD].")

(defun rat-kingdom-git-version-name (tag)
  "Return the version that the tag name TAG gives, or nil.
TAG is a version name if it matches v?MAJOR.MINOR[.PATCH][-PRE][+BUILD].
The version is TAG without its leading v."
  (when (and (stringp tag)
             (string-match-p rat-kingdom-git--version-name-regexp tag))
    (string-remove-prefix "v" tag)))

(defun rat-kingdom-git--el-version (text)
  "Return the version header in the first 40 lines of the Lisp TEXT, or nil.
`;; Package-Version:' comes before `;; Version:'."
  (let* ((lines (split-string text "\n"))
         (head (string-join (cl-subseq lines 0 (min 40 (length lines))) "\n"))
         (case-fold-search t))
    (cl-some (lambda (header)
               (when (string-match
                      (format "^;+[ \t]*%s:[ \t]*\\([^ \t\n]+\\)" header)
                      head)
                 (match-string 1 head)))
             '("Package-Version" "Version"))))

(defun rat-kingdom-git--pkg-el-version (text)
  "Return the version string of the `define-package' form in TEXT, or nil."
  (let ((form (ignore-errors (car (read-from-string text)))))
    (when (and (consp form) (eq (car form) 'define-package)
               (stringp (nth 2 form)))
      (nth 2 form))))

(defun rat-kingdom-git--json-version (text)
  "Return the top-level \"version\" string of the JSON TEXT, or nil."
  (let ((object (ignore-errors
                  (if (fboundp 'json-parse-string)
                      (json-parse-string text :object-type 'alist)
                    (require 'json)
                    (let ((json-object-type 'alist))
                      (json-read-from-string text))))))
    (when (consp object)
      (let ((version (alist-get 'version object)))
        (and (stringp version) version)))))

(defun rat-kingdom-git--toml-tables (text)
  "Return the tables of the TOML TEXT as an alist of (NAME . BODY).
NAME is the text between the brackets of a `[NAME]' line, trimmed.
BODY is the text of the lines up to the next table.  Keys before the
first table are under the name \"\".  An array of tables (`[[NAME]]')
is under the name \"[NAME]\", so it never matches a plain table."
  (let ((tables nil) (name "") (lines nil))
    (dolist (line (append (split-string text "\n") (list "[]")))
      (if (string-match "\\`[ \t]*\\[\\(\\[?[^]\n]*\\]?\\)\\][ \t]*\\(?:#.*\\)?\\'"
                        line)
          (progn
            (push (cons name (string-join (nreverse lines) "\n")) tables)
            (setq name (string-trim (match-string 1 line))
                  lines nil))
        (push line lines)))
    (nreverse tables)))

(defun rat-kingdom-git--toml-string (body key)
  "Return the string value of KEY in the TOML table BODY, or nil."
  (when (string-match
         (format "^[ \t]*%s[ \t]*=[ \t]*\\(?:\"\\([^\"\n]*\\)\"\\|'\\([^'\n]*\\)'\\)"
                 (regexp-quote key))
         body)
    (or (match-string 1 body) (match-string 2 body))))

(defun rat-kingdom-git--toml-version (text tables)
  "Return the version in the first of TABLES in the TOML TEXT that has one.
A table whose `dynamic' list names \"version\" gives none."
  (let ((parsed (rat-kingdom-git--toml-tables text)))
    (cl-some (lambda (table)
               (when-let* ((body (cdr (assoc table parsed))))
                 (unless (string-match-p
                          "^[ \t]*dynamic[ \t]*=[ \t]*\\[[^]]*[\"']version[\"']"
                          body)
                   (rat-kingdom-git--toml-string body "version"))))
             tables)))

(defun rat-kingdom-git--top-files (path commit)
  "Return the names of the files in the top directory of COMMIT at PATH."
  (delq nil
        (mapcar (lambda (entry)
                  ;; MODE TYPE OBJECT TAB NAME
                  (when (string-match "\\`[0-9]+ blob [0-9a-f]+\t\\(.+\\)\\'"
                                      entry)
                    (match-string 1 entry)))
                (split-string (rat-kingdom-git path "ls-tree" "-z" commit)
                              "\0" t))))

(defun rat-kingdom-git--show (path commit file)
  "Return the text of FILE at COMMIT in the repository at PATH, trimmed."
  (rat-kingdom-git path "show" (concat commit ":" file)))

(defun rat-kingdom-git--file-version (file text)
  "Return the version that the file FILE with the text TEXT gives, or nil."
  (cond ((string-suffix-p "-pkg.el" file)
         (rat-kingdom-git--pkg-el-version text))
        ((string-suffix-p ".el" file) (rat-kingdom-git--el-version text))
        ((equal file "package.json") (rat-kingdom-git--json-version text))
        ((equal file "Cargo.toml")
         (rat-kingdom-git--toml-version text '("package" "workspace.package")))
        ((equal file "pyproject.toml")
         (rat-kingdom-git--toml-version text '("project")))))

(defun rat-kingdom-git-versions-at (path commit)
  "Return the version files at COMMIT of the repository at PATH.
The value is a list of (FILE . VERSION), one for each file in the top
directory of COMMIT that gives a version, in Git's order.  The files
are read with `git show COMMIT:FILE', never from the working tree.
The files are: each *.el (its `;; Package-Version:' or else `;; Version:'
header in the first 40 lines), each NAME-pkg.el (the version of its
`define-package'), package.json (its top-level \"version\"), Cargo.toml
\(`version' in [package] or [workspace.package]) and pyproject.toml
\(`version' in [project], unless it is dynamic)."
  (delq nil
        (mapcar (lambda (file)
                  (when (or (string-suffix-p ".el" file)
                            (member file '("package.json" "Cargo.toml"
                                           "pyproject.toml")))
                    (when-let* ((version (rat-kingdom-git--file-version
                                          file
                                          (rat-kingdom-git--show path commit
                                                                 file))))
                      (cons file version))))
                (rat-kingdom-git--top-files path commit))))

(defun rat-kingdom-git--go-module (path commit)
  "Return the module path of go.mod at COMMIT of PATH, or nil.
Return t if go.mod exists and names no module."
  (when (member "go.mod" (rat-kingdom-git--top-files path commit))
    (let ((text (rat-kingdom-git--show path commit "go.mod")))
      (if (string-match "^module[ \t]+\"?\\([^\" \t\n]+\\)" text)
          (match-string 1 text)
        t))))

(defun rat-kingdom-git--and-list (items)
  "Join the strings ITEMS as \"a, b and c\"."
  (if (cdr items)
      (concat (string-join (butlast items) ", ") " and " (car (last items)))
    (car items)))

(defun rat-kingdom-git--version-text (version files)
  "Return the text for a version check of a version tag.
VERSION is the version that FILES gave, or nil if no file gave one."
  (if version
      (format "Version %s in %s matches." version
              (rat-kingdom-git--and-list files))
    "No version file was found, so the version was not checked."))

(defun rat-kingdom-git-version-check (path commit tag &optional name)
  "Check the version tag TAG against the version files at COMMIT of PATH.
NAME is the repository's name, for the texts.  Return nil if TAG is
not a version name: such a tag gets no check.  Else return a plist:
`:version' is the tag's version if a version file gave one, else nil,
`:files' are the files that gave it, and `:text' says what was found,
for example \"Version 0.2.0 in naur.el matches.\" or \"No version file
was found, so the version was not checked.\"

Signal an error (refusal R8) if any version file gives another version.
The text names each such file and its version.  The strings are
compared exactly: 0.2 does not match 0.2.0.  If the commit has a
go.mod, a version tag must start with v, and a tag with MAJOR 2 or
more needs a module path that ends in /vMAJOR."
  (when-let* ((version (rat-kingdom-git-version-name tag)))
    (let* ((found (rat-kingdom-git-versions-at path commit))
           (wrong (cl-remove version found :key #'cdr :test #'equal))
           (short (substring commit 0 (min 12 (length commit))))
           (module (rat-kingdom-git--go-module path commit))
           (major (progn (string-match rat-kingdom-git--version-name-regexp tag)
                         (string-to-number (match-string 1 tag)))))
      (when wrong
        (error "Tag %s%s says %s, but %s"
               tag (if name (concat " of " name) "") version
               (rat-kingdom-git--and-list
                (mapcar (lambda (entry)
                          (format "%s at %s says %s"
                                  (car entry) short (cdr entry)))
                        wrong))))
      (when module
        (unless (string-prefix-p "v" tag)
          (error "Tag %s is a version of the Go module in go.mod at %s, so \
it must start with v" tag short))
        (when (and (>= major 2) (stringp module)
                   (not (string-match-p (format "[/.]v%d\\'" major) module)))
          (error "Tag %s has major version %d, but the module path %s in \
go.mod at %s does not end in /v%d"
                 tag major module short major)))
      (let ((files (mapcar #'car found)))
        (list :version (and files version) :files files
              :text (rat-kingdom-git--version-text (and files version)
                                                   files))))))

(defun rat-kingdom-git--tag-ref (path tag)
  "Return the ref refs/tags/TAG, checked in the repository at PATH.
Signal an error (refusal R3) if TAG is not a tag name: it fails
`git check-ref-format', starts with - or +, or has a colon."
  (let ((ref (concat "refs/tags/" (if (stringp tag) tag ""))))
    (unless (and (stringp tag)
                 (not (string-empty-p tag))
                 (not (memq (aref tag 0) '(?- ?+)))
                 (not (string-search ":" tag))
                 (rat-kingdom-git-ok-p path "check-ref-format" ref))
      (error "Not a tag name: %S" tag))
    ref))

(cl-defun rat-kingdom-git-publish-tag (space name tag &key remote actor)
  "Push the tag TAG of the repository NAME in SPACE to REMOTE.
Return a receipt.  TAG is a local tag.  REMOTE is one of the
repository's remotes, by default \"origin\".  The object the tag names
is pushed to the tag of the same name on REMOTE, and no other ref.

The push is refused, and nothing is written, if TAG is not a tag name,
if the repository has no such tag, if the tag does not point to a
commit, if REMOTE has the tag at another object, or if the tag's
commit is on no branch of REMOTE, or if a version file at the commit
gives another version than TAG.  rat-kingdom never moves or deletes
a tag.  If REMOTE has the tag at the same object, nothing is pushed,
and the receipt has `:old' equal to `:new'.  The push is never forced.
If Git refuses it, Git's error is signalled as `rat-kingdom-git-error'.

Git is run here, in Emacs, with the user's own configuration, hooks
and credentials.  It waits for the remote.

The receipt is a `published' tuple in SPACE, scoped to NAME, with the
identity refs/tags/TAG.  Its payload has `:tag', `:kind' (\"annotated\"
or \"lightweight\"), `:commit', `:old' (the object the remote had, or
nil), `:new' (the tag's object), `:remote', `:url', `:actor' (ACTOR,
by default \"user\"), `:time', `:version' and `:version-files'.

If TAG is a version name, its version is checked before the push
against the version files at the commit (see
`rat-kingdom-git-version-check').  If a file disagrees, the push is
refused.  `:version' is the version that the files gave, and
`:version-files' are those files.  Both are nil if no file gave a
version, if TAG is not a version name, or if nothing was pushed."
  (let* ((repo (or (rat-kingdom-repo-get space name)
                   (error "There is no repository called %s" name)))
         (path (plist-get repo :path))
         (remote (or remote "origin"))
         (actor (or actor "user"))
         (ref (rat-kingdom-git--tag-ref path tag)))
    (unless (member remote (split-string (rat-kingdom-git path "remote") "\n" t))
      (error "%s has no remote called %s" name remote))
    (unless (rat-kingdom-git-ok-p path "rev-parse" "--verify" "--quiet" ref)
      (error "%s has no tag %s.  Make it first" name tag))
    (let* ((object (rat-kingdom-git path "rev-parse" "--verify" "--quiet" ref))
           (commit (if (rat-kingdom-git-ok-p path "rev-parse" "--verify" "--quiet"
                                             (concat ref "^{commit}"))
                       (rat-kingdom-git-rev path ref)
                     (error "%s does not point to a commit" tag)))
           (kind (if (equal (rat-kingdom-git path "cat-file" "-t" object) "tag")
                     "annotated"
                   "lightweight"))
           (old (rat-kingdom-git--remote-tag path remote tag))
           (check nil))
      (when (and old (not (equal (car old) object)))
        (error "%s has tag %s at %s, not %s.  rk never moves or deletes a tag%s"
               remote tag (substring (car old) 0 12) (substring object 0 12)
               (if (equal (cdr old) commit)
                   (format ".  Both peel to commit %s, so the release is \
already on %s"
                           (substring commit 0 12) remote)
                 "")))
      (unless old
        (when-let* ((problem (rat-kingdom-git--on-remote-branch
                              path remote commit)))
          (error "Commit %s is on no branch of %s.  Publish the branch first%s"
                 (substring commit 0 12) remote
                 (if (eq problem :missing)
                     ".  Some of the remote's branches are not here: fetch \
first (repo_sync)"
                   "")))
        ;; Refusal R8: a version file at the commit disagrees.
        (setq check (rat-kingdom-git-version-check path commit tag name))
        ;; The object, not the name, so that exactly what was checked is
        ;; pushed.  One explicit refspec, no `+', no --force, no --tags.
        (pcase-let ((`(,exit ,output ,errors)
                     (rat-kingdom-git--run path (list "push" "--no-follow-tags"
                                                      remote
                                                      (concat object ":" ref)))))
          (unless (eql exit 0)
            (signal 'rat-kingdom-git-error
                    (list (format "Pushing tag %s of %s to %s failed; nothing \
was forced:\n%s"
                                  tag name remote
                                  (string-trim
                                   (string-join (list errors output) "\n"))))))))
      (rat-kingdom-space-out
       space 'published :scope name :identity ref
       :payload (list :tag tag :kind kind :commit commit
                      :old (car old) :new object
                      :remote remote
                      :url (ignore-errors
                             (rat-kingdom-git path "remote" "get-url" "--push"
                                              remote))
                      :actor actor
                      :time (format-time-string "%FT%T%z")
                      :version (plist-get check :version)
                      :version-files (plist-get check :files))
       :actor actor))))

;;;; Making a tag

(cl-defun rat-kingdom-git-tag-create (space name tag branch &key message remote)
  "Make the annotated tag TAG at the tip of BRANCH of the repository NAME.
NAME is a repository in SPACE.  Return a text that says what was done.
The tag is local only: nothing is pushed and no tuple is written.
MESSAGE is the tag's message.  If it is nil or empty, the message is
\"NAME VERSION\" for a version name (see `rat-kingdom-git-version-name')
and \"NAME TAG\" for another name.  REMOTE, by default \"origin\", is
the remote that the tag is checked against.

Git runs `git tag -a -m MESSAGE TAG COMMIT'.  It is not asked to sign.
If the user's tag.gpgSign is true, Git signs, as for the user's own tags.

The tag is refused, and nothing is changed, if TAG is not a tag name,
if NAME or REMOTE is unknown, if BRANCH is not a local branch, if the
tag exists here at another commit, if REMOTE has the tag, or if a
version file at the commit gives another version than TAG (see
`rat-kingdom-git-version-check').  rat-kingdom never moves a tag.
If the tag exists here at the commit, nothing is changed and the text
says so.  If REMOTE cannot be reached, the tag is made, and the text
says that `publish' checks the remote again."
  (let* ((repo (or (rat-kingdom-repo-get space name)
                   (error "There is no repository called %s" name)))
         (path (plist-get repo :path))
         (remote (or remote "origin"))
         (ref (rat-kingdom-git--tag-ref path tag)))
    (unless (member remote (split-string (rat-kingdom-git path "remote") "\n" t))
      (error "%s has no remote called %s" name remote))
    (unless (and (stringp branch)
                 (not (string-empty-p branch))
                 (rat-kingdom-git-ok-p path "check-ref-format"
                                       (concat "refs/heads/" branch))
                 (rat-kingdom-git-ok-p path "rev-parse" "--verify" "--quiet"
                                       (concat "refs/heads/" branch)))
      (error "%s has no branch %s" name branch))
    (let* ((commit (rat-kingdom-git-rev path (concat "refs/heads/" branch)))
           (short (substring commit 0 12)))
      ;; R5, or the tag is here already at this commit.
      (when (rat-kingdom-git-ok-p path "rev-parse" "--verify" "--quiet" ref)
        (let ((at (if (rat-kingdom-git-ok-p path "rev-parse" "--verify" "--quiet"
                                            (concat ref "^{commit}"))
                      (rat-kingdom-git-rev path ref)
                    (rat-kingdom-git path "rev-parse" ref))))
          (if (equal at commit)
              (cl-return-from rat-kingdom-git-tag-create
                (format "Tag %s of %s exists already at %s, the tip of %s. \
Nothing changed."
                        tag name short branch))
            (error "%s has tag %s at %s already.  rk never moves a tag"
                   name tag (substring at 0 12)))))
      ;; R6.  If the remote cannot be reached, go on: publish checks again.
      (let* ((reached t)
             (old (condition-case nil
                      (rat-kingdom-git--remote-tag path remote tag)
                    (rat-kingdom-git-error (setq reached nil))))
             (on-remote (and reached
                             (equal (ignore-errors
                                      (rat-kingdom-git--remote-commit
                                       path remote branch))
                                    commit)))
             (version (rat-kingdom-git-version-name tag)))
        (when old
          (error "%s has tag %s at %s, not %s.  rk never moves or deletes a \
tag%s"
                 remote tag (substring (car old) 0 12) short
                 (if (equal (cdr old) commit)
                     (format ".  It peels to commit %s, so the release is \
already on %s" short remote)
                   "")))
        ;; R8: a version file at the commit disagrees.
        (let ((check (rat-kingdom-git-version-check path commit tag name))
              (message (if (and (stringp message)
                                (not (string-empty-p (string-trim message))))
                           message
                         (format "%s %s" name (or version tag)))))
          (rat-kingdom-git path "tag" "-a" "-m" message tag commit)
          (string-join
           (delq nil
                 (list
                  (format "Made tag %s in %s: annotated, at %s, the tip of %s."
                          tag name short branch)
                  (plist-get check :text)
                  "It is local only."
                  (cond ((not reached)
                         (format "%s could not be reached, so the tag was not \
checked against it. publish checks %s again before it pushes the tag."
                                 remote remote))
                        (on-remote
                         (format "%s is on %s, so the tag can be published \
with publish tag=%s when the user asks for that push."
                                 branch remote tag))
                        (t (format "%s is not on %s at this commit yet. \
Publish %s first, then the tag."
                                   branch remote branch)))))
           " "))))))

(defun rat-kingdom-git--describe-tag (receipt)
  "Return a line saying what the tag receipt RECEIPT records."
  (let* ((payload (plist-get receipt :payload))
         (commit (substring (plist-get payload :commit) 0 12))
         (url (or (plist-get payload :url) "no URL")))
    (if (equal (plist-get payload :old) (plist-get payload :new))
        (format "Tag %s of %s is already on %s (%s) at %s; nothing changed."
                (plist-get payload :tag) (plist-get receipt :scope)
                (plist-get payload :remote) url commit)
      (concat
       (format "Pushed tag %s of %s to %s (%s): new %s tag at %s."
               (plist-get payload :tag) (plist-get receipt :scope)
               (plist-get payload :remote) url
               (plist-get payload :kind) commit)
       (when (rat-kingdom-git-version-name (plist-get payload :tag))
         (concat " " (rat-kingdom-git--version-text
                      (plist-get payload :version)
                      (plist-get payload :version-files))))))))

(defun rat-kingdom-git-publish-describe (receipt)
  "Return a line saying what the `published' tuple RECEIPT records.
A receipt with `:tag' in its payload is for a tag, else for a branch."
  (let ((payload (plist-get receipt :payload)))
    (if (plist-get payload :tag)
        (rat-kingdom-git--describe-tag receipt)
      (format "Pushed %s of %s to %s (%s): %s."
              (plist-get payload :branch) (plist-get receipt :scope)
              (plist-get payload :remote) (or (plist-get payload :url) "no URL")
              (let ((old (plist-get payload :old))
                    (new (plist-get payload :new)))
		(cond ((null old)
                       (format "new branch at %s" (substring new 0 12)))
                      ((equal old new)
                       (format "already at %s; nothing changed"
                               (substring new 0 12)))
                      (t (format "%s..%s" (substring old 0 12)
				 (substring new 0 12)))))))))

;;;; A version with no tag

;; After a branch push, publish says when the push changed the version
;; and no tag of that version exists (doc D-5946, story 6).  The king
;; may relay the line to the user as a proposal.

(defun rat-kingdom-git--versions (path commit)
  "Return the different versions that the version files at COMMIT give.
PATH is the repository.  See `rat-kingdom-git-versions-at'."
  (delete-dups (mapcar #'cdr (rat-kingdom-git-versions-at path commit))))

(defun rat-kingdom-git--tag-names (path remote)
  "Return the names of the tags of PATH and of its remote REMOTE.
The remote's tags are read with `git ls-remote --tags'."
  (delete-dups
   (append
    (split-string (rat-kingdom-git path "tag" "--list") "\n" t)
    (mapcar (lambda (line)
              (string-remove-suffix
               "^{}" (string-remove-prefix
                      "refs/tags/" (cadr (split-string line "\t")))))
            (split-string (rat-kingdom-git path "ls-remote" "--tags" remote)
                          "\n" t)))))

(defun rat-kingdom-git-version-note (space receipt)
  "Return a line that says a published version has no tag, or nil.
RECEIPT is the receipt of a branch push to a repository in SPACE.
The line is \"The version is now 0.3.0 and there is no tag v0.3.0.\".
It is given only if the version files at the new commit give one
version, that version is not the one at the old commit, and no tag
VERSION or vVERSION exists locally or on the remote.  If the branch
is new on the remote, the line is given if the new commit has a
version file.  The tag has no v if the repository's version tags have
no v.  Return nil for a tag receipt, or if Git fails."
  (let* ((payload (plist-get receipt :payload))
         (path (plist-get (rat-kingdom-repo-get space
                                                (plist-get receipt :scope))
                          :path))
         (old (plist-get payload :old))
         (new (plist-get payload :new)))
    (when (and path new
               (not (plist-get payload :tag))
               (not (equal old new)))
      (condition-case nil
          (let* ((versions (rat-kingdom-git--versions path new))
                 (version (and versions (null (cdr versions))
                               (rat-kingdom-git-version-name (car versions))
                               (car versions))))
            (when (and version
                       (or (null old)
                           (not (equal (rat-kingdom-git--versions path old)
                                       (list version)))))
              (let* ((tags (rat-kingdom-git--tag-names
                            path (plist-get payload :remote)))
                     (version-tags (cl-remove-if-not
                                    #'rat-kingdom-git-version-name tags))
                     (bare (and version-tags
                                (cl-notany (lambda (name)
                                             (string-prefix-p "v" name))
                                           version-tags))))
                (unless (or (member version tags)
                            (member (concat "v" version) tags))
                  (format "The version is now %s and there is no tag %s."
                          version (if bare version (concat "v" version)))))))
        (error nil)))))

(provide 'rat-kingdom-git)
;;; rat-kingdom-git.el ends here
