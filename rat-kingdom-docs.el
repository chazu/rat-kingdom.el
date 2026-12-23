;;; rat-kingdom-docs.el --- Read the docs in a space -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chaz Straney

;; Author: Chaz Straney <chaz.straney@gmail.com>
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is not part of GNU Emacs.

;;; Commentary:

;; The user's view of the docs that research stories write
;; (rat-kingdom-doc.el).  It uses plain Emacs buffers.
;;
;; M-x rat-kingdom-docs lists the live docs, newest first: id,
;; repository, status, title, story and when each was written.  With a
;; prefix argument it asks for a repository and lists only its docs.  In
;; the list:
;;
;;   RET  open the doc at point (a click on its title does too)
;;   r    show only one repository's docs (an empty answer shows all)
;;   a    approve the draft at point, after asking
;;   k    forget the doc at point, after asking (d does too)
;;   g    read the space again
;;
;; Approval does to one doc what a pass verdict does to each draft of
;; its story (`rat-kingdom-doc-approve').  Forgetting moves the doc to
;; the archive, as the king's doc_forget does (`rat-kingdom-doc-forget').
;;
;; M-x rat-kingdom-doc-open reads a doc's id, with completion, and
;; shows the doc in a read-only buffer: its fields, then its text.  The
;; text is shown in `markdown-view-mode' or `gfm-view-mode' if
;; markdown-mode is installed, and else in `text-mode' with outline
;; headings.  In that buffer q quits, g reads the doc again and l shows
;; the list.
;;
;; The king's `doc_show' shows a doc in that buffer for the user
;; (`rat-kingdom-doc-show'), and its `docs_show' shows the list
;; (`rat-kingdom-docs-show').  For the king, the buffer takes the place
;; of the buffer in the main window, as the issue inspector does, and
;; Emacs does not select its window.
;;
;; Both buffers read the space again after each change this Emacs makes
;; to its docs.
;;
;; `rat-kingdom-doc-links-mode' makes each doc id in a buffer, such as
;; D-5946, a button that opens the doc, if the id names a live doc.  Its
;; help-echo shows the doc's title.  The mode finds the ids with
;; jit-lock and makes overlays, so it does not change the text or its
;; properties, and text inserted later gets buttons too.  rat-kingdom
;; turns it on in the king's shell, in the shells of consuls and in the
;; doc viewer.  In the list, the id and the title are buttons.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'tabulated-list)
(require 'outline)
(require 'rat-kingdom-space)
(require 'rat-kingdom-git)
(require 'rat-kingdom-fact)
(require 'rat-kingdom-doc)

(declare-function markdown-view-mode "ext:markdown-mode")
(declare-function gfm-view-mode "ext:markdown-mode")

(defvar-local rat-kingdom-docs--space nil
  "The space this buffer shows the docs of.")

(defvar-local rat-kingdom-docs--repo nil
  "The repository whose docs the list shows, or nil for all.")

(defvar-local rat-kingdom-docs--id nil
  "The id of the doc this buffer shows.")

;;;; The main window

(defun rat-kingdom-docs--usable-window-p (window)
  "Return non-nil if WINDOW may be given a doc buffer in place of its buffer."
  (and (window-live-p window)
       (not (window-minibuffer-p window))
       (not (window-dedicated-p window))
       (not (window-parameter window 'window-side))))

(defun rat-kingdom-docs--display-in-main-window (buffer alist)
  "Show BUFFER in the main frame's selected window, as ALIST says.
Return the window, or nil if that window cannot take it."
  (let* ((frame (selected-frame))
         (frame (or (frame-parameter frame 'parent-frame) frame))
         (window (frame-selected-window frame)))
    (when (rat-kingdom-docs--usable-window-p window)
      (window--display-buffer buffer window 'reuse alist))))

(defun rat-kingdom-docs--display-in-largest-window (buffer alist)
  "Show BUFFER in the largest usable window of the selected frame.
ALIST is the action alist.  A window that already shows BUFFER comes
first.  Return the window, or nil if no window can take BUFFER."
  (let* ((windows (seq-filter #'rat-kingdom-docs--usable-window-p
                              (window-list nil 'no-minibuffer)))
         (window (or (seq-find (lambda (window)
                                 (eq (window-buffer window) buffer))
                               windows)
                     (car (sort windows
                                (lambda (a b)
                                  (> (* (window-total-width a)
                                        (window-total-height a))
                                     (* (window-total-width b)
                                        (window-total-height b)))))))))
    (when window
      (window--display-buffer buffer window 'reuse alist))))

(defconst rat-kingdom-docs-display-action
  '((rat-kingdom-docs--display-in-main-window
     rat-kingdom-docs--display-in-largest-window))
  "The `display-buffer' action that shows a doc buffer for the king.
The buffer takes the place of the buffer in the main frame's selected
window.  If that window is a side window, dedicated or the minibuffer,
the largest other usable window takes it.  The king's shell is often
in a side window or a dedicated one, so it keeps its window.  The issue
inspector and the epic ledger choose their window the same way.")

;;;; The list

(defconst rat-kingdom-docs--format
  [("Id" 7 t) ("Repo" 14 t) ("Status" 9 t) ("Title" 44 t) ("Story" 9 t)
   ("Written" 19 t)]
  "The columns of the doc list.")

(defun rat-kingdom-docs--status-cell (status)
  "Return STATUS, a doc's status, with a face for the list."
  (propertize (or status "")
              'face (pcase status
                      ("draft" 'warning)
                      ("approved" 'success)
                      (_ 'default))))

(defun rat-kingdom-docs--button-cell (doc label)
  "Return LABEL as a list cell: a button that opens the doc tuple DOC."
  (list label
        'action #'rat-kingdom-docs--open-button
        'rat-kingdom-doc (plist-get doc :identity)
        'help-echo (format "Open doc %s: %s" (plist-get doc :identity)
                           (or (rat-kingdom-doc--field doc :title) ""))
        'follow-link t))

(defun rat-kingdom-docs--title-cell (doc)
  "Return the title of the doc tuple DOC as a button that opens it."
  (rat-kingdom-docs--button-cell doc (or (rat-kingdom-doc--field doc :title)
                                         "")))

(defun rat-kingdom-docs--open-button (button)
  "Open the doc that BUTTON names."
  (rat-kingdom-doc-open (button-get button 'rat-kingdom-doc)
                        rat-kingdom-docs--space))

(defun rat-kingdom-docs--row (doc)
  "Return the list's row for the doc tuple DOC."
  (list (plist-get doc :identity)
        (vector (rat-kingdom-docs--button-cell doc (plist-get doc :identity))
                (or (plist-get doc :scope) "")
                (rat-kingdom-docs--status-cell
                 (rat-kingdom-doc--field doc :status))
                (rat-kingdom-docs--title-cell doc)
                (or (rat-kingdom-doc--field doc :story) "-")
                (rat-kingdom-doc--when doc))))

(defun rat-kingdom-docs--entries ()
  "Return the rows of this buffer's list, newest first."
  (mapcar #'rat-kingdom-docs--row
          (rat-kingdom-doc-list rat-kingdom-docs--space
                                :repo rat-kingdom-docs--repo)))

(defun rat-kingdom-docs--summary ()
  "Return the mode-line text: the repository and the counts."
  (let ((docs (rat-kingdom-doc-list rat-kingdom-docs--space
                                    :repo rat-kingdom-docs--repo)))
    (format " [%s] %d %s%s"
            (or rat-kingdom-docs--repo "all repositories")
            (length docs) (if (= (length docs) 1) "doc" "docs")
            (let ((drafts (cl-count "draft" docs
                                    :key (lambda (doc)
                                           (rat-kingdom-doc--field doc :status))
                                    :test #'equal)))
              (if (> drafts 0) (format ", %d draft" drafts) "")))))

(defun rat-kingdom-docs--refresh ()
  "Read the docs of this buffer's space into the list."
  (setq tabulated-list-format rat-kingdom-docs--format
        tabulated-list-entries (rat-kingdom-docs--entries)
        mode-line-process (rat-kingdom-docs--summary))
  (tabulated-list-init-header))

(defun rat-kingdom-docs--doc-at-point ()
  "Return the doc tuple of the row at point, or signal a user error."
  (let ((id (or (tabulated-list-get-id) (user-error "No doc here"))))
    (or (rat-kingdom-doc-get rat-kingdom-docs--space id)
        (user-error "Doc %s is no longer live. Press g" id))))

(defun rat-kingdom-docs--repos (space)
  "Return the names of the repositories that have docs or are registered.
SPACE is the space to look in."
  (sort (delete-dups
         (append (mapcar (lambda (repo) (plist-get repo :name))
                         (rat-kingdom-repo-list space))
                 (mapcar (lambda (doc) (plist-get doc :scope))
                         (rat-kingdom-doc-list space))))
        #'string<))

(defun rat-kingdom-docs--read-repo (space)
  "Read a repository's name for SPACE, or nil for all of them."
  (let ((answer (completing-read "Repository (empty for all): "
                                 (rat-kingdom-docs--repos space))))
    (and (not (string-blank-p answer)) answer)))

;;;; List commands

(defun rat-kingdom-docs-open ()
  "Open the doc at point."
  (interactive nil rat-kingdom-docs-mode)
  (rat-kingdom-doc-open (plist-get (rat-kingdom-docs--doc-at-point) :identity)
                        rat-kingdom-docs--space))

(defun rat-kingdom-docs-open-mouse (event)
  "Open the doc on the row that EVENT, a mouse click, is on."
  (interactive "e" rat-kingdom-docs-mode)
  (mouse-set-point event)
  (rat-kingdom-docs-open))

(defun rat-kingdom-docs-limit (repo)
  "Show only the docs of REPO, or all docs if REPO is nil."
  (interactive (list (rat-kingdom-docs--read-repo rat-kingdom-docs--space))
               rat-kingdom-docs-mode)
  (setq rat-kingdom-docs--repo repo)
  (rat-kingdom-docs--refresh)
  (tabulated-list-print))

(defun rat-kingdom-docs-approve ()
  "Approve the draft doc at point, after asking.
This does what a pass verdict on its story does to it: every later
worker in its repository is told of it."
  (interactive nil rat-kingdom-docs-mode)
  (let* ((doc (rat-kingdom-docs--doc-at-point))
         (id (plist-get doc :identity)))
    (unless (equal (rat-kingdom-doc--field doc :status) "draft")
      (user-error "Doc %s is %s, not a draft" id
                  (rat-kingdom-doc--field doc :status)))
    (when (yes-or-no-p (format "Approve doc %s, %s? " id
                               (rat-kingdom-doc--field doc :title)))
      (rat-kingdom-doc-approve rat-kingdom-docs--space id "user")
      (revert-buffer)
      ;; If the user notice is on, `rat-kingdom-doc-approve' said it.
      (unless rat-kingdom-doc-notify-user
        (message "Approved doc %s" id)))))

(defun rat-kingdom-docs-forget ()
  "Forget the doc at point, after asking.
The doc moves to the archive, as the king's doc_forget does, and no
worker is told of it again."
  (interactive nil rat-kingdom-docs-mode)
  (let* ((doc (rat-kingdom-docs--doc-at-point))
         (id (plist-get doc :identity)))
    (when (yes-or-no-p (format "Forget doc %s, %s? " id
                               (rat-kingdom-doc--field doc :title)))
      (rat-kingdom-doc-forget rat-kingdom-docs--space id)
      (revert-buffer)
      (message "Forgot doc %s" id))))

;;;; List mode

(defvar-keymap rat-kingdom-docs-mode-map
  :doc "Keymap for `rat-kingdom-docs-mode'."
  :parent tabulated-list-mode-map
  "RET" #'rat-kingdom-docs-open
  "<mouse-2>" #'rat-kingdom-docs-open-mouse
  "r" #'rat-kingdom-docs-limit
  "a" #'rat-kingdom-docs-approve
  "k" #'rat-kingdom-docs-forget
  "d" #'rat-kingdom-docs-forget)

(define-derived-mode rat-kingdom-docs-mode tabulated-list-mode "Docs"
  "List the docs in a rat-kingdom space, newest first.
\\<rat-kingdom-docs-mode-map>
\\[rat-kingdom-docs-open] opens the doc at point.
\\[rat-kingdom-docs-limit] shows only one repository's docs.
\\[rat-kingdom-docs-approve] approves the draft at point, after asking.
\\[rat-kingdom-docs-forget] forgets the doc at point, after asking.
\\[revert-buffer] reads the space again."
  :interactive nil
  (setq tabulated-list-padding 1)
  (add-hook 'tabulated-list-revert-hook #'rat-kingdom-docs--refresh nil t)
  (add-hook 'rat-kingdom-space-change-functions #'rat-kingdom-docs--on-change))

;;;###autoload
(defun rat-kingdom-docs (&optional repo space)
  "List the docs in SPACE, by default the space rat-kingdom works in.
With REPO, list only that repository's docs.  Interactively, a prefix
argument asks for the repository."
  (interactive
   (list (and current-prefix-arg
              (rat-kingdom-docs--read-repo (rat-kingdom-space-default)))))
  (let ((space (or space (rat-kingdom-space-default)))
        (buffer (get-buffer-create "*rat-kingdom-docs*")))
    (with-current-buffer buffer
      (unless (derived-mode-p 'rat-kingdom-docs-mode)
        (rat-kingdom-docs-mode))
      (setq rat-kingdom-docs--space space
            rat-kingdom-docs--repo repo)
      (rat-kingdom-docs--refresh)
      (tabulated-list-print t))
    (pop-to-buffer buffer)))

(defun rat-kingdom-docs-show (&optional repo space)
  "Show the list of the docs in SPACE in the main window, for the user.
With REPO, list only that repository's docs.  The list takes the place
of the buffer in the main window (`rat-kingdom-docs-display-action'),
and Emacs does not select its window.  Return the buffer."
  (let ((buffer (save-window-excursion
                  (rat-kingdom-docs repo space))))
    (display-buffer buffer rat-kingdom-docs-display-action)
    buffer))

;;;; One doc

(defun rat-kingdom-docs--header-line (label value)
  "Return one line of a doc's header: LABEL, then VALUE."
  (concat (propertize (format "%-13s" (concat label ":"))
                      'font-lock-face 'bold)
          (or value "-")
          "\n"))

(defun rat-kingdom-docs--insert (space doc)
  "Insert the fields and the text of the doc tuple DOC of SPACE."
  (insert (propertize (format "%s: %s" (plist-get doc :identity)
                              (rat-kingdom-doc--field doc :title))
                      'font-lock-face 'bold)
          "\n\n"
          (rat-kingdom-docs--header-line "Repo" (plist-get doc :scope))
          (rat-kingdom-docs--header-line "Status"
                                         (rat-kingdom-doc--field doc :status))
          (rat-kingdom-docs--header-line "Topic"
                                         (rat-kingdom-doc--field doc :topic))
          (rat-kingdom-docs--header-line "Story"
                                         (rat-kingdom-doc--field doc :story))
          (rat-kingdom-docs--header-line "Run" (rat-kingdom-doc--field doc :run))
          (rat-kingdom-docs--header-line "Written" (rat-kingdom-doc--when doc))
          (rat-kingdom-docs--header-line
           "Recorded by" (rat-kingdom-fact--actor space (plist-get doc :id)))
          "\n"
          (or (rat-kingdom-doc--field doc :body) "")
          "\n"))

(defun rat-kingdom-docs--outline-level ()
  "Return the level of the Markdown heading on this line: its number of #."
  (save-excursion
    (beginning-of-line)
    (if (looking-at "#+")
        (- (match-end 0) (match-beginning 0))
      1)))

(defun rat-kingdom-docs--text-mode ()
  "Turn on the major mode a doc's text is shown in.
That is `markdown-view-mode' or `gfm-view-mode' if markdown-mode is
installed, and else `text-mode' with outline headings."
  (cond ((fboundp 'markdown-view-mode) (markdown-view-mode))
        ((fboundp 'gfm-view-mode) (gfm-view-mode))
        (t (text-mode)
           (setq-local outline-regexp "#+[ \t]")
           (setq-local outline-level #'rat-kingdom-docs--outline-level)
           (outline-minor-mode 1))))

(defun rat-kingdom-docs--draw ()
  "Draw this buffer's doc again from its space.
Signal a user error if the doc is no longer live."
  (let ((doc (or (rat-kingdom-doc-get rat-kingdom-docs--space
                                      rat-kingdom-docs--id)
                 (user-error "There is no live doc %s" rat-kingdom-docs--id)))
        (line (line-number-at-pos))
        (inhibit-read-only t))
    (erase-buffer)
    (rat-kingdom-docs--insert rat-kingdom-docs--space doc)
    (goto-char (point-min))
    (forward-line (1- line))
    (set-buffer-modified-p nil)
    (setq buffer-read-only t)))

(defun rat-kingdom-doc-view-refresh ()
  "Read this buffer's doc again from the space."
  (interactive nil rat-kingdom-doc-view-mode)
  (rat-kingdom-docs--draw))

(defun rat-kingdom-doc-view-list ()
  "Show the list of docs, with point on this buffer's doc.
A list that is open keeps its repository."
  (interactive nil rat-kingdom-doc-view-mode)
  (let ((id rat-kingdom-docs--id)
        (space rat-kingdom-docs--space)
        (buffer (get-buffer "*rat-kingdom-docs*")))
    (if (and buffer
             (eq (buffer-local-value 'rat-kingdom-docs--space buffer) space))
        (progn (pop-to-buffer buffer)
               (revert-buffer))
      (rat-kingdom-docs nil space))
    (goto-char (point-min))
    (while (and (not (eobp)) (not (equal (tabulated-list-get-id) id)))
      (forward-line 1))
    (unless (equal (tabulated-list-get-id) id)
      (goto-char (point-min)))))

(defvar-keymap rat-kingdom-doc-view-mode-map
  :doc "Keymap for `rat-kingdom-doc-view-mode'."
  "q" #'quit-window
  "g" #'rat-kingdom-doc-view-refresh
  "l" #'rat-kingdom-doc-view-list
  "^" #'rat-kingdom-doc-view-list)

(define-minor-mode rat-kingdom-doc-view-mode
  "Show one rat-kingdom doc, read-only.
\\<rat-kingdom-doc-view-mode-map>
\\[quit-window] quits the window, \\[rat-kingdom-doc-view-refresh] reads \
the doc again and \\[rat-kingdom-doc-view-list] shows the list of docs."
  :lighter " Doc"
  :interactive nil)

(defun rat-kingdom-docs--candidates (space)
  "Return the completion candidates for the live docs of SPACE.
Each is the id, the repository in parentheses and the title."
  (mapcar (lambda (doc)
            (format "%s (%s) %s" (plist-get doc :identity)
                    (plist-get doc :scope)
                    (rat-kingdom-doc--field doc :title)))
          (rat-kingdom-doc-list space)))

(defun rat-kingdom-docs--read-id (space)
  "Read the id of a live doc of SPACE, with completion.
The doc at point is the default in the list of docs."
  (let ((candidates (or (rat-kingdom-docs--candidates space)
                        (user-error "There are no docs")))
        (default (and (derived-mode-p 'rat-kingdom-docs-mode)
                      (tabulated-list-get-id))))
    (car (split-string
          (completing-read "Doc: " candidates nil nil nil nil
                           (and default
                                (seq-find (lambda (candidate)
                                            (string-prefix-p
                                             (concat default " ") candidate))
                                          candidates)))))))

;;;###autoload
(defun rat-kingdom-doc-open (id &optional space)
  "Show the doc ID of SPACE, by default the space rat-kingdom works in.
The buffer is read-only.  It has the doc's fields, then its text.
Interactively, read the id with completion over the live docs.
Signal a user error if ID is not a live doc."
  (interactive (list (rat-kingdom-docs--read-id (rat-kingdom-space-default))))
  (let* ((space (or space (rat-kingdom-space-default)))
         (id (or (rat-kingdom-doc--text id) (user-error "Give a doc's id")))
         (_ (unless (rat-kingdom-doc-get space id)
              (user-error "There is no live doc %s" id)))
         (buffer (get-buffer-create (format "*rat-kingdom doc %s*" id))))
    (with-current-buffer buffer
      (unless rat-kingdom-doc-view-mode
        (let ((inhibit-read-only t))
          (erase-buffer))
        (rat-kingdom-docs--text-mode)
        (rat-kingdom-doc-view-mode 1)
        (rat-kingdom-doc-links-mode 1)
        (add-hook 'rat-kingdom-space-change-functions
                  #'rat-kingdom-docs--on-change))
      (setq rat-kingdom-docs--space space
            rat-kingdom-docs--id id)
      (rat-kingdom-docs--draw))
    (pop-to-buffer buffer)
    buffer))

(defun rat-kingdom-doc-show (id &optional space)
  "Show the doc ID of SPACE in the main window, for the user.
SPACE is by default the space rat-kingdom works in.  The doc's buffer
is the one `rat-kingdom-doc-open' makes.  It takes the place of the
buffer in the main window (`rat-kingdom-docs-display-action'), and
Emacs does not select its window.  Signal a user error if ID is not a
live doc.  Return the buffer."
  (let ((buffer (save-window-excursion
                  (rat-kingdom-doc-open id space))))
    (display-buffer buffer rat-kingdom-docs-display-action)
    buffer))

;;;; Doc ids as buttons

(defconst rat-kingdom-doc-links-regexp "\\_<D-[0-9a-f]\\{4\\}\\_>"
  "The regexp that matches a doc's id, as `rat-kingdom-doc--new-id' makes it.
That is D- and four lowercase hex digits, as a whole symbol.")

(defvar-local rat-kingdom-doc-links-space nil
  "The space whose docs this buffer's doc ids name.
If nil, it is the space of the doc buffer, or else the space rat-kingdom
works in (`rat-kingdom-space-default'), if that space is open.")

(define-button-type 'rat-kingdom-doc-link
  'action #'rat-kingdom-doc-links--open
  'follow-link t)

(defun rat-kingdom-doc-links--space ()
  "Return the space whose docs this buffer's doc ids name, or nil.
The space rat-kingdom works in counts only if it is open: the mode does
not open it."
  (or rat-kingdom-doc-links-space
      rat-kingdom-docs--space
      (and rat-kingdom-space--default
           (rat-kingdom-space-db rat-kingdom-space--default)
           rat-kingdom-space--default)))

(defun rat-kingdom-doc-links--open (button)
  "Open the doc that BUTTON names, with `rat-kingdom-doc-open'."
  (rat-kingdom-doc-open (button-get button 'rat-kingdom-doc)
                        (button-get button 'rat-kingdom-doc-space)))

(defun rat-kingdom-doc-links--remove (start end)
  "Remove the doc id buttons between START and END."
  (dolist (overlay (overlays-in start end))
    (when (overlay-get overlay 'rat-kingdom-doc-link)
      (delete-overlay overlay))))

(defun rat-kingdom-doc-links--doc (space id)
  "Return the live doc ID of SPACE, or nil.
Return nil also if SPACE is nil or reading it fails."
  (and space
       (condition-case nil
           (rat-kingdom-doc-get space id)
         (error nil))))

(defun rat-kingdom-doc-links--fontify (start end)
  "Make each doc id between START and END that names a live doc a button.
For `jit-lock-register'.  The buttons are overlays, so the text and its
properties do not change.  The region grows to whole lines first."
  (save-excursion
    (save-match-data
      (let* ((start (progn (goto-char start) (line-beginning-position)))
             (end (progn (goto-char (min end (point-max)))
                         (line-end-position)))
             (case-fold-search nil)
             (space nil))
        (rat-kingdom-doc-links--remove start end)
        (goto-char start)
        (while (re-search-forward rat-kingdom-doc-links-regexp end t)
          (let* ((id (match-string-no-properties 0))
                 (space (or space (rat-kingdom-doc-links--space)))
                 (doc (rat-kingdom-doc-links--doc space id)))
            (when doc
              (make-button (match-beginning 0) (match-end 0)
                           :type 'rat-kingdom-doc-link
                           'rat-kingdom-doc-link t
                           'evaporate t
                           'rat-kingdom-doc id
                           'rat-kingdom-doc-space space
                           'help-echo
                           (format "Doc %s: %s. Click or RET to open it"
                                   id (rat-kingdom-doc--field doc :title))))))
        `(jit-lock-bounds ,start . ,end)))))

;;;###autoload
(define-minor-mode rat-kingdom-doc-links-mode
  "Make each doc id in this buffer that names a live doc a button.
A doc id is D- and four hex digits, as D-5946.  The button opens the
doc with `rat-kingdom-doc-open', and its help-echo shows the doc's
title.  Text that is inserted later gets buttons too.  The buttons are
overlays, so the text and its properties do not change, and read-only
text stays read-only.  rat-kingdom turns the mode on in the king's
shell, in the shells of consuls and in the doc viewer."
  :lighter nil
  (jit-lock-unregister #'rat-kingdom-doc-links--fontify)
  (save-restriction
    (widen)
    (rat-kingdom-doc-links--remove (point-min) (point-max)))
  (when rat-kingdom-doc-links-mode
    (jit-lock-register #'rat-kingdom-doc-links--fontify)
    (add-hook 'rat-kingdom-space-change-functions
              #'rat-kingdom-doc-links--on-change)))

(defun rat-kingdom-doc-links--buffers ()
  "Return the live buffers with `rat-kingdom-doc-links-mode' on."
  (cl-remove-if-not (lambda (buffer)
                      (buffer-local-value 'rat-kingdom-doc-links-mode buffer))
                    (buffer-list)))

(defun rat-kingdom-doc-links--on-change (_space _op subject)
  "Look for doc ids again in each buffer with the link mode on.
For `rat-kingdom-space-change-functions'.  Only a change to a doc
counts: SUBJECT must be a doc tuple.  Then a new doc's id becomes a
button, and a forgotten doc's id is a button no more.  Emacs looks
again only at the text it shows, when it next shows it."
  (let ((buffers (rat-kingdom-doc-links--buffers)))
    (if (null buffers)
        (remove-hook 'rat-kingdom-space-change-functions
                     #'rat-kingdom-doc-links--on-change)
      (when (eq (plist-get subject :category) 'doc)
        (dolist (buffer buffers)
          (with-current-buffer buffer
            (jit-lock-refontify)))))))

;;;; Reading again after a change

(defvar rat-kingdom-docs--timer nil
  "The timer for a pending re-read of the doc buffers, if any.")

(defun rat-kingdom-docs--buffers (&optional space)
  "Return the live doc list and doc buffers, or only those showing SPACE."
  (cl-remove-if-not
   (lambda (buffer)
     (and (with-current-buffer buffer
            (or (derived-mode-p 'rat-kingdom-docs-mode)
                rat-kingdom-doc-view-mode))
          (or (null space)
              (eq (buffer-local-value 'rat-kingdom-docs--space buffer)
                  space))))
   (buffer-list)))

(defun rat-kingdom-docs--reread ()
  "Read the docs again into every doc buffer whose space is still open.
A doc buffer whose doc is gone is left as it is."
  (setq rat-kingdom-docs--timer nil)
  (dolist (buffer (rat-kingdom-docs--buffers))
    (with-current-buffer buffer
      (when (rat-kingdom-space-db rat-kingdom-docs--space)
        (if (derived-mode-p 'rat-kingdom-docs-mode)
            (revert-buffer)
          (when (rat-kingdom-doc-get rat-kingdom-docs--space
                                     rat-kingdom-docs--id)
            (rat-kingdom-docs--draw)))))))

(defun rat-kingdom-docs--on-change (space _op subject)
  "Read the doc buffers of SPACE again, once Emacs is idle.
Only a change to a doc counts: SUBJECT must be a doc tuple."
  (if (null (rat-kingdom-docs--buffers))
      (remove-hook 'rat-kingdom-space-change-functions
                   #'rat-kingdom-docs--on-change)
    (when (and (eq (plist-get subject :category) 'doc)
               (rat-kingdom-docs--buffers space)
               (not rat-kingdom-docs--timer))
      (setq rat-kingdom-docs--timer
            (run-with-idle-timer 0.2 nil #'rat-kingdom-docs--reread)))))

(provide 'rat-kingdom-docs)
;;; rat-kingdom-docs.el ends here
