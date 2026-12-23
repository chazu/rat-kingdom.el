;;; rat-kingdom-tag-test.el --- Tests for publishing a tag -*- lexical-binding: t; -*-

;;; Commentary:

;; Batch tests for `rat-kingdom-git-publish-tag' and the tag argument
;; of the king's `publish' (doc D-5946, tests 2 to 6, 10 and 12).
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
annotated tag at %s."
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

(provide 'rat-kingdom-tag-test)
;;; rat-kingdom-tag-test.el ends here
