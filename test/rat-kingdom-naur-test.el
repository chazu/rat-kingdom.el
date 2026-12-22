;;; rat-kingdom-naur-test.el --- Tests for naur.el's tools -*- lexical-binding: t; -*-

;;; Commentary:

;; The tests do not need naur.el.  A fake `naur-tool-specs' and
;; `naur-focus-mode' stand in for it.  Tools are called with
;; `rat-kingdom-mcp-call', as the endpoint calls them, in the fixture of
;; rat-kingdom-story-test.el.  Two tests load rat-kingdom in a fresh
;; `emacs -Q --batch': one without naur.el, and one with a naur.el that
;; fails to load.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'rat-kingdom-test-helper)
(require 'rat-kingdom)
(require 'rat-kingdom-naur)
(require 'rat-kingdom-story-test)

(defvar rat-kingdom-naur-test--calls nil
  "The calls of the fake naur tools, newest first: (NAME ENV ARGS).")

(defvar rat-kingdom-naur-test--focus nil
  "The arguments the fake `naur-focus-mode' was called with, newest first.")

(defun rat-kingdom-naur-test--specs ()
  "Return the specs of the fake naur tools."
  (list
   (list :name "list_headings" :roles '(naur naur-survey naur-explore)
         :description "List the headings."
         :args nil
         :function (lambda (env args)
                     (push (list "list_headings" env args)
                           rat-kingdom-naur-test--calls)
                     "Title: Theory"))
   (list :name "propose_heading" :roles '(naur naur-survey)
         :description "Add a heading."
         :args '((:name "title" :type string :description "The title."))
         :function (lambda (env args)
                     (push (list "propose_heading" env args)
                           rat-kingdom-naur-test--calls)
                     (funcall (plist-get env :send)
                              (format "Added %s" (alist-get 'title args)))
                     "Added."))
   (list :name "check_theory" :roles '(naur)
         :description "Check the theory."
         :args nil
         :function (lambda (_env _args)
                     (error "There is no theory document docs/theory.md")))))

(defmacro rat-kingdom-naur-test--with-naur (&rest body)
  "Run BODY as if naur.el were loaded, with its fake tools registered.
The registered tools are bound to a copy, so other tests do not see
them."
  (declare (indent 0) (debug t))
  `(let ((rat-kingdom-mcp--tools (copy-sequence rat-kingdom-mcp--tools))
         (rat-kingdom-naur-test--calls nil)
         (rat-kingdom-naur-test--focus nil))
     (cl-letf (((symbol-function 'rat-kingdom-naur-available-p)
                (lambda () t))
               ((symbol-function 'naur-tool-specs)
                #'rat-kingdom-naur-test--specs)
               ((symbol-function 'naur-focus-mode)
                (lambda (&optional arg)
                  (push arg rat-kingdom-naur-test--focus))))
       (rat-kingdom-naur-register-tools)
       ,@body)))

(defun rat-kingdom-naur-test--run (space id role worktree)
  "Record the run ID in SPACE in the repository demo, in ROLE and WORKTREE.
Give it a handle, so that the fixture's backend can send to it."
  (rat-kingdom-run-create space :id id :repo "demo" :role role
                          :worktree worktree)
  (puthash id id rat-kingdom-run--handles))

(defun rat-kingdom-naur-test--call (id role name &rest arguments)
  "Call the tool NAME as the run ID in ROLE with ARGUMENTS, an alist.
Return (TEXT . FAILED)."
  (rat-kingdom-mcp-call (list :run id :role role) name arguments))

;;;; Registration

(ert-deftest rat-kingdom-naur-test-roles ()
  (should (equal rat-kingdom-naur-roles '(naur naur-survey naur-explore))))

(ert-deftest rat-kingdom-naur-test-registers-tools-for-their-roles ()
  (rat-kingdom-naur-test--with-naur
    (should (equal (rat-kingdom-mcp-tool-names 'naur)
                   '("read_doc" "note_fact" "list_headings" "propose_heading"
                     "check_theory")))
    (should (equal (rat-kingdom-mcp-tool-names 'naur-survey)
                   '("read_doc" "note_fact" "list_headings" "propose_heading")))
    (should (equal (rat-kingdom-mcp-tool-names 'naur-explore)
                   '("read_doc" "note_fact" "list_headings")))
    ;; The consul keeps its own tools and gets none of naur's.
    (let ((consul (rat-kingdom-mcp-tool-names 'consul)))
      (should (member "read_doc" consul))
      (should (member "note_fact" consul))
      (should-not (member "list_headings" consul)))
    ;; The shared tools are the consul's: the same function.
    (dolist (name rat-kingdom-naur-shared-tools)
      (should (eq (plist-get (cl-find name (rat-kingdom-mcp--tools-for 'naur)
                                      :key (lambda (tool) (plist-get tool :name))
                                      :test #'equal)
                             :function)
                  (plist-get (cl-find name (rat-kingdom-mcp--tools-for 'consul)
                                      :key (lambda (tool) (plist-get tool :name))
                                      :test #'equal)
                             :function))))
    ;; The schema is the spec's.
    (let ((tool (cl-find "propose_heading" (rat-kingdom-mcp-tool-list 'naur)
                         :key (lambda (tool) (plist-get tool :name))
                         :test #'equal)))
      (should (equal (plist-get tool :description) "Add a heading."))
      (should (equal (plist-get (plist-get tool :inputSchema) :required)
                     ["title"])))))

(ert-deftest rat-kingdom-naur-test-registering-again-adds-nothing ()
  (rat-kingdom-naur-test--with-naur
    (let ((count (length rat-kingdom-mcp--tools)))
      (rat-kingdom-naur-register-tools)
      (rat-kingdom-naur-register-tools)
      (should (eql (length rat-kingdom-mcp--tools) count))
      (dolist (role (cons 'consul rat-kingdom-naur-roles))
        (let ((names (rat-kingdom-mcp-tool-names role)))
          (should (equal names (cl-remove-duplicates names :test #'equal))))))))

(ert-deftest rat-kingdom-naur-test-without-naur-registers-nothing ()
  (let ((rat-kingdom-mcp--tools (copy-sequence rat-kingdom-mcp--tools))
        (focus nil))
    (cl-letf (((symbol-function 'rat-kingdom-naur-available-p)
               (lambda () nil))
              ((symbol-function 'naur-focus-mode)
               (lambda (&optional arg) (push arg focus))))
      (let ((tools rat-kingdom-mcp--tools))
        (should-not (rat-kingdom-naur-register-tools))
        (should (eq rat-kingdom-mcp--tools tools))
        (dolist (role rat-kingdom-naur-roles)
          (should-not (rat-kingdom-mcp-tool-names role)))
        (should-not (rat-kingdom-naur-mode-on))
        (should-not focus)))))

(ert-deftest rat-kingdom-naur-test-not-available-without-naur ()
  ;; naur.el is not a dependency, so the test Emacs has not loaded it.
  (unless (featurep 'naur)
    (should-not (rat-kingdom-naur-available-p))
    (dolist (role rat-kingdom-naur-roles)
      (should-not (rat-kingdom-mcp-tool-names role)))))

;;;; Calling the tools

(ert-deftest rat-kingdom-naur-test-env-of-the-calling-run ()
  (rat-kingdom-story-test-with-repo (space path)
    (rat-kingdom-naur-test--with-naur
      (rat-kingdom-naur-test--run space "N-1" 'naur-survey "/work/tree/")
      (let ((answer (rat-kingdom-naur-test--call
                     "N-1" 'naur-survey "propose_heading"
                     '(title . "Parser"))))
        (should (equal answer '("Added." . nil))))
      (pcase-let ((`(,name ,env ,args) (car rat-kingdom-naur-test--calls)))
        (should (equal name "propose_heading"))
        (should (equal args '((title . "Parser"))))
        (should (equal (plist-get env :root) "/work/tree/"))
        (should (equal (plist-get env :checkout)
                       (plist-get (rat-kingdom-repo-get space "demo") :path)))
        (should (equal (file-name-as-directory (plist-get env :checkout))
                       (file-name-as-directory path)))
        (should (eq (plist-get env :role) 'naur-survey))
        ;; :send gives the run's agent a prompt, through the backend.
        (should (equal rat-kingdom-story-test--sent
                       '(("N-1" . "Added Parser"))))
        (should (funcall (plist-get env :send) "Again"))
        (should (equal (car rat-kingdom-story-test--sent) '("N-1" . "Again")))
        ;; An agent in a turn does not take it.
        (let ((rat-kingdom-story-test--busy t))
          (should-not (funcall (plist-get env :send) "Busy")))))))

(ert-deftest rat-kingdom-naur-test-env-role-of-each-role ()
  (rat-kingdom-story-test-with-repo (space path)
    (ignore path)
    (rat-kingdom-naur-test--with-naur
      (dolist (role rat-kingdom-naur-roles)
        (let ((id (format "N-%s" role)))
          (rat-kingdom-naur-test--run space id role "/w/")
          (should-not (cdr (rat-kingdom-naur-test--call
                            id role "list_headings")))
          (should (eq (plist-get (nth 1 (car rat-kingdom-naur-test--calls))
                                 :role)
                      role)))))))

(ert-deftest rat-kingdom-naur-test-tool-error-is-a-failed-call ()
  (rat-kingdom-story-test-with-repo (space path)
    (ignore path)
    (rat-kingdom-naur-test--with-naur
      (rat-kingdom-naur-test--run space "N-1" 'naur "/w/")
      (should (equal (rat-kingdom-naur-test--call "N-1" 'naur "check_theory")
                     '("Error: There is no theory document docs/theory.md"
                       . t)))
      ;; A tool the role is not offered does not exist for it.
      (should (cdr (rat-kingdom-naur-test--call
                    "N-1" 'naur-explore "check_theory"))))))

(ert-deftest rat-kingdom-naur-test-shared-tools-work-for-naur-roles ()
  (rat-kingdom-story-test-with-repo (space path)
    (ignore path)
    (rat-kingdom-naur-test--with-naur
      (rat-kingdom-naur-test--run space "N-1" 'naur-explore "/w/")
      (let ((answer (rat-kingdom-naur-test--call
                     "N-1" 'naur-explore "note_fact"
                     '(fact . "The parser skips fences."))))
        (should-not (cdr answer))
        (should (string-prefix-p "Recorded fact" (car answer))))
      (should (equal (plist-get (plist-get (car (rat-kingdom-space-scan
                                                 space '(fact)))
                                           :payload)
                                :run)
                     "N-1"))
      (should (equal (rat-kingdom-naur-test--call
                      "N-1" 'naur-explore "read_doc" '(id . "D-0000"))
                     '("Error: There is no doc D-0000 in demo" . t))))))

;;;; naur-focus-mode

(ert-deftest rat-kingdom-naur-test-mode-turns-on-focus ()
  (rat-kingdom-naur-test--with-naur
    (rat-kingdom-naur-mode-on)
    (should (equal rat-kingdom-naur-test--focus '(1)))))

;;;; A fresh Emacs

(defun rat-kingdom-naur-test--fresh (form &rest directories)
  "Evaluate FORM in a fresh Emacs with rat-kingdom and DIRECTORIES on the path.
Return (STATUS . OUTPUT), with standard error in OUTPUT too."
  (with-temp-buffer
    (let ((status (apply #'call-process
                         (expand-file-name invocation-name invocation-directory)
                         nil t nil
                         "-Q" "--batch" "-L" (rat-kingdom--directory)
                         (append (mapcan (lambda (dir) (list "-L" dir))
                                         directories)
                                 (list "--eval" (prin1-to-string form))))))
      (cons status (buffer-string)))))

(defconst rat-kingdom-naur-test--probe
  '(progn
     (require 'rat-kingdom)
     (princ (format "RESULT %S\n"
                    (list (rat-kingdom-naur-available-p)
                          (featurep 'naur)
                          (and rat-kingdom-naur-load-error t)
                          (rat-kingdom-mcp-tool-names 'naur)))))
  "What a fresh Emacs is asked about rat-kingdom-naur.")

(defun rat-kingdom-naur-test--result (output)
  "Return what the probe printed in OUTPUT."
  (and (string-match "^RESULT \\(.*\\)$" output)
       (car (read-from-string (match-string 1 output)))))

(ert-deftest rat-kingdom-naur-test-fresh-emacs-without-naur ()
  (pcase-let ((`(,status . ,output)
               (rat-kingdom-naur-test--fresh rat-kingdom-naur-test--probe)))
    (should (eql status 0))
    (should (equal (rat-kingdom-naur-test--result output) '(nil nil nil nil)))
    (should-not (string-match-p "[Ww]arning\\|[Ee]rror" output))))

(ert-deftest rat-kingdom-naur-test-fresh-emacs-with-a-broken-naur ()
  ;; A naur.el whose own dependency is missing.
  (let ((directory (make-temp-file "rat-kingdom-naur" t)))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "naur.el" directory)
            (insert ";;; naur.el --- fake -*- lexical-binding: t; -*-\n"
                    "(require 'rat-kingdom-naur-test-no-such-feature)\n"
                    "(provide 'naur)\n"))
          (pcase-let ((`(,status . ,output)
                       (rat-kingdom-naur-test--fresh
                        rat-kingdom-naur-test--probe directory)))
            (should (eql status 0))
            (should (equal (rat-kingdom-naur-test--result output)
                           '(nil nil t nil)))))
      (delete-directory directory t))))

(provide 'rat-kingdom-naur-test)
;;; rat-kingdom-naur-test.el ends here
