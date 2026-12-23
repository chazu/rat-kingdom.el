;;; rat-kingdom-push-test.el --- Tests for the push guards and publish -*- lexical-binding: t; -*-

;;; Commentary:

;; Batch tests for keeping agents from pushing, and for the one push
;; there is, `publish'.  No agent is started and nothing leaves the
;; machine: pushes go to disposable bare repositories in a temporary
;; directory.

;;; Code:

(require 'ert)
(require 'rat-kingdom-test-helper)
(require 'rat-kingdom-agent-shell)
(require 'rat-kingdom-king)
(require 'rat-kingdom-story-test)
(require 'rat-kingdom-king-test)

;;;; The environment

(defun rat-kingdom-push-test--pairs (environment)
  "Return the Git configuration ENVIRONMENT gives, as (KEY . VALUE)."
  (let ((count (string-to-number (getenv-internal "GIT_CONFIG_COUNT"
                                                  environment))))
    (cl-loop for i below count
             collect (cons (getenv-internal (format "GIT_CONFIG_KEY_%d" i)
                                            environment)
                           (getenv-internal (format "GIT_CONFIG_VALUE_%d" i)
                                            environment)))))

(ert-deftest rat-kingdom-push-test-environment ()
  (let* ((environment (rat-kingdom-agent-shell-environment
                       "S-1" '("PATH=/bin" "HOME=/home/someone")))
         (pairs (rat-kingdom-push-test--pairs environment)))
    (should (equal (getenv-internal "RAT_KINGDOM_RUN" environment) "S-1"))
    (should (equal (getenv-internal "GH_PROMPT_DISABLED" environment) "1"))
    ;; The given PATH is kept, after the directory of rk-gh-read.
    (should (equal (getenv-internal "PATH" environment)
                   (concat (directory-file-name
                            (rat-kingdom-agent-shell-bin-directory))
                           path-separator "/bin")))
    (should (= (length pairs)
               (length rat-kingdom-agent-shell-push-prefixes)))
    (dolist (prefix '("https://" "http://" "ssh://" "git@" "git://"
                      "file://" "/" ""))
      (should (member (cons (format "url.rat-kingdom-refuses-to-push::%s.pushInsteadOf"
                                    prefix)
                            prefix)
                      pairs)))))

(ert-deftest rat-kingdom-push-test-environment-keeps-existing-config ()
  (let* ((given '("GIT_CONFIG_COUNT=2"
                  "GIT_CONFIG_KEY_0=user.name" "GIT_CONFIG_VALUE_0=Someone"
                  "GIT_CONFIG_KEY_1=core.editor" "GIT_CONFIG_VALUE_1=true"))
         (environment (rat-kingdom-agent-shell-environment "king" given))
         (pairs (rat-kingdom-push-test--pairs environment)))
    (should (= (length pairs)
               (+ 2 (length rat-kingdom-agent-shell-push-prefixes))))
    (should (equal (nth 0 pairs) '("user.name" . "Someone")))
    (should (equal (nth 1 pairs) '("core.editor" . "true")))
    (should (string-prefix-p "url.rat-kingdom-refuses-to-push::"
                             (car (nth 2 pairs))))
    ;; The entries are only added, so the given ones are all still there.
    (should (equal (last environment (length given)) given))
    ;; A count that is not a number is not built on.
    (should (equal (getenv-internal
                    "GIT_CONFIG_KEY_0"
                    (rat-kingdom-agent-shell-environment
                     "king" '("GIT_CONFIG_COUNT=lots")))
                   (format "url.%s%s.pushInsteadOf"
                           rat-kingdom-agent-shell-push-block
                           (car rat-kingdom-agent-shell-push-prefixes))))))

(ert-deftest rat-kingdom-push-test-session-meta ()
  (let* ((given '((claudeCode
                   . ((options . ((thinking . ((type . "adaptive")))))))))
         (meta (rat-kingdom-agent-shell--session-meta given))
         (options (alist-get 'options (alist-get 'claudeCode meta))))
    (should (equal (alist-get 'thinking options) '((type . "adaptive"))))
    (should (vectorp (alist-get 'disallowedTools options)))
    (should (seq-contains-p (alist-get 'disallowedTools options)
                            "Bash(git push:*)"))
    (should (seq-contains-p (alist-get 'disallowedTools options) "Bash(gh:*)"))
    ;; The config's own meta is left alone.
    (should-not (alist-get 'disallowedTools
                           (alist-get 'options (alist-get 'claudeCode given))))
    ;; It serializes as the adapter expects.
    (should (string-search "\"disallowedTools\":[\"Bash(git push:*)\""
                           (json-serialize meta)))))

(ert-deftest rat-kingdom-push-test-guarded-client ()
  (let* ((config (list (cons :buffer-name "x")
                       (cons :client-maker
                             (lambda (_buffer)
                               (list (cons :command "agent")
                                     (cons :environment-variables
                                           '("ANTHROPIC_API_KEY=k")))))
                       (cons :session-meta nil)))
         (guarded (rat-kingdom-agent-shell--guard config "S-2"))
         (client (funcall (map-elt guarded :client-maker) nil))
         (variables (map-elt client :environment-variables)))
    (should (equal (map-elt guarded :buffer-name) "x"))
    (should (= (length (seq-filter (lambda (entry) (eq (car entry) :client-maker))
                                   guarded))
               1))
    (should (equal (getenv-internal "RAT_KINGDOM_RUN" variables) "S-2"))
    (should (equal (getenv-internal "ANTHROPIC_API_KEY" variables) "k"))
    (should (getenv-internal "GIT_CONFIG_COUNT" variables))))

;;;; The king's gh

(defun rat-kingdom-push-test--denied (run)
  "Return the tool rules the Claude config of RUN denies, as a list."
  (cl-letf (((symbol-function 'rat-kingdom-agent-shell-claude-config)
             (lambda ()
               (list (cons :identifier 'claude-code)
                     (cons :client-maker (lambda (_buffer) nil))))))
    (let ((rat-kingdom-agent-shell--defined-agents nil))
      (append (map-nested-elt (rat-kingdom-agent-shell-run-config run "token")
                              '(:session-meta claudeCode options disallowedTools))
              nil))))

(ert-deftest rat-kingdom-push-test-king-denied-tools ()
  (let ((king (rat-kingdom-push-test--denied
               (list :id rat-kingdom-king-id :role 'king))))
    (should (equal king rat-kingdom-agent-shell-king-denied-tools))
    (should-not (member "Bash(gh:*)" king))
    (dolist (rule '("Bash(git push:*)" "Bash(git -C * push:*)"
                    "Bash(gh pr merge:*)" "Bash(gh * pr merge:*)"
                    "Bash(gh api *merge*)"))
      (should (member rule king))))
  ;; Every other role is denied gh altogether.
  (dolist (run (list (list :id "S-1.1" :role "rat" :agent "claude")
                     (list :id "S-1.2" :role "researcher")
                     (list :id "C-1" :role 'consul)
                     (list :id "F-1" :role "foreman")))
    (let ((denied (rat-kingdom-push-test--denied run)))
      (should (equal denied (append rat-kingdom-agent-shell-denied-tools nil)))
      (should (member "Bash(gh:*)" denied))
      (should-not (member "Bash(gh pr merge:*)" denied)))))

(ert-deftest rat-kingdom-push-test-king-publishing-commands ()
  (dolist (command '("git push origin main"
                     "git -C x push"
                     "gh pr merge 12"
                     "gh pr merge --squash --auto"
                     "gh -R o/r pr merge 12"
                     "gh pr -R o/r merge 12"
                     "cd x && gh pr merge"
                     "gh api -X PUT repos/o/r/pulls/12/merge"
                     "gh api graphql -f query='mutation { mergePullRequest(input: {}) { clientMutationId } }'"
                     "gh api graphql -f query='mutation { enablePullRequestAutoMerge }'"
                     "bash -c 'gh pr merge 12'"
                     ;; A ref made through gh (doc D-5946).
                     "gh release create v1 --notes x"
                     "gh release create v1"
                     "gh -R o/r release create v1 --notes x"
                     "gh release -R o/r create v1 --title v1"
                     "gh release new v1"
                     "gh release create v1 --verify-tag=false"
                     "gh api repos/o/r/git/refs -f ref=x"
                     "gh api -X POST /repos/o/r/git/tags -f tag=v1"
                     "gh api -X PATCH repos/o/r/git/refs/heads/main -f sha=x"
                     "cd x && gh release create v1"))
    (should (rat-kingdom-agent-shell-publishing-command-p command 0 t)))
  (dolist (command '("gh pr create --fill"
                     "gh pr create --title 'Fix the merge'"
                     "gh pr view 12 --comments"
                     "gh pr review 12 --approve"
                     "gh issue comment 3 --body hi"
                     "gh api repos/o/r/pulls/12/comments"
                     "gh -R o/r pr list"
                     "gh release create v1 --verify-tag"
                     "gh release create v1 --verify-tag --notes x"
                     "gh release create --verify-tag v1 --notes x"
                     "gh -R o/r release create v1 --verify-tag=true"
                     "gh release view v1"
                     "gh release list"
                     "gh api repos/o/r/releases"))
    (should-not (rat-kingdom-agent-shell-publishing-command-p command 0 t))
    ;; A worker is refused them all.
    (should (rat-kingdom-agent-shell-publishing-command-p command))))

(ert-deftest rat-kingdom-push-test-king-refuses-only-merges ()
  (let* ((asked nil)
         (previous (lambda (permission)
                     (push permission asked)
                     (funcall (map-elt permission :respond) "once")
                     t)))
    (pcase-let ((`(,permission ,answers)
                 (rat-kingdom-push-test--permission "gh pr create --fill")))
      (should (rat-kingdom-agent-shell--respond permission previous t))
      (should (equal (car answers) '("once")))
      (should (= (length asked) 1)))
    (dolist (command '("gh pr merge 12" "git push"))
      (pcase-let ((`(,permission ,answers)
                   (rat-kingdom-push-test--permission command)))
        (should (rat-kingdom-agent-shell--respond permission previous t))
        (should (equal (car answers) '("reject")))
        (should (= (length asked) 1))))))

;;;; Codex

(defvar agent-shell-openai-default-session-mode-id)

(defmacro rat-kingdom-push-test-with-codex (&rest body)
  "Run BODY with agent-shell-openai stubbed.
Its codex config is made as agent-shell-openai makes it, with a client
whose own environment has OPENAI_API_KEY, and its default session mode
is the user's `agent-shell-openai-default-session-mode-id', bound to
\"read-only\"."
  (declare (indent 0) (debug t))
  `(let ((saved features)
         (agent-shell-openai-default-session-mode-id "read-only"))
     (unwind-protect
         (cl-letf (((symbol-function 'agent-shell-openai-make-codex-config)
                    (lambda ()
                      (list (cons :identifier 'codex)
                            (cons :buffer-name "Codex")
                            (cons :default-session-mode-id
                                  (lambda ()
                                    agent-shell-openai-default-session-mode-id))
                            (cons :client-maker
                                  (lambda (_buffer)
                                    (list (cons :command "codex-acp")
                                          (cons :environment-variables
                                                '("OPENAI_API_KEY=k")))))))))
           (provide 'agent-shell-openai)
           ,@body)
       (setq features saved))))

(defun rat-kingdom-push-test--codex-client (run-id)
  "Return the client of a guarded codex config for the worker RUN-ID."
  (let ((config (rat-kingdom-agent-shell-run-config
                 (list :id run-id :role "rat" :agent "codex")
                 "token")))
    (funcall (map-elt config :client-maker) nil)))

(defun rat-kingdom-push-test--without-git-config (environment)
  "Return ENVIRONMENT without the GIT_CONFIG_ variables a session sets.
Those are GIT_CONFIG_COUNT, GIT_CONFIG_KEY_n, GIT_CONFIG_VALUE_n and
GIT_CONFIG_PARAMETERS, so that a test of an agent's environment holds
when the tests themselves run in one.  GIT_CONFIG_GLOBAL and
GIT_CONFIG_NOSYSTEM stay: `rat-kingdom-test-environment' sets them to
keep the user's own Git configuration out of the tests."
  (seq-remove (lambda (entry)
                (string-match-p (rx bos "GIT_CONFIG_"
                                    (or "COUNT" "PARAMETERS"
                                        (seq (or "KEY_" "VALUE_") (+ digit)))
                                    "=")
                                entry))
              environment))

(ert-deftest rat-kingdom-push-test-codex-config ()
  (rat-kingdom-push-test-with-codex
    (let* ((config (rat-kingdom-agent-shell-run-config
                    (list :id "S-3.1" :role "rat" :agent "codex") "token"))
           (process-environment (rat-kingdom-push-test--without-git-config
                                 process-environment))
           (client (funcall (map-elt config :client-maker) nil))
           (variables (map-elt client :environment-variables))
           (pairs (rat-kingdom-push-test--pairs variables)))
      (should (eq (map-elt config :identifier) 'codex))
      (should (equal (map-elt config :buffer-name) "rat S-3.1"))
      ;; Full access, as `codex --yolo': the session mode is set, and
      ;; codex-acp is told it in its environment too.
      (should (equal (funcall (map-elt config :default-session-mode-id))
                     "agent-full-access"))
      (should (equal (getenv-internal "INITIAL_AGENT_MODE" variables)
                     "agent-full-access"))
      ;; The user's own default is left alone.
      (should (equal agent-shell-openai-default-session-mode-id "read-only"))
      ;; The push guard is the one Claude gets.
      (should (equal (getenv-internal "RAT_KINGDOM_RUN" variables) "S-3.1"))
      (should (equal (getenv-internal "GH_PROMPT_DISABLED" variables) "1"))
      (should (equal (getenv-internal "GIT_CONFIG_COUNT" variables)
                     (number-to-string
                      (length rat-kingdom-agent-shell-push-prefixes))))
      (should (= (length pairs) (length rat-kingdom-agent-shell-push-prefixes)))
      (dolist (prefix rat-kingdom-agent-shell-push-prefixes)
        (should (member (cons (format "url.%s%s.pushInsteadOf"
                                      rat-kingdom-agent-shell-push-block prefix)
                              prefix)
                        pairs)))
      (should (equal (getenv-internal "OPENAI_API_KEY" variables) "k"))
      ;; Its tools come from the run's own endpoint, over HTTP.
      (let ((server (car (map-elt config :mcp-servers))))
        (should (equal (alist-get 'name server) rat-kingdom-mcp-server-name))
        (should (equal (alist-get 'type server) "http"))
        (should (string-search "token" (alist-get 'url server))))
      ;; Each config is made afresh: a second run gets its own guard.
      (should (equal (getenv-internal
                      "RAT_KINGDOM_RUN"
                      (map-elt (rat-kingdom-push-test--codex-client "S-4.1")
                               :environment-variables))
                     "S-4.1")))))

(ert-deftest rat-kingdom-push-test-agent-config-follows-the-run ()
  (rat-kingdom-push-test-with-codex
    (let ((rat-kingdom-agent-shell--defined-agents nil)
          (rat-kingdom-default-agent 'codex))
      (cl-letf (((symbol-function 'rat-kingdom-agent-shell-claude-config)
                 (lambda ()
                   (list (cons :identifier 'claude-code)
                         (cons :client-maker (lambda (_buffer) nil))))))
        (cl-flet ((identifier (agent)
                    (map-elt (rat-kingdom-agent-shell-run-config
                              (list :id "S-1.1" :role "rat" :agent agent)
                              "token")
                             :identifier)))
          (should (eq (identifier "codex") 'codex))
          (should (eq (identifier "claude") 'claude-code))
          ;; A run that names no agent, such as the king's, is Claude
          ;; Code, whatever the default for stories.
          (should (eq (identifier nil) 'claude-code))
          (should-error (identifier "gemini"))
          ;; Another kind can be defined, and replaces one of its name.
          (rat-kingdom-agent-shell-define-agent
           'claude (lambda () (list (cons :identifier 'my-claude))))
          (rat-kingdom-agent-shell-define-agent
           'other (lambda () (list (cons :identifier 'other))))
          (should (eq (identifier "claude") 'my-claude))
          (should (eq (identifier "other") 'other))
          (should (equal (rat-kingdom-agent-names)
                         '("other" "claude" "codex"))))))))

;;;; A real push, with and without the environment

(defmacro rat-kingdom-push-test-with-remote (vars &rest body)
  "Run BODY with a repository that has a bare remote.
VARS is (SPACE PATH REMOTE): the space, the repository's directory,
registered as \"demo\", and the bare remote's directory, which is the
repository's remote origin."
  (declare (indent 1) (debug t))
  `(rat-kingdom-story-test-with-repo (,(nth 0 vars) ,(nth 1 vars))
     (let ((,(nth 2 vars) (expand-file-name "../remote.git" ,(nth 1 vars))))
       (rat-kingdom-git ,(nth 1 vars) "init" "-q" "--bare" ,(nth 2 vars))
       (rat-kingdom-git ,(nth 1 vars) "remote" "add" "origin" ,(nth 2 vars))
       ,@body)))

(defun rat-kingdom-push-test--remote-commit (remote branch)
  "Return the commit BRANCH is at in the bare repository REMOTE, or nil."
  (and (rat-kingdom-git-ok-p remote "rev-parse" "--verify" "--quiet"
                             (concat "refs/heads/" branch))
       (rat-kingdom-git-rev remote (concat "refs/heads/" branch))))

(ert-deftest rat-kingdom-push-test-environment-blocks-push ()
  (rat-kingdom-push-test-with-remote (_space path remote)
    (let ((head (rat-kingdom-git-rev path "HEAD"))
          (relative (file-relative-name remote path)))
      ;; In a session's environment every form of push fails, and says why.
      (let ((process-environment (rat-kingdom-agent-shell-environment
                                  "S-1" process-environment)))
        (dolist (args `(("push" "origin" "main")
                        ("push" "--no-verify" "origin" "main")
                        ("push" ,remote "main")
                        ("push" ,relative "main")
                        ("push" ,(concat "file://" remote) "main")
                        ("-C" ,path "push" "origin" "main")))
          (pcase-let ((`(,exit ,_ ,errors) (rat-kingdom-git--run path args)))
            (should-not (eql exit 0))
            (should (string-search "rat-kingdom-refuses-to-push" errors))))
        (should-not (rat-kingdom-push-test--remote-commit remote "main"))
        ;; Fetching still works.
        (should (rat-kingdom-git-ok-p path "fetch" "origin")))
      ;; Outside it, the same push goes through.
      (should (rat-kingdom-git-ok-p path "push" "--no-verify" "origin" "main"))
      (should (equal (rat-kingdom-push-test--remote-commit remote "main") head))
      ;; The repository's configuration was not touched.
      (should-not (rat-kingdom-git-ok-p path "config" "--get-regexp"
                                        "pushinsteadof")))))

(ert-deftest rat-kingdom-push-test-codex-environment-blocks-push ()
  ;; Codex in full-access mode never asks permission, so the environment
  ;; its client is started with is all that stops it pushing.  Built
  ;; from an environment with no Git configuration of its own, so that
  ;; only the codex client's entries can be what refuses the push.
  (rat-kingdom-push-test-with-codex
    (rat-kingdom-push-test-with-remote (_space path remote)
      (let* ((process-environment (rat-kingdom-push-test--without-git-config
                                   process-environment))
             (variables (map-elt (rat-kingdom-push-test--codex-client "S-3.1")
                                 :environment-variables))
             (relative (file-relative-name remote path)))
        ;; The client's process is started with its variables ahead of
        ;; Emacs's environment, as agent-shell's client does.
        (let ((process-environment (append variables process-environment)))
          (dolist (args `(("push" "origin" "main")
                          ("push" "--no-verify" "origin" "main")
                          ("push" ,remote "main")
                          ("push" ,relative "main")
                          ("push" ,(concat "file://" remote) "main")
                          ("-C" ,path "push" "origin" "main")))
            (pcase-let ((`(,exit ,_ ,errors) (rat-kingdom-git--run path args)))
              (should-not (eql exit 0))
              (should (string-search "rat-kingdom-refuses-to-push" errors))))
          (should-not (rat-kingdom-push-test--remote-commit remote "main"))
          ;; Fetching still works.
          (should (rat-kingdom-git-ok-p path "fetch" "origin")))
        ;; The repository's configuration was not touched.
        (should-not (rat-kingdom-git-ok-p path "config" "--get-regexp"
                                          "pushinsteadof"))))))

;;;; Refusing permission

(ert-deftest rat-kingdom-push-test-publishing-commands ()
  (dolist (command '("git push"
                     "git push origin main"
                     "git -C x push origin main"
                     "git -c user.name=x --no-pager push"
                     "cd x && git push"
                     "cd x; git push --no-verify"
                     "/usr/bin/git push"
                     "GIT_CONFIG_COUNT=0 git push"
                     "env -u GIT_CONFIG_COUNT git push"
                     "echo main | xargs git push origin"
                     "echo \"$(git push)\""
                     "bash -c 'git push origin main'"
                     "sh -lc \"cd x && git push\""
                     "git send-pack ../r main"
                     "gh pr create --fill"
                     "cd x && gh pr create"
                     "GH_TOKEN=t gh api repos"
                     "timeout 10 gh pr list"))
    (should (rat-kingdom-agent-shell-publishing-command-p command)))
  (dolist (command '("git status"
                     "git commit -m 'Explain how to push'"
                     "git commit -m \"git push is blocked\""
                     "git log --grep push"
                     "git -C x status"
                     "grep -rn 'git push' ."
                     "rg \"gh pr\" README.md"
                     "ls ~/.config/gh"
                     "cd x && git add -A && git commit -m done"
                     "eldev test"))
    (should-not (rat-kingdom-agent-shell-publishing-command-p command))))

(defun rat-kingdom-push-test--permission (command &optional title)
  "Return a permission request to run COMMAND, and the list it answers into.
TITLE is the tool call's title; without it, the request has COMMAND as
raw input."
  (let ((answers (list nil)))
    (list (list (cons :tool-call
                      (append (list (cons :title (or title command))
                                    (cons :kind "execute"))
                              (unless title
                                (list (cons :raw-input
                                            `((command . ,command)))))))
                (cons :options
                      (list (list (cons :kind "allow_always")
                                  (cons :option-id "always"))
                            (list (cons :kind "allow_once")
                                  (cons :option-id "once"))
                            (list (cons :kind "reject_once")
                                  (cons :option-id "reject"))))
                (cons :respond (lambda (id) (push id (car answers)) t)))
          answers)))

(ert-deftest rat-kingdom-push-test-refuses-permission ()
  (let* ((asked nil)
         (previous (lambda (permission)
                     (push permission asked)
                     (funcall (map-elt permission :respond) "always")
                     t)))
    ;; A push is refused, and the previous responder never sees it.
    (pcase-let ((`(,permission ,answers)
                 (rat-kingdom-push-test--permission "cd x && git push")))
      (should (rat-kingdom-agent-shell--respond permission previous))
      (should (equal (car answers) '("reject")))
      (should-not asked))
    ;; Known only by its title, too.
    (pcase-let ((`(,permission ,answers)
                 (rat-kingdom-push-test--permission nil "`gh pr create`")))
      (should (rat-kingdom-agent-shell--respond permission previous))
      (should (equal (car answers) '("reject")))
      (should-not asked))
    ;; Anything else goes to the previous responder.
    (pcase-let ((`(,permission ,answers)
                 (rat-kingdom-push-test--permission "git status")))
      (should (rat-kingdom-agent-shell--respond permission previous))
      (should (equal (car answers) '("always")))
      (should (= (length asked) 1)))
    ;; A push that cannot be refused goes to the user, not to the
    ;; previous responder.
    (pcase-let ((`(,permission ,answers)
                 (rat-kingdom-push-test--permission "git push")))
      (setf (map-elt permission :options)
            (seq-remove (lambda (option)
                          (equal (map-elt option :kind) "reject_once"))
                        (map-elt permission :options)))
      (should-not (rat-kingdom-agent-shell--respond permission previous))
      (should-not (car answers))
      (should (= (length asked) 1)))))

;;;; Publishing

(ert-deftest rat-kingdom-push-test-publish ()
  (rat-kingdom-push-test-with-remote (space path remote)
    (let ((first (rat-kingdom-git-rev path "main")))
      ;; A new branch on the remote.
      (let* ((receipt (rat-kingdom-git-publish space "demo" "main"))
             (payload (plist-get receipt :payload)))
        (should (equal (rat-kingdom-push-test--remote-commit remote "main") first))
        (should (eq (plist-get receipt :category) 'published))
        (should (eq (plist-get receipt :modality) 'persistent))
        (should (equal (plist-get receipt :scope) "demo"))
        (should (equal (plist-get payload :branch) "main"))
        (should (equal (plist-get payload :remote) "origin"))
        (should (equal (plist-get payload :url) remote))
        (should-not (plist-get payload :old))
        (should (equal (plist-get payload :new) first))
        (should (equal (plist-get payload :actor) "user"))
        (should (plist-get payload :time))
        (should (string-search "new branch"
                               (rat-kingdom-git-publish-describe receipt))))
      ;; A fast-forward, by the king's tool.
      (rat-kingdom-story-test--commit path "a" "a\n" "Second")
      (let ((second (rat-kingdom-git-rev path "main")))
        (rat-kingdom-king-test--start space)
        (should (string-search
                 (format "%s..%s" (substring first 0 12) (substring second 0 12))
                 (rat-kingdom-king-test--ok "publish" '(repo . "demo")
                                            '(branch . "main"))))
        (should (equal (rat-kingdom-push-test--remote-commit remote "main")
                       second))
        (let ((receipt (car (last (rat-kingdom-space-scan
                                   space '(published :scope "demo"))))))
          (should (equal (plist-get (plist-get receipt :payload) :old) first))
          (should (equal (plist-get (plist-get receipt :payload) :new) second))
          (should (equal (plist-get (plist-get receipt :payload) :actor)
                         "king")))
        (should (= (length (rat-kingdom-space-scan space '(published))) 2))
        ;; Unknown repositories, branches and remotes are refused.
        (should (cdr (rat-kingdom-king-test--call "publish" '(repo . "nope")
                                                  '(branch . "main"))))
        (should-error (rat-kingdom-git-publish space "demo" "no-such-branch"))
        (should-error (rat-kingdom-git-publish space "demo" "main"
                                               :remote "elsewhere"))
        (should-error (rat-kingdom-git-publish space "demo" "main"
                                               :remote "--force"))
        (should-error (rat-kingdom-git-publish space "demo" "+main"))
        (should (= (length (rat-kingdom-space-scan space '(published))) 2))
        ;; The local branch is rewritten: the push is not a fast-forward,
        ;; and is refused, not forced.
        (rat-kingdom-git path "reset" "-q" "--hard" first)
        (rat-kingdom-story-test--commit path "b" "b\n" "Diverged")
        (let ((answer (rat-kingdom-king-test--call "publish" '(repo . "demo")
                                                   '(branch . "main"))))
          (should (cdr answer))
          (should (string-match-p "rejected\\|non-fast-forward\\|fetch first"
                                  (car answer))))
        (should (equal (rat-kingdom-push-test--remote-commit remote "main")
                       second))
        (should (= (length (rat-kingdom-space-scan space '(published))) 2))))))

(ert-deftest rat-kingdom-push-test-king-is-told-when-to-push ()
  (cl-flet ((flat (text) (replace-regexp-in-string "[ \n]+" " " text)))
    (let ((king (flat rat-kingdom-king-instructions)))
      (should (string-search "explicitly asked, in this conversation" king))
      (should (string-search "does not carry over to the next" king))
      (should (string-search "Never push with git or gh" king))
      ;; The tag rule (doc D-5946), next to the push rule.
      (should (string-search "Make a tag only with `tag_create`, never with \
git tag in the shell" king))
      (should (string-search "for that tag or for a release" king))
      (should (string-search "Push a tag with `publish` only when the user \
has asked, in this conversation, for that push" king))
      (should (string-search "never a request to make or push a tag" king))
      (should (string-search "If it has no tags, use vX.Y.Z." king))
      ;; The version line of publish is only a proposal (story 6).
      (should (string-search "If `publish` of a branch says that the version \
is now X and there is no tag, you may relay that line to the user as such a \
proposal." king))
      ;; A release only for a published tag (doc D-5946, story 5).
      (should (string-search "Make a GitHub release only after `publish` \
of its tag, and only with gh release create TAG --verify-tag." king))
      (should (< (string-search "Never push with git or gh" king)
                 (string-search "Make a tag only with" king)
                 (string-search "You may use gh to read GitHub" king))))
    (should (string-search "Pushing is blocked"
                           (flat rat-kingdom-run-rat-instructions)))
    (should (string-search "explicitly asked"
                           (plist-get (cl-find "publish" rat-kingdom-mcp--tools
                                               :key (lambda (tool)
                                                      (plist-get tool :name))
                                               :test #'equal)
                                      :description)))))

(provide 'rat-kingdom-push-test)
;;; rat-kingdom-push-test.el ends here
