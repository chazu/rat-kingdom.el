;;; rat-kingdom-tag-test.el --- Tests for publishing a tag -*- lexical-binding: t; -*-

;;; Commentary:

;; Batch tests for `rat-kingdom-git-publish-tag' and the tag argument
;; of the king's `publish' (doc D-5946, tests 2 to 10 and 12).
;; Pushes go to a disposable bare repository in a temporary directory,
;; with a real Git.

;;; Code:

(require 'ert)
(require 'rat-kingdom-test-helper)
(require 'rat-kingdom)
(require 'rat-kingdom-push-test)
(require 'rat-kingdom-push-guard-test)

(defun rat-kingdom-tag-test--remote-tag (remote tag)
  "Return the object TAG is at in the bare repository REMOTE, or nil."
  (and (rat-kingdom-git-ok-p remote "rev-parse" "--verify" "--quiet"
                             (concat "refs/tags/" tag))
       (rat-kingdom-git remote "rev-parse" (concat "refs/tags/" tag))))

(defun rat-kingdom-tag-test--receipts (space)
  "Return the number of `published' tuples in SPACE."
  (length (rat-kingdom-space-scan space '(published))))

(defun rat-kingdom-tag-test--refused (space remote tag pattern thunk)
  "Check that THUNK signals an error whose text matches PATTERN.
Also check that it wrote no receipt to SPACE and left TAG on REMOTE
as it was."
  (let ((receipts (rat-kingdom-tag-test--receipts space))
        (before (rat-kingdom-tag-test--remote-tag remote tag)))
    (let ((err (should-error (funcall thunk))))
      (should (string-match-p pattern (error-message-string err))))
    (should (= (rat-kingdom-tag-test--receipts space) receipts))
    (should (equal (rat-kingdom-tag-test--remote-tag remote tag) before))))

(ert-deftest rat-kingdom-tag-test-annotated ()
  ;; Test 2: a new annotated tag, after main is on the remote.
  (rat-kingdom-push-guard-test-with-remote (space path remote)
    (rat-kingdom-git-publish space "demo" "main")
    (rat-kingdom-git path "tag" "-a" "-m" "demo 0.1.0" "v0.1.0" "main")
    (let* ((object (rat-kingdom-git path "rev-parse" "refs/tags/v0.1.0"))
           (commit (rat-kingdom-git-rev path "main"))
           (receipt (rat-kingdom-git-publish-tag space "demo" "v0.1.0"))
           (payload (plist-get receipt :payload)))
      (should-not (equal object commit))
      ;; The remote has the tag object, not the commit.
      (should (equal (rat-kingdom-tag-test--remote-tag remote "v0.1.0") object))
      (should (eq (plist-get receipt :category) 'published))
      (should (equal (plist-get receipt :scope) "demo"))
      (should (equal (plist-get receipt :identity) "refs/tags/v0.1.0"))
      (should (equal (plist-get payload :tag) "v0.1.0"))
      (should (equal (plist-get payload :kind) "annotated"))
      (should (equal (plist-get payload :commit) commit))
      (should-not (plist-get payload :old))
      (should (equal (plist-get payload :new) object))
      (should (equal (plist-get payload :remote) "origin"))
      (should (equal (plist-get payload :url) remote))
      (should (equal (plist-get payload :actor) "user"))
      (should (plist-get payload :time))
      (should-not (plist-get payload :version))
      (should-not (plist-get payload :branch))
      (should (equal (rat-kingdom-git-publish-describe receipt)
                     (format "Pushed tag v0.1.0 of demo to origin (%s): new \
annotated tag at %s. No version file was found, so the version was not \
checked."
                             remote (substring commit 0 12)))))))

(ert-deftest rat-kingdom-tag-test-lightweight ()
  ;; Test 3: a lightweight tag.
  (rat-kingdom-push-guard-test-with-remote (space path remote)
    (rat-kingdom-git-publish space "demo" "main")
    (rat-kingdom-git path "tag" "light" "main")
    (let ((receipt (rat-kingdom-git-publish-tag space "demo" "light")))
      (should (equal (rat-kingdom-tag-test--remote-tag remote "light")
                     (rat-kingdom-git-rev path "main")))
      (should (equal (plist-get (plist-get receipt :payload) :kind)
                     "lightweight"))
      (should (string-search "new lightweight tag"
                             (rat-kingdom-git-publish-describe receipt))))))

(ert-deftest rat-kingdom-tag-test-again ()
  ;; Test 4: the same tag again changes nothing.
  (rat-kingdom-push-guard-test-with-remote (space path remote)
    (rat-kingdom-git-publish space "demo" "main")
    (rat-kingdom-git path "tag" "-a" "-m" "demo 0.1.0" "v0.1.0" "main")
    (rat-kingdom-git-publish-tag space "demo" "v0.1.0")
    (let* ((object (rat-kingdom-tag-test--remote-tag remote "v0.1.0"))
           (receipt (rat-kingdom-git-publish-tag space "demo" "v0.1.0"))
           (payload (plist-get receipt :payload)))
      (should (equal (rat-kingdom-tag-test--remote-tag remote "v0.1.0") object))
      (should (equal (plist-get payload :old) object))
      (should (equal (plist-get payload :new) object))
      (should (= (rat-kingdom-tag-test--receipts space) 3))
      (should (equal (rat-kingdom-git-publish-describe receipt)
                     (format "Tag v0.1.0 of demo is already on origin (%s) at \
%s; nothing changed."
                             remote (substring (plist-get payload :commit)
                                               0 12)))))))

(ert-deftest rat-kingdom-tag-test-remote-has-another ()
  ;; Test 5 (R6): the remote has the tag at another object.
  (rat-kingdom-push-guard-test-with-remote (space path remote)
    (let ((first (rat-kingdom-git-rev path "main")))
      (rat-kingdom-story-test--commit path "a" "a\n" "Second")
      (rat-kingdom-git-publish space "demo" "main")
      (rat-kingdom-git path "tag" "-a" "-m" "demo 0.1.0" "v0.1.0" "main")
      (rat-kingdom-git remote "update-ref" "refs/tags/v0.1.0" first)
      (rat-kingdom-tag-test--refused
       space remote "v0.1.0"
       (format "\\`origin has tag v0.1.0 at %s, not .*rk never moves or \
deletes a tag\\'"
               (substring first 0 12))
       (lambda () (rat-kingdom-git-publish-tag space "demo" "v0.1.0")))
      ;; The remote's tag peels to the same commit as ours.
      (rat-kingdom-git remote "update-ref" "refs/tags/v0.1.0"
                       (rat-kingdom-git-rev path "main"))
      (rat-kingdom-tag-test--refused
       space remote "v0.1.0" "release is already on origin"
       (lambda () (rat-kingdom-git-publish-tag space "demo" "v0.1.0"))))))

(ert-deftest rat-kingdom-tag-test-commit-not-on-remote ()
  ;; Test 6 (R7): the tag's commit is on no branch of the remote.
  (rat-kingdom-push-guard-test-with-remote (space path remote)
    (rat-kingdom-git-publish space "demo" "main")
    (rat-kingdom-story-test--commit path "a" "a\n" "Local only")
    (rat-kingdom-git path "tag" "-a" "-m" "demo 0.2.0" "v0.2.0" "main")
    (rat-kingdom-tag-test--refused
     space remote "v0.2.0"
     "\\`Commit [0-9a-f]\\{12\\} is on no branch of origin\\.  Publish the \
branch first\\'"
     (lambda () (rat-kingdom-git-publish-tag space "demo" "v0.2.0")))
    ;; A remote branch whose tip is not here: the answer says to fetch.
    (let ((clone (expand-file-name "../clone" path)))
      (rat-kingdom-git path "clone" "-q" remote clone)
      (rat-kingdom-git clone "config" "user.name" "Test")
      (rat-kingdom-git clone "config" "user.email" "test@example.com")
      (rat-kingdom-story-test--commit clone "b" "b\n" "Elsewhere")
      (rat-kingdom-git clone "push" "-q" "origin" "HEAD:refs/heads/other"))
    (rat-kingdom-tag-test--refused
     space remote "v0.2.0" "fetch first (repo_sync)"
     (lambda () (rat-kingdom-git-publish-tag space "demo" "v0.2.0")))
    ;; Publish main, then the same call passes.
    (rat-kingdom-git-publish space "demo" "main")
    (rat-kingdom-git-publish-tag space "demo" "v0.2.0")
    (should (equal (rat-kingdom-tag-test--remote-tag remote "v0.2.0")
                   (rat-kingdom-git path "rev-parse" "refs/tags/v0.2.0")))))

(ert-deftest rat-kingdom-tag-test-refusals ()
  ;; Test 10: R1 to R4, R9 and R11.  Each changes nothing.
  (rat-kingdom-push-guard-test-with-remote (space path remote)
    (rat-kingdom-git-publish space "demo" "main")
    (rat-kingdom-git path "tag" "v1" "main")
    (rat-kingdom-git path "tag" "treetag" "main^{tree}")
    (rat-kingdom-king-test--start space)
    (cl-flet ((refused (pattern thunk)
                (rat-kingdom-tag-test--refused space remote "v1" pattern thunk)))
      ;; R3: not tag names.
      (dolist (name '("-v1" "+v1" "v1:x" "v1..2" "" "a b" nil))
        (refused "\\`Not a tag name"
                 (lambda () (rat-kingdom-git-publish-tag space "demo" name))))
      ;; R2: an unknown repository or remote.
      (refused "no repository called nope"
               (lambda () (rat-kingdom-git-publish-tag space "nope" "v1")))
      (refused "demo has no remote called elsewhere"
               (lambda () (rat-kingdom-git-publish-tag space "demo" "v1"
                                                       :remote "elsewhere")))
      ;; R4: no such local tag.
      (refused "\\`demo has no tag v9\\.  Make it first\\'"
               (lambda () (rat-kingdom-git-publish-tag space "demo" "v9")))
      ;; R9: a tag of a tree.
      (refused "\\`treetag does not point to a commit\\'"
               (lambda () (rat-kingdom-git-publish-tag space "demo" "treetag")))
      ;; R11: Git refuses the push.
      (let ((hook (expand-file-name "hooks/pre-receive" remote)))
        (with-temp-file hook (insert "#!/bin/sh\nexit 1\n"))
        (set-file-modes hook #o755)
        (refused "Pushing tag v1 of demo to origin failed; nothing was \
forced"
                 (lambda () (rat-kingdom-git-publish-tag space "demo" "v1")))
        (delete-file hook))
      ;; R1, through the king's tool: both, or neither.
      (dolist (arguments '(((repo . "demo"))
                           ((repo . "demo") (branch . "main") (tag . "v1"))
                           ((repo . "demo") (branch . "") (tag . ""))))
        (let ((receipts (rat-kingdom-tag-test--receipts space))
              (answer (apply #'rat-kingdom-king-test--call "publish" arguments)))
          (should (cdr answer))
          (should (string-search "Give exactly one of branch and tag"
                                 (car answer)))
          (should (= (rat-kingdom-tag-test--receipts space) receipts))))
      (should-not (rat-kingdom-tag-test--remote-tag remote "v1")))))

(ert-deftest rat-kingdom-tag-test-king ()
  ;; Test 12: the king's publish with a tag.
  (rat-kingdom-push-guard-test-with-remote (space path remote)
    (rat-kingdom-king-test--start space)
    (rat-kingdom-git path "tag" "-a" "-m" "demo 0.1.0" "v0.1.0" "main")
    ;; Not yet: main is not on the remote.
    (let ((answer (rat-kingdom-king-test--call "publish" '(repo . "demo")
                                               '(tag . "v0.1.0"))))
      (should (cdr answer))
      (should (string-search "Publish the branch first" (car answer))))
    (rat-kingdom-king-test--ok "publish" '(repo . "demo") '(branch . "main"))
    (should (string-search
             "new annotated tag"
             (rat-kingdom-king-test--ok "publish" '(repo . "demo")
                                        '(tag . "v0.1.0"))))
    (should (equal (rat-kingdom-tag-test--remote-tag remote "v0.1.0")
                   (rat-kingdom-git path "rev-parse" "refs/tags/v0.1.0")))
    (let ((receipt (rat-kingdom-space-rd
                    space '(published :scope "demo"
                                      :identity "refs/tags/v0.1.0"))))
      (should (equal (plist-get (plist-get receipt :payload) :actor) "king")))
    (should (string-search
             "nothing changed"
             (rat-kingdom-king-test--ok "publish" '(repo . "demo")
                                        '(tag . "v0.1.0")
                                        '(remote . "origin"))))
    (should (string-search
             "To push a tag, give tag and not branch"
             (replace-regexp-in-string
              "[ \n]+" " "
              (plist-get (cl-find "publish" rat-kingdom-mcp--tools
                                  :key (lambda (tool) (plist-get tool :name))
                                  :test #'equal)
                         :description))))))

;;;; Version check (R8)

(defun rat-kingdom-tag-test--tag (space path tag)
  "Make the annotated tag TAG at main of PATH, publish main, return a thunk.
The thunk publishes TAG of the repository demo in SPACE."
  (rat-kingdom-git-publish space "demo" "main")
  (rat-kingdom-git path "tag" "-f" "-a" "-m" tag tag "main")
  (lambda () (rat-kingdom-git-publish-tag space "demo" tag)))

(ert-deftest rat-kingdom-tag-test-version-name ()
  (should (equal (rat-kingdom-git-version-name "v0.2.0") "0.2.0"))
  (should (equal (rat-kingdom-git-version-name "0.2") "0.2"))
  (should (equal (rat-kingdom-git-version-name "v1.2.3-rc.1+build.5")
                 "1.2.3-rc.1+build.5"))
  (dolist (name '("before-refactor" "v1" "vv1.2" "v1.2.3.4" "release-1.2"
                  "v1.x" "" nil))
    (should-not (rat-kingdom-git-version-name name))))

(ert-deftest rat-kingdom-tag-test-version-el ()
  ;; Test 7 (R8): an Emacs Lisp header at the commit.
  (rat-kingdom-push-guard-test-with-remote (space path remote)
    (rat-kingdom-story-test--commit
     path "demo.el"
     ";;; demo.el --- Demo -*- lexical-binding: t; -*-\n\n;; Version: 0.1.0\n"
     "Add demo.el")
    (let ((commit (rat-kingdom-git-rev path "main")))
      (should (equal (rat-kingdom-git-versions-at path commit)
                     '(("demo.el" . "0.1.0"))))
      ;; A tag with another version is refused.
      (rat-kingdom-tag-test--refused
       space remote "v0.2.0"
       (format "\\`Tag v0\\.2\\.0 of demo says 0\\.2\\.0, but demo\\.el at %s \
says 0\\.1\\.0\\'"
               (substring commit 0 12))
       (rat-kingdom-tag-test--tag space path "v0.2.0"))
      ;; 0.1 does not match 0.1.0.
      (rat-kingdom-tag-test--refused
       space remote "v0.1" "demo\\.el at [0-9a-f]+ says 0\\.1\\.0"
       (rat-kingdom-tag-test--tag space path "v0.1"))
      ;; The working tree does not count: only the file at the commit.
      (with-temp-file (expand-file-name "demo.el" path)
        (insert ";;; demo.el --- Demo\n\n;; Version: 0.2.0\n"))
      (rat-kingdom-tag-test--refused
       space remote "v0.2.0" "says 0\\.1\\.0"
       (lambda () (rat-kingdom-git-publish-tag space "demo" "v0.2.0")))
      (let* ((receipt (funcall (rat-kingdom-tag-test--tag space path "v0.1.0")))
             (payload (plist-get receipt :payload)))
        (should (rat-kingdom-tag-test--remote-tag remote "v0.1.0"))
        (should (equal (plist-get payload :version) "0.1.0"))
        (should (equal (plist-get payload :version-files) '("demo.el")))
        (should (string-suffix-p
                 (format "new annotated tag at %s. Version 0.1.0 in demo.el \
matches." (substring commit 0 12))
                 (rat-kingdom-git-publish-describe receipt)))))))

(ert-deftest rat-kingdom-tag-test-version-headers ()
  ;; Package-Version comes before Version, and only the first 40 lines count.
  (rat-kingdom-push-guard-test-with-remote (_space path _remote)
    (rat-kingdom-story-test--commit
     path "a.el" ";;; a.el\n;; Version: 1.0\n;; Package-Version: 1.0.1\n" "a")
    (rat-kingdom-story-test--commit
     path "b.el" (concat ";;; b.el\n" (make-string 45 ?\n) ";; Version: 9.9\n")
     "b")
    (rat-kingdom-story-test--commit path "c.txt" ";; Version: 7.7\n" "c")
    (should (equal (rat-kingdom-git-versions-at
                    path (rat-kingdom-git-rev path "main"))
                   '(("a.el" . "1.0.1"))))))

(ert-deftest rat-kingdom-tag-test-version-none ()
  ;; Test 8: no version file, and a tag that is not a version name.
  (rat-kingdom-push-guard-test-with-remote (space path remote)
    (let ((receipt (funcall (rat-kingdom-tag-test--tag space path "v1.0.0"))))
      (should-not (plist-get (plist-get receipt :payload) :version))
      (should (string-suffix-p
               "No version file was found, so the version was not checked."
               (rat-kingdom-git-publish-describe receipt))))
    (rat-kingdom-story-test--commit
     path "demo.el" ";;; demo.el\n;; Version: 0.1.0\n" "Add demo.el")
    (let ((receipt (funcall (rat-kingdom-tag-test--tag space path
                                                       "before-refactor"))))
      (should (rat-kingdom-tag-test--remote-tag remote "before-refactor"))
      (should-not (plist-get (plist-get receipt :payload) :version))
      (should (string-suffix-p
               "new annotated tag at %s."
               (replace-regexp-in-string
                "[0-9a-f]\\{12\\}\\.\\'" "%s."
                (rat-kingdom-git-publish-describe receipt)))))
    (should-not (rat-kingdom-git-version-check
                 path (rat-kingdom-git-rev path "main") "before-refactor"))))

(ert-deftest rat-kingdom-tag-test-version-pkg-el ()
  ;; Test 9: NAME-pkg.el gives the version of its define-package.
  (rat-kingdom-push-guard-test-with-remote (space path remote)
    (rat-kingdom-story-test--commit
     path "demo-pkg.el"
     ";;; -*- no-byte-compile: t -*-\n(define-package \"demo\" \"0.3.0\" \
\"Demo\" '((emacs \"29.1\")))\n"
     "Add demo-pkg.el")
    (should (equal (rat-kingdom-git-versions-at
                    path (rat-kingdom-git-rev path "main"))
                   '(("demo-pkg.el" . "0.3.0"))))
    (rat-kingdom-tag-test--refused
     space remote "v0.3.1" "demo-pkg\\.el at [0-9a-f]+ says 0\\.3\\.0"
     (rat-kingdom-tag-test--tag space path "v0.3.1"))
    (funcall (rat-kingdom-tag-test--tag space path "v0.3.0"))
    (should (rat-kingdom-tag-test--remote-tag remote "v0.3.0"))))

(ert-deftest rat-kingdom-tag-test-version-package-json ()
  ;; Test 9: package.json gives its top-level version only.
  (rat-kingdom-push-guard-test-with-remote (space path remote)
    (rat-kingdom-story-test--commit
     path "package.json"
     "{\"name\": \"demo\",\n \"dependencies\": {\"x\": {\"version\": \"9.9.9\"}},\n \
\"version\": \"1.2.0\"}\n"
     "Add package.json")
    (should (equal (rat-kingdom-git-versions-at
                    path (rat-kingdom-git-rev path "main"))
                   '(("package.json" . "1.2.0"))))
    (rat-kingdom-tag-test--refused
     space remote "v1.2.1" "package\\.json at [0-9a-f]+ says 1\\.2\\.0"
     (rat-kingdom-tag-test--tag space path "v1.2.1"))
    (should (string-suffix-p
             "Version 1.2.0 in package.json matches."
             (rat-kingdom-git-publish-describe
              (funcall (rat-kingdom-tag-test--tag space path "v1.2.0")))))))

(ert-deftest rat-kingdom-tag-test-version-cargo ()
  ;; Test 9: Cargo.toml gives the version of [package] or [workspace.package].
  (rat-kingdom-push-guard-test-with-remote (space path remote)
    (rat-kingdom-story-test--commit
     path "Cargo.toml"
     "[workspace]\nversion = \"8.8.8\"\n\n[package]\nname = \"demo\"\n\
version = \"0.4.0\" # the release\n\n[dependencies]\nx = { version = \"1\" }\n\
\n[[bin]]\nversion = \"7.7.7\"\n"
     "Add Cargo.toml")
    (should (equal (rat-kingdom-git-versions-at
                    path (rat-kingdom-git-rev path "main"))
                   '(("Cargo.toml" . "0.4.0"))))
    (rat-kingdom-story-test--commit
     path "Cargo.toml"
     "[workspace.package]\nversion = '0.5.0'\n\n[package]\nname = \"demo\"\n\
version.workspace = true\n"
     "Use the workspace version")
    (should (equal (rat-kingdom-git-versions-at
                    path (rat-kingdom-git-rev path "main"))
                   '(("Cargo.toml" . "0.5.0"))))
    (rat-kingdom-tag-test--refused
     space remote "v0.4.0" "Cargo\\.toml at [0-9a-f]+ says 0\\.5\\.0"
     (rat-kingdom-tag-test--tag space path "v0.4.0"))))

(ert-deftest rat-kingdom-tag-test-version-pyproject ()
  ;; Test 9: pyproject.toml gives the version of [project], unless dynamic.
  (rat-kingdom-push-guard-test-with-remote (space path remote)
    (rat-kingdom-story-test--commit
     path "pyproject.toml"
     "[build-system]\nrequires = [\"hatchling\"]\n\n[project]\nname = \"demo\"\n\
version = \"2.0.0\"\n\n[tool.x]\nversion = \"3\"\n"
     "Add pyproject.toml")
    (should (equal (rat-kingdom-git-versions-at
                    path (rat-kingdom-git-rev path "main"))
                   '(("pyproject.toml" . "2.0.0"))))
    (rat-kingdom-story-test--commit
     path "pyproject.toml"
     "[project]\nname = \"demo\"\ndynamic = [\n  \"readme\",\n  \"version\",\n]\n\
\n[tool.hatch.version]\npath = \"demo/__init__.py\"\n"
     "Make the version dynamic")
    (should-not (rat-kingdom-git-versions-at
                 path (rat-kingdom-git-rev path "main")))
    (funcall (rat-kingdom-tag-test--tag space path "v9.0.0"))
    (should (rat-kingdom-tag-test--remote-tag remote "v9.0.0"))))

(ert-deftest rat-kingdom-tag-test-version-several ()
  ;; Every file that disagrees is named.  Files below the top are not read.
  (rat-kingdom-push-guard-test-with-remote (space path remote)
    (make-directory (expand-file-name "lisp" path))
    (rat-kingdom-story-test--commit
     path "lisp/inner.el" ";;; inner.el\n;; Version: 5.0.0\n" "Inner")
    (rat-kingdom-story-test--commit
     path "demo.el" ";;; demo.el\n;; Version: 0.6.0\n" "Lisp")
    (rat-kingdom-story-test--commit
     path "package.json" "{\"version\": \"0.7.0\"}" "JSON")
    (rat-kingdom-story-test--commit
     path "demo-pkg.el" "(define-package \"demo\" \"0.6.0\")" "Pkg")
    (rat-kingdom-tag-test--refused
     space remote "v0.6.0"
     "says 0\\.6\\.0, but package\\.json at [0-9a-f]+ says 0\\.7\\.0\\'"
     (rat-kingdom-tag-test--tag space path "v0.6.0"))
    (rat-kingdom-tag-test--refused
     space remote "v0.8.0"
     "but demo-pkg\\.el at [0-9a-f]+ says 0\\.6\\.0, demo\\.el at [0-9a-f]+ \
says 0\\.6\\.0 and package\\.json at [0-9a-f]+ says 0\\.7\\.0\\'"
     (rat-kingdom-tag-test--tag space path "v0.8.0"))
    (rat-kingdom-story-test--commit
     path "package.json" "{\"version\": \"0.6.0\"}" "JSON")
    (should (string-suffix-p
             "Version 0.6.0 in demo-pkg.el, demo.el and package.json matches."
             (rat-kingdom-git-publish-describe
              (funcall (rat-kingdom-tag-test--tag space path "v0.6.0")))))))

(ert-deftest rat-kingdom-tag-test-version-go ()
  ;; Test 9: go.mod gives no version, but a Go version tag starts with v.
  (rat-kingdom-push-guard-test-with-remote (space path remote)
    (rat-kingdom-story-test--commit
     path "go.mod" "module example.com/demo\n\ngo 1.22\n" "Add go.mod")
    (should-not (rat-kingdom-git-versions-at
                 path (rat-kingdom-git-rev path "main")))
    (rat-kingdom-tag-test--refused
     space remote "1.0.0" "Go module in go\\.mod .*must start with v\\'"
     (rat-kingdom-tag-test--tag space path "1.0.0"))
    (rat-kingdom-tag-test--refused
     space remote "v2.0.0" "module path example\\.com/demo .*does not end in /v2"
     (rat-kingdom-tag-test--tag space path "v2.0.0"))
    (should (string-suffix-p
             "No version file was found, so the version was not checked."
             (rat-kingdom-git-publish-describe
              (funcall (rat-kingdom-tag-test--tag space path "v1.0.0")))))
    (rat-kingdom-story-test--commit
     path "go.mod" "module example.com/demo/v2\n\ngo 1.22\n" "v2")
    (funcall (rat-kingdom-tag-test--tag space path "v2.0.0"))
    (should (rat-kingdom-tag-test--remote-tag remote "v2.0.0"))))

(ert-deftest rat-kingdom-tag-test-version-king ()
  ;; The king's publish gives the version text, and R8 as an error.
  (rat-kingdom-push-guard-test-with-remote (space path _remote)
    (rat-kingdom-king-test--start space)
    (rat-kingdom-story-test--commit
     path "demo.el" ";;; demo.el\n;; Version: 0.1.0\n" "Add demo.el")
    (rat-kingdom-king-test--ok "publish" '(repo . "demo") '(branch . "main"))
    (rat-kingdom-git path "tag" "-a" "-m" "x" "v0.2.0" "main")
    (rat-kingdom-git path "tag" "-a" "-m" "x" "v0.1.0" "main")
    (let ((answer (rat-kingdom-king-test--call "publish" '(repo . "demo")
                                               '(tag . "v0.2.0"))))
      (should (cdr answer))
      (should (string-search "but demo.el at" (car answer))))
    (should (string-search
             "Version 0.1.0 in demo.el matches."
             (rat-kingdom-king-test--ok "publish" '(repo . "demo")
                                        '(tag . "v0.1.0"))))))

;;;; A version with no tag (story 6)

(defun rat-kingdom-tag-test--demo-el (path version)
  "Commit demo.el with the header ;; Version: VERSION at PATH."
  (rat-kingdom-story-test--commit
   path "demo.el" (format ";;; demo.el --- Demo\n\n;; Version: %s\n" version)
   (format "Version %s" version)))

(defun rat-kingdom-tag-test--note (space)
  "Publish main of demo in SPACE and return the version note, or nil."
  (rat-kingdom-git-version-note space (rat-kingdom-git-publish space "demo"
                                                               "main")))

(ert-deftest rat-kingdom-tag-test-note-version-changed ()
  ;; A publish that bumps the version, with no tag: the king gets the line.
  (rat-kingdom-push-guard-test-with-remote (space path _remote)
    (rat-kingdom-king-test--start space)
    (rat-kingdom-tag-test--demo-el path "0.1.0")
    (rat-kingdom-git path "tag" "-a" "-m" "x" "v0.1.0" "main")
    (should-not (rat-kingdom-tag-test--note space))
    (rat-kingdom-tag-test--demo-el path "0.2.0")
    (let ((answer (rat-kingdom-king-test--ok "publish" '(repo . "demo")
                                             '(branch . "main"))))
      (should (string-match-p
               "\\`Pushed main of demo to origin ([^)]*): [0-9a-f]\\{12\\}\\.\\.\
[0-9a-f]\\{12\\}\\.\nThe version is now 0\\.2\\.0 and there is no tag \
v0\\.2\\.0\\.\\'"
               answer)))))

(ert-deftest rat-kingdom-tag-test-note-tag-exists ()
  ;; The same with the tag v0.2.0 present: no line.
  (rat-kingdom-push-guard-test-with-remote (space path remote)
    (rat-kingdom-tag-test--demo-el path "0.1.0")
    (rat-kingdom-git-publish space "demo" "main")
    (rat-kingdom-tag-test--demo-el path "0.2.0")
    (rat-kingdom-git path "tag" "-a" "-m" "x" "v0.2.0" "main")
    (should-not (rat-kingdom-tag-test--note space))
    ;; A tag on the remote only, bare or with v, counts too.  It is at
    ;; the remote's main: only its name matters.
    (rat-kingdom-git path "tag" "-d" "v0.2.0")
    (dolist (tag '("0.3.0" "v0.4.0"))
      (rat-kingdom-tag-test--demo-el path (string-remove-prefix "v" tag))
      (rat-kingdom-git remote "update-ref" (concat "refs/tags/" tag)
                       (rat-kingdom-git-rev remote "main"))
      (should-not (rat-kingdom-tag-test--note space))
      (rat-kingdom-git remote "update-ref" "-d" (concat "refs/tags/" tag)))))

(ert-deftest rat-kingdom-tag-test-note-no-change ()
  ;; A publish with no version change: no line.
  (rat-kingdom-push-guard-test-with-remote (space path _remote)
    (rat-kingdom-tag-test--demo-el path "0.1.0")
    (rat-kingdom-git-publish space "demo" "main")
    (rat-kingdom-story-test--commit path "a" "a\n" "Other")
    (should-not (rat-kingdom-tag-test--note space))
    ;; A publish that changes nothing: no line.
    (should-not (rat-kingdom-tag-test--note space))))

(ert-deftest rat-kingdom-tag-test-note-no-version-file ()
  ;; A repository with no version file: no line, new branch or not.
  (rat-kingdom-push-guard-test-with-remote (space path _remote)
    (should-not (rat-kingdom-tag-test--note space))
    (rat-kingdom-story-test--commit path "a" "a\n" "Other")
    (should-not (rat-kingdom-tag-test--note space))))

(ert-deftest rat-kingdom-tag-test-note-new-branch ()
  ;; A new branch on the remote: the line only if a version file exists
  ;; and it has no tag.
  (rat-kingdom-push-guard-test-with-remote (space path _remote)
    (rat-kingdom-tag-test--demo-el path "0.1.0")
    (let ((receipt (rat-kingdom-git-publish space "demo" "main")))
      (should-not (plist-get (plist-get receipt :payload) :old))
      (should (equal (rat-kingdom-git-version-note space receipt)
                     "The version is now 0.1.0 and there is no tag v0.1.0.")))
    (rat-kingdom-git path "tag" "-a" "-m" "x" "v0.1.0" "main")
    (rat-kingdom-git path "branch" "other" "main")
    (should-not (rat-kingdom-git-version-note
                 space (rat-kingdom-git-publish space "demo" "other")))))

(ert-deftest rat-kingdom-tag-test-note-tag-form ()
  ;; The repository's version tags have no v: the line has none either.
  (rat-kingdom-push-guard-test-with-remote (space path _remote)
    (rat-kingdom-tag-test--demo-el path "0.1.0")
    (rat-kingdom-git path "tag" "-a" "-m" "x" "0.1.0" "main")
    (rat-kingdom-git path "tag" "before-refactor" "main")
    (rat-kingdom-git-publish space "demo" "main")
    (rat-kingdom-tag-test--demo-el path "0.2.0")
    (should (equal (rat-kingdom-tag-test--note space)
                   "The version is now 0.2.0 and there is no tag 0.2.0."))))

;;;; tag_create

(defun rat-kingdom-tag-test--local-tag (path tag)
  "Return the object TAG is at in the repository at PATH, or nil."
  (rat-kingdom-tag-test--remote-tag path tag))

(defun rat-kingdom-tag-test--subject (path tag)
  "Return the message subject of the tag TAG at PATH."
  (rat-kingdom-git path "for-each-ref" "--format=%(contents:subject)"
                   (concat "refs/tags/" tag)))

(defun rat-kingdom-tag-test--create-refused (space path remote tag pattern
                                                   thunk)
  "Check that THUNK signals an error whose text matches PATTERN.
Also check that TAG at PATH and on REMOTE is as it was, and that no
receipt was written to SPACE."
  (let ((before (rat-kingdom-tag-test--local-tag path tag)))
    (rat-kingdom-tag-test--refused space remote tag pattern thunk)
    (should (equal (rat-kingdom-tag-test--local-tag path tag) before))))

(ert-deftest rat-kingdom-tag-test-create ()
  ;; Test 11: an annotated tag with the default message at the tip.
  (rat-kingdom-push-guard-test-with-remote (space path remote)
    (let* ((commit (rat-kingdom-git-rev path "main"))
           (short (substring commit 0 12))
           (text (rat-kingdom-git-tag-create space "demo" "v0.1.0" "main")))
      (should (equal text (format "Made tag v0.1.0 in demo: annotated, at %s, \
the tip of main. No version file was found, so the version was not checked. \
It is local only. main is not on origin at this commit yet. Publish main \
first, then the tag." short)))
      (should (equal (rat-kingdom-git path "cat-file" "-t" "refs/tags/v0.1.0")
                     "tag"))
      (should (equal (rat-kingdom-git-rev path "refs/tags/v0.1.0") commit))
      (should (equal (rat-kingdom-tag-test--subject path "v0.1.0")
                     "demo 0.1.0"))
      ;; Local only, and no receipt.
      (should-not (rat-kingdom-tag-test--remote-tag remote "v0.1.0"))
      (should (= (rat-kingdom-tag-test--receipts space) 0))
      ;; Again at the same commit: it exists, nothing changed.
      (let ((object (rat-kingdom-tag-test--local-tag path "v0.1.0")))
        (should (equal (rat-kingdom-git-tag-create space "demo" "v0.1.0" "main")
                       (format "Tag v0.1.0 of demo exists already at %s, the \
tip of main. Nothing changed." short)))
        (should (equal (rat-kingdom-tag-test--local-tag path "v0.1.0") object))
        ;; R5: main has moved on.
        (rat-kingdom-story-test--commit path "a" "a\n" "Second")
        (rat-kingdom-tag-test--create-refused
         space path remote "v0.1.0"
         (format "\\`demo has tag v0\\.1\\.0 at %s already\\.  rk never moves \
a tag\\'" short)
         (lambda () (rat-kingdom-git-tag-create space "demo" "v0.1.0" "main")))
        (should (equal (rat-kingdom-tag-test--local-tag path "v0.1.0")
                       object))))))

(ert-deftest rat-kingdom-tag-test-create-texts ()
  ;; The branch on the remote, a name that is no version, a message,
  ;; and a remote that cannot be reached.
  (rat-kingdom-push-guard-test-with-remote (space path remote)
    (rat-kingdom-story-test--commit
     path "demo.el" ";;; demo.el\n;; Version: 0.2.0\n" "Add demo.el")
    (rat-kingdom-git-publish space "demo" "main")
    (let ((short (substring (rat-kingdom-git-rev path "main") 0 12)))
      (should (equal (rat-kingdom-git-tag-create space "demo" "v0.2.0" "main")
                     (format "Made tag v0.2.0 in demo: annotated, at %s, the \
tip of main. Version 0.2.0 in demo.el matches. It is local only. main is on \
origin, so the tag can be published with publish tag=v0.2.0 when the user \
asks for that push." short)))
      ;; Not a version name: no version text, and the default message
      ;; has the tag.
      (should (equal (rat-kingdom-git-tag-create space "demo" "before-refactor"
                                                 "main")
                     (format "Made tag before-refactor in demo: annotated, at \
%s, the tip of main. It is local only. main is on origin, so the tag can be \
published with publish tag=before-refactor when the user asks for that push."
                             short)))
      (should (equal (rat-kingdom-tag-test--subject path "before-refactor")
                     "demo before-refactor"))
      ;; A message of the caller's.
      (rat-kingdom-git-tag-create space "demo" "mine" "main"
                                  :message "The first release")
      (should (equal (rat-kingdom-tag-test--subject path "mine")
                     "The first release"))
      ;; A remote that cannot be reached: the tag is made all the same.
      (rat-kingdom-git path "remote" "add" "dead"
                       (expand-file-name "../nowhere.git" path))
      (should (string-suffix-p
               "It is local only. dead could not be reached, so the tag was \
not checked against it. publish checks dead again before it pushes the tag."
               (rat-kingdom-git-tag-create space "demo" "away" "main"
                                           :remote "dead")))
      (should (rat-kingdom-tag-test--local-tag path "away"))
      (should-not (rat-kingdom-tag-test--remote-tag remote "away"))
      (should (= (rat-kingdom-tag-test--receipts space) 1)))))

(ert-deftest rat-kingdom-tag-test-create-refusals ()
  ;; R2, R3, R6, R8 and R10 for tag_create.  Each changes nothing.
  (rat-kingdom-push-guard-test-with-remote (space path remote)
    (rat-kingdom-story-test--commit
     path "demo.el" ";;; demo.el\n;; Version: 0.1.0\n" "Add demo.el")
    (rat-kingdom-git-publish space "demo" "main")
    (cl-flet ((refused (tag pattern thunk)
                (rat-kingdom-tag-test--create-refused space path remote tag
                                                      pattern thunk)))
      ;; R3: not tag names.
      (dolist (name '("-v1" "+v1" "v1:x" "v1..2" "" "a b" nil))
        (refused "v1" "\\`Not a tag name"
                 (lambda () (rat-kingdom-git-tag-create space "demo" name
                                                        "main"))))
      ;; R2: an unknown repository or remote.
      (refused "v1" "no repository called nope"
               (lambda () (rat-kingdom-git-tag-create space "nope" "v1" "main")))
      (refused "v1" "demo has no remote called elsewhere"
               (lambda () (rat-kingdom-git-tag-create space "demo" "v1" "main"
                                                      :remote "elsewhere")))
      ;; R10: no such local branch.
      (dolist (branch '("nope" "" nil "a..b"))
        (refused "v1" "\\`demo has no branch"
                 (lambda () (rat-kingdom-git-tag-create space "demo" "v1"
                                                        branch))))
      ;; R8: the version file at the commit says 0.1.0.
      (refused "v0.2.0"
               "\\`Tag v0\\.2\\.0 of demo says 0\\.2\\.0, but demo\\.el at \
[0-9a-f]\\{12\\} says 0\\.1\\.0\\'"
               (lambda () (rat-kingdom-git-tag-create space "demo" "v0.2.0"
                                                      "main")))
      ;; R6: the remote has the tag, here at another commit.
      (let ((first (rat-kingdom-git-rev path "main^")))
        (rat-kingdom-git remote "update-ref" "refs/tags/v0.1.0" first)
        (refused "v0.1.0"
                 (format "\\`origin has tag v0\\.1\\.0 at %s, not [0-9a-f]\\{12\\}\
\\.  rk never moves or deletes a tag\\'" (substring first 0 12))
                 (lambda () (rat-kingdom-git-tag-create space "demo" "v0.1.0"
                                                        "main")))
        ;; And at the same commit: the release is on the remote already.
        (rat-kingdom-git remote "update-ref" "refs/tags/v0.1.0"
                         (rat-kingdom-git-rev path "main"))
        (refused "v0.1.0" "so the release is already on origin\\'"
                 (lambda () (rat-kingdom-git-tag-create space "demo" "v0.1.0"
                                                        "main"))))
      (should-not (rat-kingdom-tag-test--local-tag path "v0.1.0"))
      (should-not (rat-kingdom-tag-test--local-tag path "v1")))))

(ert-deftest rat-kingdom-tag-test-create-king ()
  ;; tag_create through the king's tools, then publish of the tag.
  (rat-kingdom-push-guard-test-with-remote (space path remote)
    (rat-kingdom-king-test--start space)
    (rat-kingdom-king-test--ok "publish" '(repo . "demo") '(branch . "main"))
    (should (string-search
             "main is on origin, so the tag can be published"
             (rat-kingdom-king-test--ok "tag_create" '(repo . "demo")
                                        '(tag . "v0.1.0") '(branch . "main"))))
    (should (string-search
             "exists already"
             (rat-kingdom-king-test--ok "tag_create" '(repo . "demo")
                                        '(tag . "v0.1.0") '(branch . "main")
                                        '(remote . "origin"))))
    (let ((answer (rat-kingdom-king-test--call "tag_create" '(repo . "demo")
                                               '(tag . "v0.2.0")
                                               '(branch . "nope"))))
      (should (cdr answer))
      (should (string-search "demo has no branch nope" (car answer))))
    (should-not (rat-kingdom-tag-test--remote-tag remote "v0.1.0"))
    (should (= (rat-kingdom-tag-test--receipts space) 1))
    (rat-kingdom-king-test--ok "publish" '(repo . "demo") '(tag . "v0.1.0"))
    (should (equal (rat-kingdom-tag-test--remote-tag remote "v0.1.0")
                   (rat-kingdom-tag-test--local-tag path "v0.1.0")))))

(ert-deftest rat-kingdom-tag-test-create-king-only ()
  ;; Test 13: tag_create is the king's alone.
  (should (member "tag_create" (rat-kingdom-mcp-tool-names 'king)))
  (dolist (role '(rat foreman consul researcher))
    (should-not (member "tag_create" (rat-kingdom-mcp-tool-names role))))
  (let ((description (replace-regexp-in-string
                      "[ \n]+" " "
                      (plist-get (cl-find "tag_create" rat-kingdom-mcp--tools
                                          :key (lambda (tool)
                                                 (plist-get tool :name))
                                          :test #'equal)
                                 :description))))
    (should (string-search "It is local only: it never pushes" description))
    (should (string-search "asked, in this conversation, for this tag or for \
a release" description))))

(provide 'rat-kingdom-tag-test)
;;; rat-kingdom-tag-test.el ends here
