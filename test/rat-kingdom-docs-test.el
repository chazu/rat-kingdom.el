;;; rat-kingdom-docs-test.el --- Tests for the doc list and viewer -*- lexical-binding: t; -*-

;;; Commentary:

;; Batch tests for M-x rat-kingdom-docs and rat-kingdom-doc-open.  Each
;; test has a fresh space of its own.  They do not need markdown-mode.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'rat-kingdom-test-helper)
(require 'rat-kingdom-docs)

(defmacro rat-kingdom-docs-test-with-space (var &rest body)
  "Run BODY with VAR bound to a fresh space, and kill the doc buffers after."
  (declare (indent 1) (debug t))
  (let ((file (make-symbol "file")))
    `(let* ((,file (make-temp-file "rat-kingdom-docs-test" nil ".db"))
            (rat-kingdom-space-now-function (lambda () 1000.0))
            (rat-kingdom-space-change-functions nil)
            (,var (rat-kingdom-space-open ,file)))
       (unwind-protect
           (save-window-excursion
             ,@body)
         (dolist (buffer (rat-kingdom-docs--buffers))
           (kill-buffer buffer))
         (rat-kingdom-space-close ,var)
         (dolist (suffix '("" "-wal" "-shm"))
           (ignore-errors (delete-file (concat ,file suffix))))))))

(defun rat-kingdom-docs-test--put (space repo id title status &rest more)
  "Write the doc ID of REPO in SPACE with TITLE and STATUS.
MORE is more of the payload, such as `:topic' or `:story'."
  (rat-kingdom-space-put
   space 'doc :scope repo :identity id
   :payload (append more
                    (list :title title :body (format "# %s\n\nText of %s." title id)
                          :status status :story "S-9" :run "S-9.1"
                          :updated 0))
   :actor "S-9.1")
  id)

(defun rat-kingdom-docs-test--three (space)
  "Write three docs to SPACE, oldest first, in two repositories."
  (rat-kingdom-docs-test--put space "demo" "D-0001" "First" "approved"
                              :topic "setup")
  (rat-kingdom-docs-test--put space "other" "D-0002" "Second" "draft")
  (rat-kingdom-docs-test--put space "demo" "D-0003" "Third" "draft"
                              :story "S-7"))

(defun rat-kingdom-docs-test--rows ()
  "Return the rows the current list shows, as lists of strings."
  (mapcar (lambda (entry)
            (mapcar (lambda (cell) (if (consp cell) (car cell) cell))
                    (append (cadr entry) nil)))
          tabulated-list-entries))

(defun rat-kingdom-docs-test--goto (id)
  "Move point to the row of the doc ID in the current list."
  (goto-char (point-min))
  (while (and (not (eobp)) (not (equal (tabulated-list-get-id) id)))
    (forward-line 1))
  (should (equal (tabulated-list-get-id) id)))

(defun rat-kingdom-docs-test--field-p (text label value)
  "Return non-nil if TEXT has a header line with LABEL and VALUE."
  (string-match-p (format "^%s: +%s$" (regexp-quote label) (regexp-quote value))
                  text))

(defmacro rat-kingdom-docs-test--answering (answer &rest body)
  "Run BODY with `yes-or-no-p' answering ANSWER and no messages."
  (declare (indent 1) (debug t))
  `(cl-letf (((symbol-function 'yes-or-no-p) (lambda (_prompt) ,answer))
             (inhibit-message t))
     ,@body))

;;;; The list

(ert-deftest rat-kingdom-docs-test-lists-docs-newest-first ()
  (rat-kingdom-docs-test-with-space space
    (rat-kingdom-docs-test--three space)
    (rat-kingdom-docs nil space)
    (should (equal (buffer-name) "*rat-kingdom-docs*"))
    (should (derived-mode-p 'rat-kingdom-docs-mode))
    (should (derived-mode-p 'tabulated-list-mode))
    (should (equal (mapcar #'car (append tabulated-list-format nil))
                   '("Id" "Repo" "Status" "Title" "Story" "Written")))
    (let ((written (rat-kingdom-fact--time 0)))
      (should (equal (rat-kingdom-docs-test--rows)
                     `(("D-0003" "demo" "draft" "Third" "S-7" ,written)
                       ("D-0002" "other" "draft" "Second" "S-9" ,written)
                       ("D-0001" "demo" "approved" "First" "S-9" ,written)))))
    (should (string-search "3 docs, 2 draft" mode-line-process))
    ;; The buffer shows each row.
    (should (string-search "Second" (buffer-string)))
    ;; A forgotten doc is not listed.
    (rat-kingdom-doc-forget space "D-0002")
    (revert-buffer)
    (should (equal (mapcar #'car (rat-kingdom-docs-test--rows))
                   '("D-0003" "D-0001")))))

(ert-deftest rat-kingdom-docs-test-repository-filter ()
  (rat-kingdom-docs-test-with-space space
    (rat-kingdom-docs-test--three space)
    (rat-kingdom-docs "demo" space)
    (should (equal (mapcar #'car (rat-kingdom-docs-test--rows))
                   '("D-0003" "D-0001")))
    (should (string-search "[demo]" mode-line-process))
    ;; r changes the repository, and an empty answer shows all.
    (rat-kingdom-docs-limit "other")
    (should (equal (mapcar #'car (rat-kingdom-docs-test--rows)) '("D-0002")))
    (rat-kingdom-docs-limit nil)
    (should (equal (length (rat-kingdom-docs-test--rows)) 3))
    (should (equal (rat-kingdom-docs--repos space) '("demo" "other")))
    ;; The prefix argument asks for the repository.
    (cl-letf (((symbol-function 'rat-kingdom-space-default) (lambda () space))
              ((symbol-function 'completing-read)
               (lambda (&rest _) "other")))
      (let ((current-prefix-arg '(4)))
        (call-interactively #'rat-kingdom-docs)))
    (should (equal (mapcar #'car (rat-kingdom-docs-test--rows)) '("D-0002")))))

(ert-deftest rat-kingdom-docs-test-keys ()
  (should (eq (keymap-lookup rat-kingdom-docs-mode-map "RET")
              #'rat-kingdom-docs-open))
  (should (eq (keymap-lookup rat-kingdom-docs-mode-map "a")
              #'rat-kingdom-docs-approve))
  (should (eq (keymap-lookup rat-kingdom-docs-mode-map "k")
              #'rat-kingdom-docs-forget))
  (should (eq (keymap-lookup rat-kingdom-docs-mode-map "d")
              #'rat-kingdom-docs-forget))
  (should (eq (keymap-lookup rat-kingdom-docs-mode-map "r")
              #'rat-kingdom-docs-limit))
  (should (eq (keymap-lookup rat-kingdom-docs-mode-map "g") #'revert-buffer))
  (should (eq (keymap-lookup rat-kingdom-doc-view-mode-map "q") #'quit-window))
  (should (eq (keymap-lookup rat-kingdom-doc-view-mode-map "g")
              #'rat-kingdom-doc-view-refresh))
  (should (eq (keymap-lookup rat-kingdom-doc-view-mode-map "l")
              #'rat-kingdom-doc-view-list)))

;;;; One doc

(ert-deftest rat-kingdom-docs-test-open-shows-fields-and-text ()
  (rat-kingdom-docs-test-with-space space
    (rat-kingdom-docs-test--three space)
    (rat-kingdom-docs nil space)
    (rat-kingdom-docs-test--goto "D-0001")
    (rat-kingdom-docs-open)
    (should (equal (buffer-name) "*rat-kingdom doc D-0001*"))
    (should rat-kingdom-doc-view-mode)
    (should buffer-read-only)
    (let ((text (buffer-substring-no-properties (point-min) (point-max))))
      (should (string-prefix-p "D-0001: First\n" text))
      (pcase-dolist (`(,label ,value)
                     `(("Repo" "demo") ("Status" "approved") ("Topic" "setup")
                       ("Story" "S-9") ("Run" "S-9.1")
                       ("Written" ,(rat-kingdom-fact--time 0))
                       ("Recorded by" "S-9.1")))
        (should (rat-kingdom-docs-test--field-p text label value)))
      ;; The fields come first, then the text.
      (should (string-suffix-p "\n\n# First\n\nText of D-0001.\n" text)))
    (should-error (insert "x") :type 'buffer-read-only)
    ;; g reads the doc again.
    (rat-kingdom-space-put space 'doc :scope "demo" :identity "D-0001"
                           :payload '(:title "First, revised" :body "New text."
                                      :status "approved")
                           :actor "S-9.2")
    (rat-kingdom-doc-view-refresh)
    (should (string-search "D-0001: First, revised" (buffer-string)))
    (should (rat-kingdom-docs-test--field-p (buffer-string) "Topic" "-"))
    (should (rat-kingdom-docs-test--field-p (buffer-string) "Recorded by"
                                            "S-9.2"))
    ;; l goes back to the list, with point on the doc.
    (rat-kingdom-doc-view-list)
    (should (equal (buffer-name) "*rat-kingdom-docs*"))
    (should (equal (tabulated-list-get-id) "D-0001"))))

(ert-deftest rat-kingdom-docs-test-open-reads-an-id ()
  (rat-kingdom-docs-test-with-space space
    (rat-kingdom-docs-test--three space)
    (let (candidates)
      (cl-letf (((symbol-function 'rat-kingdom-space-default) (lambda () space))
                ((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest _)
                   (setq candidates collection)
                   "D-0002 (other) Second")))
        (call-interactively #'rat-kingdom-doc-open))
      (should (equal candidates '("D-0003 (demo) Third" "D-0002 (other) Second"
                                  "D-0001 (demo) First"))))
    (should (equal (buffer-name) "*rat-kingdom doc D-0002*"))))

(ert-deftest rat-kingdom-docs-test-missing-doc ()
  (rat-kingdom-docs-test-with-space space
    (should-error (rat-kingdom-doc-open "D-0001" space) :type 'user-error)
    (should-not (get-buffer "*rat-kingdom doc D-0001*"))
    (cl-letf (((symbol-function 'rat-kingdom-space-default) (lambda () space)))
      (should-error (call-interactively #'rat-kingdom-doc-open)
                    :type 'user-error))
    (rat-kingdom-docs-test--three space)
    (should-error (rat-kingdom-doc-open "D-ffff" space) :type 'user-error)
    (should-error (rat-kingdom-doc-open "  " space) :type 'user-error)
    ;; A doc forgotten while shown cannot be read again.
    (rat-kingdom-doc-open "D-0001" space)
    (rat-kingdom-doc-forget space "D-0001")
    (should-error (rat-kingdom-doc-view-refresh) :type 'user-error)))

(ert-deftest rat-kingdom-docs-test-plain-text-without-markdown-mode ()
  (rat-kingdom-docs-test-with-space space
    (rat-kingdom-docs-test--three space)
    (let ((fboundp (symbol-function 'fboundp)))
      (cl-letf (((symbol-function 'fboundp)
                 (lambda (symbol)
                   (and (not (memq symbol '(markdown-view-mode gfm-view-mode)))
                        (funcall fboundp symbol)))))
        (rat-kingdom-doc-open "D-0001" space)))
    (should (derived-mode-p 'text-mode))
    (should outline-minor-mode)
    (goto-char (point-min))
    (outline-next-heading)
    (should (looking-at "# First"))
    (should (= (funcall outline-level) 1))))

;;;; Approving and forgetting

(ert-deftest rat-kingdom-docs-test-approve-as-a-verdict-does ()
  (rat-kingdom-docs-test-with-space space
    (rat-kingdom-docs-test--three space)
    (rat-kingdom-docs-test--put space "demo" "D-0004" "Fourth" "draft"
                                :story "S-8")
    (rat-kingdom-docs nil space)
    (rat-kingdom-docs-test--goto "D-0003")
    ;; An answer of no leaves the doc as it is.
    (rat-kingdom-docs-test--answering nil
      (rat-kingdom-docs-approve))
    (should (equal (rat-kingdom-doc--field (rat-kingdom-doc-get space "D-0003")
                                           :status)
                   "draft"))
    (rat-kingdom-docs-test--answering t
      (rat-kingdom-docs-approve))
    ;; A pass verdict on the story of D-0004 does the same to it.
    (rat-kingdom-doc--approve space '(:scope "demo" :identity "S-8")
                              '(:value "pass"))
    (let ((ours (rat-kingdom-doc-get space "D-0003"))
          (verdict (rat-kingdom-doc-get space "D-0004")))
      (should (equal (rat-kingdom-doc--field ours :status) "approved"))
      (should (equal (rat-kingdom-doc--field verdict :status) "approved"))
      (should (equal (plist-get ours :modality) (plist-get verdict :modality)))
      (should (equal (plist-get ours :owner) (plist-get verdict :owner)))
      (should (equal (cl-loop for (key _) on (plist-get ours :payload) by #'cddr
                              collect key)
                     (cl-loop for (key _) on (plist-get verdict :payload)
                              by #'cddr collect key)))
      (should (equal (rat-kingdom-fact--actor space (plist-get ours :id))
                     "user")))
    ;; The list shows the change, and an approved doc cannot be approved.
    (should (equal (nth 2 (car (rat-kingdom-docs-test--rows))) "approved"))
    (rat-kingdom-docs-test--goto "D-0003")
    (rat-kingdom-docs-test--answering t
      (should-error (rat-kingdom-docs-approve) :type 'user-error))
    (should-error (rat-kingdom-doc-approve space "D-0001"))
    (should-error (rat-kingdom-doc-approve space "D-ffff"))))

(ert-deftest rat-kingdom-docs-test-forget-as-doc-forget-does ()
  (rat-kingdom-docs-test-with-space space
    (rat-kingdom-docs-test--three space)
    (rat-kingdom-docs nil space)
    (rat-kingdom-docs-test--goto "D-0002")
    (rat-kingdom-docs-test--answering nil
      (rat-kingdom-docs-forget))
    (should (rat-kingdom-doc-get space "D-0002"))
    (rat-kingdom-docs-test--answering t
      (rat-kingdom-docs-forget))
    (should-not (rat-kingdom-doc-get space "D-0002"))
    ;; The doc is archived with the reason forget, as doc_forget does.
    (let ((archived (cl-find "D-0002" (rat-kingdom-space-archived space)
                             :key (lambda (tuple) (plist-get tuple :identity))
                             :test #'equal)))
      (should archived)
      (should (eq (plist-get archived :reason) 'forget)))
    (should (rat-kingdom-doc--used-p space "D-0002"))
    (should (equal (mapcar #'car (rat-kingdom-docs-test--rows))
                   '("D-0003" "D-0001")))))

(ert-deftest rat-kingdom-docs-test-rereads-after-a-change ()
  (rat-kingdom-docs-test-with-space space
    (rat-kingdom-docs-test--three space)
    (rat-kingdom-docs nil space)
    (should (memq #'rat-kingdom-docs--on-change
                  rat-kingdom-space-change-functions))
    (rat-kingdom-docs-test--put space "demo" "D-0005" "Fifth" "draft")
    (should rat-kingdom-docs--timer)
    (cancel-timer rat-kingdom-docs--timer)
    (rat-kingdom-docs--reread)
    (with-current-buffer "*rat-kingdom-docs*"
      (should (equal (car (car (rat-kingdom-docs-test--rows))) "D-0005")))))

;;;; Doc ids as buttons

(defmacro rat-kingdom-docs-test--with-links (space &rest body)
  "Run BODY in a temporary buffer with `rat-kingdom-doc-links-mode' on.
The buffer's doc ids name docs of SPACE."
  (declare (indent 1) (debug t))
  `(with-temp-buffer
     (setq rat-kingdom-doc-links-space ,space)
     (rat-kingdom-doc-links-mode 1)
     ,@body))

(defun rat-kingdom-docs-test--links ()
  "Return the doc ids that are buttons in this buffer, with their positions.
Each is (ID START END).  Fontify the buffer first, as redisplay would."
  (jit-lock-fontify-now)
  (sort (delq nil
              (mapcar (lambda (overlay)
                        (and (overlay-get overlay 'rat-kingdom-doc-link)
                             (list (overlay-get overlay 'rat-kingdom-doc)
                                   (overlay-start overlay)
                                   (overlay-end overlay))))
                      (overlays-in (point-min) (point-max))))
        (lambda (a b) (< (nth 1 a) (nth 1 b)))))

(ert-deftest rat-kingdom-docs-test-links-only-live-ids ()
  (rat-kingdom-docs-test-with-space space
    (rat-kingdom-docs-test--three space)
    (rat-kingdom-docs-test--with-links space
      (insert "Read D-0001 and (D-0003).\n"
              "Unknown: D-ffff. Malformed: D-01, D-00011, XD-0001, d-0001, \
D-000G, D-0001x.\n")
      (let ((links (rat-kingdom-docs-test--links)))
        (should (equal (mapcar #'car links) '("D-0001" "D-0003")))
        (should (equal (buffer-substring (nth 1 (car links)) (nth 2 (car links)))
                       "D-0001")))
      ;; The help-echo shows the doc's title.
      (goto-char (point-min))
      (search-forward "D-0003")
      (let ((button (button-at (1- (point)))))
        (should button)
        (should (string-search "Third" (button-get button 'help-echo))))
      ;; The text itself has no new properties.
      (should-not (next-single-property-change (point-min) 'button))
      ;; Off, the mode leaves no buttons.
      (rat-kingdom-doc-links-mode -1)
      (should-not (rat-kingdom-docs-test--links)))))

(ert-deftest rat-kingdom-docs-test-links-do-not-open-a-space ()
  ;; With no space of its own and no open default space, the mode makes
  ;; no buttons, and it does not open the default space.
  (let ((rat-kingdom-space--default nil))
    (with-temp-buffer
      (rat-kingdom-doc-links-mode 1)
      (insert "See D-0001.")
      (should-not (rat-kingdom-docs-test--links))
      (should-not rat-kingdom-space--default))))

(ert-deftest rat-kingdom-docs-test-links-open-the-doc ()
  (rat-kingdom-docs-test-with-space space
    (rat-kingdom-docs-test--three space)
    (rat-kingdom-docs-test--with-links space
      (insert "See D-0002.")
      (rat-kingdom-docs-test--links)
      (let (opened)
        (cl-letf (((symbol-function 'rat-kingdom-doc-open)
                   (lambda (id &optional in) (push (list id in) opened))))
          (goto-char (point-min))
          (search-forward "D-00")
          (push-button))
        (should (equal opened (list (list "D-0002" space))))))))

(ert-deftest rat-kingdom-docs-test-links-in-text-inserted-later ()
  (rat-kingdom-docs-test-with-space space
    (rat-kingdom-docs-test--three space)
    (rat-kingdom-docs-test--with-links space
      (insert (propertize "Agent: " 'read-only t 'font-lock-face 'bold))
      (should-not (rat-kingdom-docs-test--links))
      ;; Text that streams in, in parts, as agent-shell inserts it, and
      ;; is read-only with its own properties.
      (let ((inhibit-read-only t))
        (insert (propertize "see D-00" 'read-only t 'font-lock-face 'bold))
        (should-not (rat-kingdom-docs-test--links))
        (insert (propertize "03 now" 'read-only t 'font-lock-face 'bold)))
      (should (equal (mapcar #'car (rat-kingdom-docs-test--links)) '("D-0003")))
      ;; The text keeps its properties and stays read-only.
      (goto-char (point-min))
      (search-forward "D-0003")
      (should (get-text-property (1- (point)) 'read-only))
      (should (eq (get-text-property (1- (point)) 'font-lock-face) 'bold))
      (should-error (insert "x") :type 'text-read-only)
      ;; A doc written later turns its id into a button, and a forgotten
      ;; doc's id is a button no more.
      (goto-char (point-max))
      (let ((inhibit-read-only t))
        (insert "\nThen D-0004."))
      (should (equal (mapcar #'car (rat-kingdom-docs-test--links)) '("D-0003")))
      (should (memq #'rat-kingdom-doc-links--on-change
                    rat-kingdom-space-change-functions))
      (rat-kingdom-docs-test--put space "demo" "D-0004" "Fourth" "draft")
      (should (equal (mapcar #'car (rat-kingdom-docs-test--links))
                     '("D-0003" "D-0004")))
      (rat-kingdom-doc-forget space "D-0003")
      (should (equal (mapcar #'car (rat-kingdom-docs-test--links))
                     '("D-0004"))))))

(ert-deftest rat-kingdom-docs-test-links-in-the-list-and-viewer ()
  (rat-kingdom-docs-test-with-space space
    (rat-kingdom-docs-test--three space)
    (rat-kingdom-docs-test--put space "demo" "D-0004" "Fourth" "draft"
                                :body "Read D-0001 first.")
    ;; In the list, the id is a button that opens the doc.
    (rat-kingdom-docs nil space)
    (rat-kingdom-docs-test--goto "D-0002")
    (let (opened)
      (cl-letf (((symbol-function 'rat-kingdom-doc-open)
                 (lambda (id &optional in) (push (list id in) opened))))
        (search-forward "D-00")
        (should (button-at (point)))
        (push-button))
      (should (equal opened (list (list "D-0002" space)))))
    ;; In the viewer, a doc id in the text is a button.
    (with-current-buffer (rat-kingdom-doc-open "D-0004" space)
      (should rat-kingdom-doc-links-mode)
      (should (member "D-0001" (mapcar #'car (rat-kingdom-docs-test--links)))))))

;;;; Telling the user

(defmacro rat-kingdom-docs-test--notices (&rest body)
  "Run BODY and return the doc notices it showed the user, oldest first."
  (declare (indent 0) (debug t))
  (let ((notices (make-symbol "notices")))
    `(let ((,notices nil))
       (cl-letf (((symbol-function 'message)
                  (lambda (format-string &rest args)
                    (let ((text (and format-string
                                     (apply #'format-message format-string
                                            args))))
                      (when (and text (string-match-p
                                       "\\`rat-kingdom: docs? D-" text))
                        (push text ,notices))
                      text))))
         ,@body)
       (nreverse ,notices))))

(ert-deftest rat-kingdom-docs-test-notice-once-for-each-event ()
  (rat-kingdom-docs-test-with-space space
    (rat-kingdom-docs-test--three space)
    (rat-kingdom-docs-test--put space "demo" "D-0004" "Fourth" "draft"
                                :story "S-8")
    (rat-kingdom-docs-test--put space "demo" "D-0005" "Fifth" "draft"
                                :story "S-8")
    (let ((rat-kingdom-doc-notify-user t))
      ;; A story whose drafts wait for review: one notice for them all.
      (should (equal (rat-kingdom-docs-test--notices
                       (rat-kingdom-doc--story-event
                        space 'review '(:scope "demo" :identity "S-8")))
                     '("rat-kingdom: docs D-0004, D-0005 are ready for review: \
Fourth; Fifth. M-x rat-kingdom-doc-open")))
      (should (equal (rat-kingdom-docs-test--notices
                       (rat-kingdom-doc--story-event
                        space 'review '(:scope "demo" :identity "S-7")))
                     '("rat-kingdom: doc D-0003 is ready for review: Third. \
M-x rat-kingdom-doc-open")))
      ;; A story with no drafts, and other events, show nothing.
      (should-not (rat-kingdom-docs-test--notices
                    (rat-kingdom-doc--story-event
                     space 'review '(:scope "demo" :identity "S-6"))
                    (rat-kingdom-doc--story-event
                     space 'parked '(:scope "demo" :identity "S-8"))))
      ;; A pass approves the drafts: one notice.  A fix shows nothing.
      (should-not (rat-kingdom-docs-test--notices
                    (rat-kingdom-doc--approve space
                                              '(:scope "demo" :identity "S-8")
                                              '(:value "fix"))))
      (should (equal (rat-kingdom-docs-test--notices
                       (rat-kingdom-doc--approve space
                                                 '(:scope "demo" :identity "S-8")
                                                 '(:value "pass")))
                     '("rat-kingdom: docs D-0004, D-0005 are approved: \
Fourth; Fifth. M-x rat-kingdom-doc-open")))
      ;; The user approves one draft in the list: one notice.
      (rat-kingdom-docs nil space)
      (rat-kingdom-docs-test--goto "D-0003")
      (should (equal (rat-kingdom-docs-test--notices
                       (cl-letf (((symbol-function 'yes-or-no-p)
                                  (lambda (_prompt) t)))
                         (rat-kingdom-docs-approve)))
                     '("rat-kingdom: doc D-0003 is approved: Third. \
M-x rat-kingdom-doc-open"))))))

(ert-deftest rat-kingdom-docs-test-notice-can-be-turned-off ()
  (rat-kingdom-docs-test-with-space space
    (rat-kingdom-docs-test--three space)
    (let ((rat-kingdom-doc-notify-user nil))
      (should-not (rat-kingdom-docs-test--notices
                    (rat-kingdom-doc--story-event
                     space 'review '(:scope "demo" :identity "S-7"))
                    (rat-kingdom-doc--approve space
                                              '(:scope "demo" :identity "S-7")
                                              '(:value "pass"))
                    (rat-kingdom-doc-approve space "D-0002")))
      (should (equal (rat-kingdom-doc--field (rat-kingdom-doc-get space "D-0003")
                                             :status)
                     "approved"))
      (should (equal (rat-kingdom-doc--field (rat-kingdom-doc-get space "D-0002")
                                             :status)
                     "approved")))))

(provide 'rat-kingdom-docs-test)
;;; rat-kingdom-docs-test.el ends here
