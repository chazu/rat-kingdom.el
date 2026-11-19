;;; rat-kingdom-gh-read-test.el --- Tests for bin/rk-gh-read -*- lexical-binding: t; -*-

;;; Commentary:

;; Batch tests for rk-gh-read, the wrapper that lets agents run gh for
;; read-only queries.  A stub gh, first on PATH, prints its arguments,
;; so nothing reaches GitHub.

;;; Code:

(require 'ert)
(require 'rat-kingdom-agent-shell)

(defun rat-kingdom-gh-read-test--script ()
  "Return the file name of rk-gh-read."
  (expand-file-name "rk-gh-read" (rat-kingdom-agent-shell-bin-directory)))

(defun rat-kingdom-gh-read-test--run (&rest arguments)
  "Run rk-gh-read with ARGUMENTS and a stub gh.
Return (STATUS OUTPUT ERROR): the exit status, what the stub printed,
one line per argument after a line with GH_PROMPT_DISABLED, or the
empty string if it was not called, and what rk-gh-read printed to its
standard error."
  (let* ((directory (make-temp-file "rk-gh-read-test" t))
         (stub (expand-file-name "gh" directory))
         (errors (expand-file-name "errors" directory)))
    (unwind-protect
        (progn
          (with-temp-file stub
            (insert "#!/bin/sh\n"
                    "echo \"GH_PROMPT_DISABLED=$GH_PROMPT_DISABLED\"\n"
                    "for a in \"$@\"; do echo \"$a\"; done\n"))
          (set-file-modes stub #o755)
          (with-temp-buffer
            (let* ((process-environment
                    (cons (concat "PATH=" directory ":/usr/bin:/bin")
                          process-environment))
                   (status (apply #'call-process "/bin/bash" nil
                                  (list t errors) nil
                                  (rat-kingdom-gh-read-test--script)
                                  arguments)))
              (list status (buffer-string)
                    (with-temp-buffer
                      (insert-file-contents errors)
                      (buffer-string))))))
      (delete-directory directory t))))

(defun rat-kingdom-gh-read-test--passed (arguments)
  "Return what the stub gh prints when it is run with ARGUMENTS."
  (mapconcat (lambda (line) (concat line "\n"))
             (cons "GH_PROMPT_DISABLED=1" arguments)
             ""))

(ert-deftest rat-kingdom-gh-read-test-bin-directory ()
  (should (file-executable-p (rat-kingdom-gh-read-test--script))))

(ert-deftest rat-kingdom-gh-read-test-allowed ()
  (dolist (arguments '(("pr" "view" "1" "-R" "DopplerTest/admin" "--comments")
                       ("pr" "list" "--json" "number,title" "--jq" ".[].title")
                       ("pr" "diff" "12")
                       ("pr" "checks" "12")
                       ("pr" "status")
                       ("issue" "view" "3" "--comments")
                       ("issue" "list" "--state" "all")
                       ("issue" "status")
                       ("run" "view" "99" "--log")
                       ("run" "view" "99" "--log-failed")
                       ("run" "list" "--limit" "5")
                       ("repo" "view" "owner/repo")
                       ("release" "view" "v1.0")
                       ("release" "list")
                       ("search" "repos" "rat kingdom")
                       ("search" "issues" "bug")
                       ("search" "prs" "--state=open")
                       ("search" "code" "defun")
                       ("search" "commits" "fix")
                       ("workflow" "view" "ci.yml")
                       ("workflow" "list")))
    (let ((result (apply #'rat-kingdom-gh-read-test--run arguments)))
      (should (equal (list arguments (nth 0 result) (nth 1 result))
                     (list arguments 0
                           (rat-kingdom-gh-read-test--passed arguments)))))))

(ert-deftest rat-kingdom-gh-read-test-refused ()
  (dolist (arguments '(()
                       ("pr")
                       ("api" "/user")
                       ("api" "-X" "POST" "repos/o/r/issues")
                       ("pr" "create" "--fill")
                       ("pr" "merge" "12")
                       ("pr" "comment" "12" "--body" "hi")
                       ("pr" "edit" "12")
                       ("pr" "close" "12")
                       ("pr" "checkout" "12")
                       ("issue" "create")
                       ("issue" "close" "3")
                       ("repo" "delete" "owner/repo")
                       ("repo" "clone" "owner/repo")
                       ("release" "create" "v2")
                       ("run" "rerun" "99")
                       ("workflow" "run" "ci.yml")
                       ("secret" "set" "TOKEN")
                       ("auth" "token")
                       ("-R" "owner/repo" "pr" "view")
                       ("pr" "view" "--web")
                       ("pr" "view" "12" "--web=true")
                       ("pr" "view" "-w")
                       ("pr" "view" "12" "-cw")))
    (let ((result (apply #'rat-kingdom-gh-read-test--run arguments)))
      (should (equal (list arguments (/= 0 (nth 0 result)) (nth 1 result))
                     (list arguments t "")))
      ;; The refusal says what is allowed.
      (should (string-search "pr view|list|diff|checks|status"
                             (nth 2 result))))))

(ert-deftest rat-kingdom-gh-read-test-on-agents-path ()
  (let* ((environment (rat-kingdom-agent-shell-environment
                       "S-1" '("PATH=/usr/bin:/bin")))
         (path (split-string (getenv-internal "PATH" environment)
                             path-separator)))
    (should (equal (car path)
                   (directory-file-name
                    (rat-kingdom-agent-shell-bin-directory))))
    (should (equal (cdr path) '("/usr/bin" "/bin")))))

(provide 'rat-kingdom-gh-read-test)
;;; rat-kingdom-gh-read-test.el ends here
