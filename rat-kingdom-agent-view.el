;;; rat-kingdom-agent-view.el --- A card view of agent-shell sessions -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chaz Straney

;; Author: Chaz Straney <chaz.straney@gmail.com>
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is not part of GNU Emacs.

;;; Commentary:

;; The agent view is a live view of every `agent-shell' session you
;; have open.  Each session is a card: its status, what it is doing
;; right now, and buttons for what you can do about it.  A permission
;; request shows up on the card with its options as buttons, so you can
;; answer it without visiting the shell.
;;
;; The code came from deathless 8cfd921.
;;
;; The view updates from agent-shell's own events instead of polling,
;; through the store of rat-kingdom-agent-view-store.el, so a card
;; changes the moment its agent does, and only that card is redrawn.
;;
;;   M-x rat-kingdom-agent-view
;;
;; Keys on a card: RET open, a allow, A always allow, r reject,
;; i interrupt, k kill, R restart, S story, b board.  On the card of a
;; rat-kingdom run, k and R go through rat-kingdom: k stops a worker or
;; a foreman, dismisses a consul, and refuses the king; R restarts the
;; king in place and refuses any other run.  Anywhere: n/p
;; next/previous card, N next card waiting on you, c new agent,
;; v compact/full, g refresh, q quit, ? help.  Every button is
;; clickable.
;;
;; Cards are compact by default: one line each, opening up only for a
;; pending permission or a failure.  See `rat-kingdom-agent-view-compact'.
;;
;; A card's first line shows the status, the project and the title on
;; the left, and the clock on the right.
;;
;; A card of a session that rat-kingdom runs, a run, says what the
;; session is.  Its title names the run, as King or S-3a9c · Pip-3a9c:
;; Fix the parser, its project is the run's repository, and the right
;; side shows the workflow step of the run's story and the run's state
;; when that says more than the status pill.  Every fact about a run
;; comes from `rat-kingdom-buffer-run', read when the card is drawn, so
;; the store keeps only what agent-shell says.  The view follows
;; `rat-kingdom-space-change-functions' and draws those cards again when
;; their run or story changes.
;; `rat-kingdom-agent-view-card-header-format' and
;; `rat-kingdom-agent-view-card-compact-format' change what goes where,
;; and `rat-kingdom-agent-view-card-parts' adds parts of your own.

;;; Code:

(require 'cl-lib)
(require 'map)
(require 'seq)
(require 'subr-x)
(require 'vui)
(require 'rat-kingdom-agent-view-store)

(declare-function agent-shell-new-shell "agent-shell")
(declare-function agent-shell-buffers "agent-shell")
(declare-function agent-shell-interrupt "agent-shell")
(declare-function agent-shell-restart "agent-shell")
(declare-function agent-shell-set-session-model "agent-shell")
(declare-function agent-shell-set-session-mode "agent-shell")
(declare-function agent-shell-view-traffic "agent-shell")
(declare-function agent-shell-jump-to-latest-permission-button-row
                  "agent-shell")
(declare-function rat-kingdom-buffer-run "rat-kingdom")
(declare-function rat-kingdom-king-restart "rat-kingdom")
(declare-function rat-kingdom-board "rat-kingdom-board")
(declare-function rat-kingdom-board-show-story "rat-kingdom-board")
(declare-function rat-kingdom-consul-dismiss "rat-kingdom-consul")
(declare-function rat-kingdom-consul-role-title "rat-kingdom-mcp")
(declare-function rat-kingdom-foreman-stop "rat-kingdom-foreman")
(declare-function rat-kingdom-reaction-run "rat-kingdom-reaction")
(declare-function rat-kingdom-run-get "rat-kingdom-run")
(declare-function rat-kingdom-run-stop "rat-kingdom-run")
(declare-function rat-kingdom-space-default "rat-kingdom-space")
(defvar agent-shell-cwd-function)
(defvar rat-kingdom-run-buffer-id)
(defvar rat-kingdom-space-change-functions)

;;;; Customization

(defgroup rat-kingdom-agent-view nil
  "A view of every agent-shell session."
  :group 'rat-kingdom
  :prefix "rat-kingdom-agent-view-")

(defcustom rat-kingdom-agent-view-buffer-name "*rat-kingdom-agent-view*"
  "Name of the dashboard buffer."
  :type 'string)

(defcustom rat-kingdom-agent-view-display-buffer-action
  '((display-buffer-reuse-window display-buffer-in-side-window)
    (side . right)
    (window-width . 0.38)
    (preserve-size . (t . nil)))
  "Display action used by \\[rat-kingdom-agent-view] to show the dashboard.
See `display-buffer' for the format."
  :type '(cons (repeat :tag "Functions" function) (alist :tag "Alist")))

(defcustom rat-kingdom-agent-view-open-action #'pop-to-buffer
  "Function called with a shell buffer to open it from the dashboard."
  :type 'function)

(defcustom rat-kingdom-agent-view-max-width 100
  "Widest the cards may grow, in columns."
  :type 'natnum)

(defcustom rat-kingdom-agent-view-order 'stable
  "How cards are ordered.
`stable' keeps creation order, so a card never moves under you.
`attention' puts sessions waiting on you first, then working ones.
`role' puts the rat-kingdom king first, then consuls (and runs in other
conversational roles), then the foremen and workers of each
repository, a repository at a time, and last the sessions that
rat-kingdom does not run.  Cards in one group keep creation order."
  :type '(choice (const :tag "Creation order" stable)
                 (const :tag "Needs attention first" attention)
                 (const :tag "By rat-kingdom role" role)))

(defcustom rat-kingdom-agent-view-compact t
  "Whether cards are drawn on one line each.
A compact card shows only the line
`rat-kingdom-agent-view-card-compact-format' lays out, and opens up
only when it needs you: a pending permission gets its buttons, a
failure its error.  nil draws full cards, with details and buttons.
`auto' goes compact only when the full cards would not fit the
window's height.  \\<rat-kingdom-agent-view-mode-map>\
\\[rat-kingdom-agent-view-toggle-compact] toggles it in the dashboard."
  :type '(choice (const :tag "Full cards" nil)
                 (const :tag "Compact" t)
                 (const :tag "Compact when full cards do not fit" auto)))

(defcustom rat-kingdom-agent-view-confirm-kill t
  "When non-nil, ask before killing a session."
  :type 'boolean)

(defcustom rat-kingdom-agent-view-run-interval 0.5
  "The fewest seconds between two redraws for changes to runs.
A change in the space to a run, a story or an epic draws the cards of
rat-kingdom runs again, at most this often."
  :type 'number)

;;;; Card layout

(defconst rat-kingdom-agent-view--card-format-type
  (let ((part '(choice (const :tag "Status pill" status)
                       (const :tag "Project name" project)
                       (const :tag "Title" title)
                       (const :tag "Current tool call" activity)
                       (const :tag "Agent name" agent)
                       (const :tag "Directory" dir)
                       (const :tag "Clock" clock)
                       (const :tag "Role of a run" role)
                       (const :tag "Story of a run" story)
                       (const :tag "Workflow step of a run" step)
                       (const :tag "State of a run" run-state)
                       (symbol :tag
                               "Part from `rat-kingdom-agent-view-card-parts'"))))
    `(list (const :format "" :left) (repeat :tag "Left" ,part)
           (const :format "" :right) (repeat :tag "Right" ,part)))
  "Customize type of a card line layout.")

(defcustom rat-kingdom-agent-view-card-header-format
  '(:left (status project title) :right (step run-state agent clock))
  "Layout of the first line of a full card.
The value is a plist (:left PARTS :right PARTS).  The :left PARTS
are drawn in order from the left edge; the :right PARTS end at the
right edge.  Each part is a key of `rat-kingdom-agent-view-card-parts'.
The built-in parts are:

  `status'    the status pill
  `project'   the project the session works in: the repository of a
              run, else see `rat-kingdom-agent-view-project-name'
  `title'     the session title, a button that opens the session; a
              run's title names the run
  `activity'  the tool call a working session is running
  `agent'     the agent's name
  `dir'       the session's directory, shortened
  `clock'     how long the turn has run, or how long ago it ended
  `role'      a run's role: king, worker, researcher, foreman, consul
  `story'     the id of a worker's story
  `step'      the workflow step a worker's story is in
  `run-state' a run's state, when it says more than the status pill

A run is a session that rat-kingdom runs; see
`rat-kingdom-agent-view-run'.  The last four parts show nothing on
the card of any other session.

A part that has nothing to show is left out.  The right side keeps
its full width, and `title' and `activity' share what is left, cut
to fit.  Other parts keep their width; `project' is cut to
`rat-kingdom-agent-view-project-max-width'.  When `project' comes
before `title', it is padded so titles line up from card to card.

For the layout from before project names, use
  (:left (status title) :right (agent dir clock))"
  :type rat-kingdom-agent-view--card-format-type)

(defcustom rat-kingdom-agent-view-card-compact-format
  '(:left (status project title activity) :right (step run-state clock))
  "Layout of a compact card's line.
The format is that of `rat-kingdom-agent-view-card-header-format'.
For the layout from before project names, use
  (:left (status title activity) :right (dir clock))"
  :type rat-kingdom-agent-view--card-format-type)

(defconst rat-kingdom-agent-view--default-card-parts
  '((status   . rat-kingdom-agent-view-part-status)
    (project  . rat-kingdom-agent-view-part-project)
    (title    . rat-kingdom-agent-view-part-title)
    (activity . rat-kingdom-agent-view-part-activity)
    (agent    . rat-kingdom-agent-view-part-agent)
    (dir      . rat-kingdom-agent-view-part-dir)
    (clock    . rat-kingdom-agent-view-part-clock)
    (role     . rat-kingdom-agent-view-part-role)
    (story    . rat-kingdom-agent-view-part-story)
    (step     . rat-kingdom-agent-view-part-step)
    (run-state . rat-kingdom-agent-view-part-run-state))
  "The built-in card parts and the functions that draw them.")

(defcustom rat-kingdom-agent-view-card-parts
  (copy-alist rat-kingdom-agent-view--default-card-parts)
  "Alist of card parts: PART to a FUNCTION that draws it.
`rat-kingdom-agent-view-card-header-format' and
`rat-kingdom-agent-view-card-compact-format' name parts by the keys
of this alist.  Add an entry to define a part of your own, or change
one to draw a built-in part differently.  A built-in part missing
from this alist keeps its default function.

FUNCTION is called with the session and its status, a symbol such
as `working' (see `rat-kingdom-agent-view-session-status'), and
returns a string or nil.  nil, or an empty string, leaves the part
out.  The string is inserted as it is, so give it a face with
`propertize'; a `help-echo' property becomes its tooltip.

Only `title' and `activity' are cut to fit the line; keep other
parts short.  `rat-kingdom-agent-view-card-width' holds the width of
the card being drawn.  The `title' part is always drawn as a button
that opens the session.

The first part of a line carries a `rat-kingdom-agent-view-buffer'
text property holding the session's shell buffer, which is how
commands find the card at point.  The dashboard adds it; a part
function need not."
  :type '(alist :key-type (symbol :tag "Part")
                :value-type (function :tag "Function")))

(defcustom rat-kingdom-agent-view-project-max-width 24
  "Widest a project name on a card may be, in columns.
A longer name is cut and ends in an ellipsis."
  :type 'natnum)

;;;; Faces

(defface rat-kingdom-agent-view-title
  '((t :inherit bold))
  "Face for a session's title.")

(defface rat-kingdom-agent-view-project
  '((((class color) (min-colors 88) (background dark))
     :foreground "#bb9af7" :weight bold)
    (((class color) (min-colors 88) (background light))
     :foreground "#7340b8" :weight bold)
    (t :inherit (font-lock-constant-face bold)))
  "Face for the project a session works in.")

(defface rat-kingdom-agent-view-meta
  '((t :inherit shadow))
  "Face for secondary details on a card.")

(defface rat-kingdom-agent-view-rule
  '((t :inherit shadow))
  "Face for horizontal rules.")

(defface rat-kingdom-agent-view-activity
  '((t :inherit (shadow italic)))
  "Face for a working session's current activity.")

(defface rat-kingdom-agent-view-status-waiting
  '((t :inherit warning))
  "Colour of sessions waiting on a permission.")

(defface rat-kingdom-agent-view-status-working
  '((((class color) (background dark)) :foreground "#7aa2f7")
    (((class color) (background light)) :foreground "#2a5bd7")
    (t :inherit font-lock-function-name-face))
  "Colour of sessions running a turn.")

(defface rat-kingdom-agent-view-status-done
  '((t :inherit success))
  "Colour of sessions whose finished turn you have not seen.")

(defface rat-kingdom-agent-view-status-ready
  '((t :inherit success))
  "Colour of idle sessions.")

(defface rat-kingdom-agent-view-status-starting
  '((t :inherit shadow))
  "Colour of sessions still starting.")

(defface rat-kingdom-agent-view-status-failed
  '((t :inherit error))
  "Colour of sessions whose last turn failed.")

(defface rat-kingdom-agent-view-status-stopped
  '((t :inherit shadow))
  "Colour of sessions whose last turn was cut short.")

(defface rat-kingdom-agent-view-status-exited
  '((t :inherit shadow))
  "Colour of sessions whose agent process is gone.")

(defface rat-kingdom-agent-view-run-blocked
  '((t :inherit (warning bold)))
  "Face for the state of a run whose agent called the block tool.")

(defface rat-kingdom-agent-view-button
  '((t :inherit custom-button))
  "Face for card buttons.")

(defface rat-kingdom-agent-view-button-allow
  '((((class color) (min-colors 88) (background dark))
     :inherit rat-kingdom-agent-view-button
     :foreground "#1a1b26" :background "#9ece6a")
    (((class color) (min-colors 88) (background light))
     :inherit rat-kingdom-agent-view-button
     :foreground "white" :background "#2e7d32")
    (t :inherit rat-kingdom-agent-view-button))
  "Face for buttons that allow a tool call.")

(defface rat-kingdom-agent-view-button-reject
  '((((class color) (min-colors 88) (background dark))
     :inherit rat-kingdom-agent-view-button
     :foreground "#1a1b26" :background "#f7768e")
    (((class color) (min-colors 88) (background light))
     :inherit rat-kingdom-agent-view-button
     :foreground "white" :background "#c62828")
    (t :inherit rat-kingdom-agent-view-button))
  "Face for buttons that reject a tool call.")

;;;; Formatting helpers

(defconst rat-kingdom-agent-view--spinner ["◐" "◓" "◑" "◒"]
  "Frames of the working indicator.")

(defconst rat-kingdom-agent-view--statuses
  '((waiting  "◆" "NEEDS YOU" rat-kingdom-agent-view-status-waiting)
    (working  nil "WORKING"   rat-kingdom-agent-view-status-working)
    (done     "●" "DONE"      rat-kingdom-agent-view-status-done)
    (failed   "✗" "FAILED"    rat-kingdom-agent-view-status-failed)
    (starting "○" "STARTING"  rat-kingdom-agent-view-status-starting)
    (stopped  "■" "STOPPED"   rat-kingdom-agent-view-status-stopped)
    (ready    "○" "READY"     rat-kingdom-agent-view-status-ready)
    (exited   "✕" "EXITED"    rat-kingdom-agent-view-status-exited))
  "Status symbol to (GLYPH LABEL FACE).  A nil GLYPH is the spinner.")

(defconst rat-kingdom-agent-view--pill-width 13
  "Columns every status pill is padded to, so titles line up.")

(defun rat-kingdom-agent-view--status-face (status)
  "Return the face that colours STATUS."
  (nth 2 (alist-get status rat-kingdom-agent-view--statuses)))

(defun rat-kingdom-agent-view--glyph (status)
  "Return the glyph for STATUS, animating the working spinner."
  (or (nth 0 (alist-get status rat-kingdom-agent-view--statuses))
      (aref rat-kingdom-agent-view--spinner
            (mod (truncate (float-time))
                 (length rat-kingdom-agent-view--spinner)))))

(defun rat-kingdom-agent-view--pill-face (status)
  "Return a face for a filled pill in STATUS's colour."
  (let* ((face (rat-kingdom-agent-view--status-face status))
         (colour (face-foreground face nil t)))
    (if (and colour (display-graphic-p))
        `(:background ,colour
          :foreground ,(or (face-background 'default nil t) "black")
          :weight bold)
      `(:inherit ,face :weight bold :inverse-video t))))

(defun rat-kingdom-agent-view--pill (status)
  "Return the padded status pill string for STATUS."
  (let ((label (format " %s %s " (rat-kingdom-agent-view--glyph status)
                       (nth 1 (alist-get status
                                         rat-kingdom-agent-view--statuses)))))
    (propertize (string-pad label rat-kingdom-agent-view--pill-width)
                'face (rat-kingdom-agent-view--pill-face status))))

(defun rat-kingdom-agent-view--duration (seconds)
  "Format SECONDS as a short duration such as 4m12s."
  (let ((s (max 0 (truncate seconds))))
    (cond ((< s 60) (format "%ds" s))
          ((< s 3600) (format "%dm%02ds" (/ s 60) (% s 60)))
          ((< s 86400) (format "%dh%02dm" (/ s 3600) (/ (% s 3600) 60)))
          (t (format "%dd" (/ s 86400))))))

(defun rat-kingdom-agent-view--ago (time)
  "Format TIME, a `float-time', as a coarse age such as 12m ago."
  (let ((s (truncate (- (float-time) time))))
    (cond ((< s 45) "just now")
          ((< s 3600) (format "%dm ago" (max 1 (/ s 60))))
          ((< s 86400) (format "%dh ago" (/ s 3600)))
          (t (format "%dd ago" (/ s 86400))))))

(defun rat-kingdom-agent-view--tokens (n)
  "Format token count N compactly, such as 45.2k."
  (cond ((< n 1000) (format "%d" n))
        ((< n 1000000) (format "%.1fk" (/ n 1000.0)))
        (t (format "%.2fM" (/ n 1000000.0)))))

(defun rat-kingdom-agent-view--usage-text (usage)
  "Return a short summary of agent-shell USAGE, or nil."
  (let ((used (or (map-elt usage :context-used) 0))
        (size (or (map-elt usage :context-size) 0))
        (total (or (map-elt usage :total-tokens) 0))
        (cost (or (map-elt usage :cost-amount) 0)))
    (string-join
     (delq nil
           (list (cond ((> size 0)
                        (format "ctx %s/%s (%d%%)"
                                (rat-kingdom-agent-view--tokens used)
                                (rat-kingdom-agent-view--tokens size)
                                (round (* 100.0 (/ (float used) size)))))
                       ((> total 0)
                        (format "%s tokens"
                                (rat-kingdom-agent-view--tokens total))))
                 (when (> cost 0) (format "$%.2f" cost))))
     " · ")))

(defun rat-kingdom-agent-view--clock (session)
  "Return the time column for SESSION."
  (let ((start (rat-kingdom-agent-view-session-turn-start session))
        (end (rat-kingdom-agent-view-session-finished-at session)))
    (cond (start (rat-kingdom-agent-view--duration (- (float-time) start)))
          (end (rat-kingdom-agent-view--ago end))
          (t ""))))

(defun rat-kingdom-agent-view--short-dir (dir width)
  "Return DIR cut down to WIDTH columns, dropping leading components.
A shortened DIR starts with an ellipsis, so ~/dev/birnam/birnam can
become …/birnam/birnam."
  (cond ((or (null dir) (< width 1)) "")
        ((<= (string-width dir) width) dir)
        (t (let ((parts (reverse (split-string dir "/" t)))
                 kept)
             (while (and parts
                         (<= (+ 2 (string-width
                                   (string-join (cons (car parts) kept) "/")))
                             width))
               (push (pop parts) kept))
             (if kept
                 (concat "…/" (string-join kept "/"))
               (let ((last (or (car parts) dir)))
                 (concat "…" (substring last
                                        (- (min (length last)
                                                (max 0 (1- width))))))))))))

(defun rat-kingdom-agent-view--clock-cell (session)
  "Return SESSION's clock right-aligned in a fixed-width cell.
The cell is as wide as the widest clock (\"just now\"), so the
directories just left of it line up from card to card."
  (string-pad (rat-kingdom-agent-view--clock session) 8 nil t))

(defun rat-kingdom-agent-view--width ()
  "Return the width cards are laid out to in the current buffer."
  (let ((window (get-buffer-window (current-buffer) t)))
    (max 40 (min rat-kingdom-agent-view-max-width
                 (- (if window (window-body-width window) 80) 2)))))

(defun rat-kingdom-agent-view--fit (string width)
  "Truncate STRING to WIDTH columns, with an ellipsis when cut."
  (truncate-string-to-width (or string "") (max 0 width) nil nil "…"))

;;;; Project names

(defvar rat-kingdom-agent-view--project-names (make-hash-table :test #'equal)
  "Project names already worked out, by directory.")

(defun rat-kingdom-agent-view--git-toplevel (dir)
  "Return the top directory of the Git work tree DIR is in, or nil."
  (unless (or (file-remote-p dir)
              (not (file-directory-p dir))
              (not (executable-find "git")))
    (with-temp-buffer
      (let ((default-directory dir))
        (when (eql 0 (ignore-errors
                       (call-process "git" nil '(t nil) nil
                                     "rev-parse" "--show-toplevel")))
          (let ((top (string-trim (buffer-string))))
            (unless (string-empty-p top) top)))))))

(defun rat-kingdom-agent-view-project-name (dir)
  "Return the name of the project directory DIR belongs to.
That is the name of the top of DIR's Git work tree, or failing that
DIR's own name.  The answer is kept per directory, so Git runs once
for each.  The card of a rat-kingdom run names the run's repository
instead; see `rat-kingdom-agent-view-part-project'."
  (let ((dir (file-name-as-directory (expand-file-name dir))))
    (or (gethash dir rat-kingdom-agent-view--project-names)
        (puthash dir
                 (or (when-let* ((top (rat-kingdom-agent-view--git-toplevel
                                       dir)))
                       (file-name-nondirectory (directory-file-name top)))
                     (let ((base (file-name-nondirectory
                                  (directory-file-name dir))))
                       (if (string-empty-p base) dir base)))
                 rat-kingdom-agent-view--project-names))))

;;;; Runs
;;
;; A session that rat-kingdom runs is a run.  What the card says about
;; the run is read from `rat-kingdom-buffer-run' as the card is drawn,
;; never kept in the store.

(defvar rat-kingdom-agent-view--runs nil
  "Hash table of the runs read in this render, by shell buffer, or nil.
A render reads each session's run once, whatever its parts ask.")

(defun rat-kingdom-agent-view--read-run (buffer)
  "Return the description of the run whose agent works in BUFFER, or nil.
That is what `rat-kingdom-buffer-run' returns.  nil also when
rat-kingdom is not loaded, or when the space cannot be read."
  (when (and (fboundp 'rat-kingdom-buffer-run)
             (buffer-live-p buffer)
             (boundp 'rat-kingdom-run-buffer-id)
             (buffer-local-value 'rat-kingdom-run-buffer-id buffer))
    (condition-case err
        (rat-kingdom-buffer-run buffer)
      (error (message "rat-kingdom-agent-view: %s"
                      (error-message-string err))
             nil))))

(defun rat-kingdom-agent-view-run (session)
  "Return the rat-kingdom run SESSION is, or nil if it is no run.
The value is a property list, as `rat-kingdom-buffer-run' describes:
`:role', `:id', `:name', `:story', `:step', `:title', `:repo' and
`:state'.  For functions in `rat-kingdom-agent-view-card-parts'."
  (let ((buffer (rat-kingdom-agent-view-session-buffer session)))
    (if (not rat-kingdom-agent-view--runs)
        (rat-kingdom-agent-view--read-run buffer)
      (let ((run (gethash buffer rat-kingdom-agent-view--runs 'unread)))
        (if (not (eq run 'unread))
            run
          (puthash buffer (rat-kingdom-agent-view--read-run buffer)
                   rat-kingdom-agent-view--runs))))))

(defun rat-kingdom-agent-view--run-title (run)
  "Return the title of the card of RUN, or nil if it has none.
That is King, S-3a9c · Pip-3a9c: Fix the parser for a worker,
Foreman Whiskers-T-1: Faster builds, or Consul Scamper-5c1e: The
release plan.  A run in another conversational role is named as a
consul is, with its role for the word Consul, as Naur survey
Scamper-5c1e: The parser (`rat-kingdom-consul-role-title')."
  (let* ((name (or (plist-get run :name) (plist-get run :id)))
         (title (plist-get run :title))
         (text (pcase (plist-get run :role)
                 ('king "King")
                 ((or 'rat 'researcher)
                  (concat (string-join
                           (delq nil (list (plist-get run :story) name))
                           " · ")
                          (and title (concat ": " title))))
                 ('foreman (concat "Foreman " name
                                   (and title (concat ": " title))))
                 ((and (pred rat-kingdom-consul-role-p) role)
                  (concat (rat-kingdom-consul-role-title role)
                          " " name (and title (concat ": " title)))))))
    (unless (or (null text) (string-empty-p text))
      text)))

(defconst rat-kingdom-agent-view--role-names
  '((king . "king") (rat . "worker") (researcher . "researcher")
    (foreman . "foreman") (consul . "consul") (naur . "naur")
    (naur-survey . "naur survey") (naur-explore . "naur explore"))
  "Run role to the word a card shows for it.")

(defun rat-kingdom-agent-view--run-state-text (state status)
  "Return the words for the run STATE on a card in STATUS, or nil.
STATE is a run's state, a string such as \"blocked\".  STATUS is the
session's status.  Return nil when the state says no more than the
status pill: a run is working from when its agent starts until it
reports, and a state of the same name as STATUS adds nothing."
  (let ((text (if (equal state "ready") "finished" state)))
    (unless (or (null state)
                (equal state "working")
                (equal text (symbol-name status)))
      text)))

(defun rat-kingdom-agent-view--run-change-p (op subject)
  "Return non-nil when OP on SUBJECT in the space may change a card.
OP and SUBJECT are as for `rat-kingdom-space-change-functions'.  A
change to a run that a tracked session is, and any change to a story,
an epic or the tuples of an owner, may change a run's card when some
tracked session is a run."
  (let ((ids (and (boundp 'rat-kingdom-run-buffer-id)
                  (delq nil
                        (mapcar
                         (lambda (session)
                           (let ((buffer (rat-kingdom-agent-view-session-buffer
                                          session)))
                             (and (buffer-live-p buffer)
                                  (buffer-local-value
                                   'rat-kingdom-run-buffer-id buffer))))
                         (rat-kingdom-agent-view-store-sessions))))))
    (and ids
         (or (memq op '(sweep expire))
             (pcase (plist-get subject :category)
               ('run (member (plist-get subject :identity) ids))
               ((or 'story 'epic) t))))))

;;;; Card parts
;;
;; The parts a card line is built from; see
;; `rat-kingdom-agent-view-card-parts'.

(defvar rat-kingdom-agent-view-card-width 80
  "Width of the card being drawn.
For functions in `rat-kingdom-agent-view-card-parts'.")

(defvar rat-kingdom-agent-view--project-column nil
  "Width the `project' part is padded to in this render, or nil.")

(defconst rat-kingdom-agent-view--flexible-parts '(title activity)
  "Parts that are cut to fit a card line.")

(defun rat-kingdom-agent-view-part-status (_session status)
  "Return the status pill for STATUS."
  (rat-kingdom-agent-view--pill status))

(defun rat-kingdom-agent-view-part-project (session _status)
  "Return the project SESSION works in, cut to fit.
That is the repository of a rat-kingdom run, else the project of
SESSION's directory, `rat-kingdom-agent-view-project-name'.  The
width is `rat-kingdom-agent-view-project-max-width'."
  (let ((cwd (rat-kingdom-agent-view-session-cwd session)))
    (when-let* ((name (or (plist-get (rat-kingdom-agent-view-run session)
                                     :repo)
                          (and cwd (rat-kingdom-agent-view-project-name
                                    cwd)))))
      (propertize (rat-kingdom-agent-view--fit
                   name rat-kingdom-agent-view-project-max-width)
                  'face 'rat-kingdom-agent-view-project
                  'help-echo cwd))))

(defun rat-kingdom-agent-view-part-title (session _status)
  "Return SESSION's title.
The title of a rat-kingdom run names the run, as
`rat-kingdom-agent-view--run-title' says.  Other sessions show their
own title, or their buffer's name when they have none."
  (propertize (or (rat-kingdom-agent-view--run-title
                   (rat-kingdom-agent-view-run session))
                  (rat-kingdom-agent-view-session-title session)
                  (buffer-name (rat-kingdom-agent-view-session-buffer session)))
              'face 'rat-kingdom-agent-view-title))

(defun rat-kingdom-agent-view-part-activity (session status)
  "Return the tool call SESSION runs, if STATUS is `working'."
  (when-let* (((eq status 'working))
              (tool (plist-get (rat-kingdom-agent-view-session-last-tool
                                session)
                               :title)))
    (propertize (concat "↳ " tool) 'face 'rat-kingdom-agent-view-activity)))

(defun rat-kingdom-agent-view-part-agent (session _status)
  "Return the name of SESSION's agent."
  (when-let* ((agent (rat-kingdom-agent-view-session-agent session)))
    (propertize agent 'face 'rat-kingdom-agent-view-meta)))

(defun rat-kingdom-agent-view-part-dir (session _status)
  "Return SESSION's directory, shortened to suit the card width.
The card width is `rat-kingdom-agent-view-card-width'."
  (let ((dir (rat-kingdom-agent-view--short-dir
              (rat-kingdom-agent-view-session-cwd session)
              (max 12 (/ rat-kingdom-agent-view-card-width 5)))))
    (unless (string-empty-p dir)
      (propertize dir
                  'face 'rat-kingdom-agent-view-meta
                  'help-echo (rat-kingdom-agent-view-session-cwd session)))))

(defun rat-kingdom-agent-view-part-clock (session _status)
  "Return SESSION's clock, right-aligned in a fixed-width cell."
  (propertize (rat-kingdom-agent-view--clock-cell session)
              'face 'rat-kingdom-agent-view-meta))

(defun rat-kingdom-agent-view-part-role (session _status)
  "Return the role of the rat-kingdom run SESSION is, or nil."
  (when-let* ((role (plist-get (rat-kingdom-agent-view-run session) :role)))
    (propertize (or (alist-get role rat-kingdom-agent-view--role-names)
                    (symbol-name role))
                'face 'rat-kingdom-agent-view-meta)))

(defun rat-kingdom-agent-view-part-story (session _status)
  "Return the id of the story of the worker SESSION is, or nil."
  (let ((run (rat-kingdom-agent-view-run session)))
    (when-let* ((story (plist-get run :story)))
      (propertize story
                  'face 'rat-kingdom-agent-view-meta
                  'help-echo (plist-get run :title)))))

(defun rat-kingdom-agent-view-part-step (session _status)
  "Return the workflow step of the story of the worker SESSION is, or nil."
  (when-let* ((step (plist-get (rat-kingdom-agent-view-run session) :step)))
    (propertize step
                'face 'rat-kingdom-agent-view-meta
                'help-echo "The workflow step the story is in")))

(defun rat-kingdom-agent-view-part-run-state (session status)
  "Return the state of the rat-kingdom run SESSION is, in STATUS, or nil.
The part shows only a state that says more than the status pill, such
as a worker whose agent is ready and whose run is blocked; see
`rat-kingdom-agent-view--run-state-text'."
  (let* ((run (rat-kingdom-agent-view-run session))
         (state (plist-get run :state)))
    (when-let* ((text (rat-kingdom-agent-view--run-state-text state status)))
      (propertize (concat "run " text)
                  'face (if (equal state "blocked")
                            'rat-kingdom-agent-view-run-blocked
                          'rat-kingdom-agent-view-meta)
                  'help-echo (format "The rat-kingdom run %s is %s"
                                     (plist-get run :id) state)))))

(defun rat-kingdom-agent-view--part-string (part session status)
  "Return PART of SESSION's card in STATUS, or nil when it shows nothing."
  (when-let* ((function
               (or (alist-get part rat-kingdom-agent-view-card-parts)
                   (alist-get part rat-kingdom-agent-view--default-card-parts)))
              (string (funcall function session status)))
    (unless (string-empty-p string) string)))

(defun rat-kingdom-agent-view--project-padded-p (format)
  "Return non-nil when FORMAT puts `project' before `title' on the left."
  (memq 'title (cdr (memq 'project (plist-get format :left)))))

(defun rat-kingdom-agent-view--project-width (sessions format)
  "Return the width to pad the `project' part to for SESSIONS in FORMAT.
That is the widest project name shown, or nil when FORMAT does not
put `project' before `title'."
  (when (rat-kingdom-agent-view--project-padded-p format)
    (min rat-kingdom-agent-view-project-max-width
         (apply #'max 0
                (mapcar (lambda (session)
                          (string-width
                           (or (rat-kingdom-agent-view--part-string
                                'project session
                                (rat-kingdom-agent-view-session-status
                                 session))
                               "")))
                        sessions)))))

(defun rat-kingdom-agent-view--render-line (session status width format)
  "Return SESSION's card line in STATUS, WIDTH wide, laid out by FORMAT.
FORMAT is as `rat-kingdom-agent-view-card-header-format' describes."
  (let* ((rat-kingdom-agent-view-card-width width)
         (buffer (rat-kingdom-agent-view-session-buffer session))
         (pad (and rat-kingdom-agent-view--project-column
                   (rat-kingdom-agent-view--project-padded-p format)
                   rat-kingdom-agent-view--project-column))
         (left (delq nil
                     (mapcar (lambda (part)
                               (let ((string (rat-kingdom-agent-view--part-string
                                              part session status)))
                                 ;; A card without a project keeps the column.
                                 (when (and (eq part 'project) pad (null string))
                                   (setq string (make-string pad ?\s)))
                                 (when string (cons part string))))
                             (plist-get format :left))))
         (right (string-join
                 (delq nil (mapcar (lambda (part)
                                     (rat-kingdom-agent-view--part-string
                                      part session status))
                                   (plist-get format :right)))
                 "  "))
         ;; Gaps between left parts: one column after the pill, which has
         ;; its own padding, two elsewhere, and the project column's fill.
         (gaps (cons "" (seq-mapn
                         (lambda (before _)
                           (concat (if (eq (car before) 'status) " " "  ")
                                   (if (and pad (eq (car before) 'project))
                                       (make-string
                                        (max 0 (- pad (string-width
                                                       (cdr before))))
                                        ?\s)
                                     "")))
                         left (cdr left))))
         (fixed (+ (apply #'+ (mapcar #'string-width gaps))
                   (apply #'+ (mapcar
                               (lambda (item)
                                 (if (memq (car item)
                                           rat-kingdom-agent-view--flexible-parts)
                                     0
                                   (string-width (cdr item))))
                               left))
                   (if (string-empty-p right) 0 (1+ (string-width right)))))
         (room (- width fixed)))
    ;; Each flexible part gets what those after it do not need, and at
    ;; least half of what is left when they are long too.
    (let ((flexible (seq-filter
                     (lambda (item)
                       (memq (car item) rat-kingdom-agent-view--flexible-parts))
                     left)))
      (while flexible
        (let* ((item (pop flexible))
               (later (apply #'+ (mapcar (lambda (i) (string-width (cdr i)))
                                         flexible)))
               (fit (rat-kingdom-agent-view--fit
                     (cdr item)
                     (if flexible
                         (min room (max 20 (/ room 2) (- room later)))
                       room))))
          (setcdr item fit)
          (setq room (- room (string-width fit))))))
    (let* ((used (+ (apply #'+ (mapcar #'string-width gaps))
                    (apply #'+ (mapcar (lambda (item) (string-width (cdr item)))
                                       left))))
           ;; Each node is (PART . STRING); a gap's PART is nil.
           (nodes (seq-remove
                   (lambda (node) (string-empty-p (cdr node)))
                   (append
                    (apply #'append
                           (seq-mapn (lambda (gap item)
                                       (list (cons nil gap) item))
                                     gaps left))
                    (unless (string-empty-p right)
                      (list (cons nil (make-string
                                       (max 1 (- width used
                                                 (string-width right)))
                                       ?\s))
                            (cons 'right right))))))
           (nodes (or nodes (list (cons nil " ")))))
      ;; The first part carries the card's buffer, which is how commands
      ;; that act on "the card at point" find it.
      (setcdr (car nodes) (propertize (cdar nodes)
                                      'rat-kingdom-agent-view-buffer buffer))
      (apply #'vui-hstack
             :spacing 0
             (mapcar (lambda (node)
                       (if (eq (car node) 'title)
                           (vui-button (cdr node)
                             :on-click (lambda ()
                                         (rat-kingdom-agent-view--open buffer))
                             :no-decoration t
                             :face (or (get-text-property 0 'face (cdr node))
                                       'rat-kingdom-agent-view-title)
                             :help-echo "mouse-1: open this session"
                             :key (cons 'title buffer))
                         (vui-text (cdr node))))
                     nodes)))))

;;;; Ordering

(defconst rat-kingdom-agent-view--attention-rank
  '((waiting . 0) (failed . 1) (done . 2) (working . 3) (starting . 4)
    (stopped . 5) (ready . 6) (exited . 7))
  "Sort rank of each status under the `attention' order.")

(defun rat-kingdom-agent-view--role-key (session)
  "Return the sort key of SESSION under the `role' order.
The key is (GROUP REPO RANK).  GROUP is 0 for the king, 1 for a
consul or a run in another conversational role, such as a naur
session, 2 for a foreman or a
worker, and 3 for a session that is no rat-kingdom run.  REPO is the
run's repository, so that the runs of one repository come together.
RANK puts a foreman before the workers of its repository."
  (let ((run (rat-kingdom-agent-view-run session)))
    (pcase (plist-get run :role)
      ('king '(0 "" 0))
      ((pred rat-kingdom-consul-role-p) '(1 "" 0))
      ('nil '(3 "" 0))
      (role (list 2 (or (plist-get run :repo) "")
                  (if (eq role 'foreman) 0 1))))))

(defun rat-kingdom-agent-view--role-key< (a b)
  "Return non-nil when the role key A sorts before the role key B."
  (or (< (nth 0 a) (nth 0 b))
      (and (= (nth 0 a) (nth 0 b))
           (or (string< (nth 1 a) (nth 1 b))
               (and (string= (nth 1 a) (nth 1 b))
                    (< (nth 2 a) (nth 2 b)))))))

(defun rat-kingdom-agent-view--ordered-sessions ()
  "Return the sessions in the order `rat-kingdom-agent-view-order' asks for.
Sorting is stable, so cards that sort the same keep creation order."
  (let ((sessions (rat-kingdom-agent-view-store-sessions)))
    (pcase rat-kingdom-agent-view-order
      ('attention
       (seq-sort-by (lambda (s)
                      (alist-get (rat-kingdom-agent-view-session-status s)
                                 rat-kingdom-agent-view--attention-rank))
                    #'< sessions))
      ('role
       (seq-sort-by #'rat-kingdom-agent-view--role-key
                    #'rat-kingdom-agent-view--role-key< sessions))
      (_ sessions))))

;;;; Card actions
;;
;; Each action takes the shell buffer, so buttons and keys share them.

(defun rat-kingdom-agent-view--check-live (buffer)
  "Signal a `user-error' unless BUFFER is live."
  (unless (buffer-live-p buffer)
    (user-error "That session is gone")))

(defun rat-kingdom-agent-view--open (buffer)
  "Show shell BUFFER using `rat-kingdom-agent-view-open-action'."
  (rat-kingdom-agent-view--check-live buffer)
  (when-let* ((session (rat-kingdom-agent-view-store-get buffer)))
    (setf (rat-kingdom-agent-view-session-unseen session) nil))
  (funcall rat-kingdom-agent-view-open-action buffer))

(defun rat-kingdom-agent-view--show-permission (buffer)
  "Open BUFFER at its latest permission prompt."
  (rat-kingdom-agent-view--open buffer)
  (with-current-buffer buffer
    (when (fboundp 'agent-shell-jump-to-latest-permission-button-row)
      (agent-shell-jump-to-latest-permission-button-row))))

(defun rat-kingdom-agent-view--interrupt (buffer)
  "Interrupt the turn running in BUFFER."
  (rat-kingdom-agent-view--check-live buffer)
  (with-current-buffer buffer (agent-shell-interrupt t)))

(defun rat-kingdom-agent-view--kill (buffer)
  "Kill shell BUFFER, or stop the rat-kingdom run that works in it.
A run is stopped through rat-kingdom, as
`rat-kingdom-agent-view--stop-run' says, since killing its buffer
would record the run as exited, a lost worker.  A plain session's
buffer is killed; ask first when `rat-kingdom-agent-view-confirm-kill'
is non-nil."
  (rat-kingdom-agent-view--check-live buffer)
  (if-let* ((run (rat-kingdom-agent-view--read-run buffer)))
      (rat-kingdom-agent-view--stop-run run)
    (when (or (not rat-kingdom-agent-view-confirm-kill)
              (y-or-n-p (format "Kill %s? " (buffer-name buffer))))
      (let ((kill-buffer-query-functions nil))
        (kill-buffer buffer)))))

(defun rat-kingdom-agent-view--restart (buffer)
  "Restart the agent in BUFFER with a fresh conversation.
The king is restarted in place instead, with
`rat-kingdom-king-restart', which keeps its conversation.  Any other
rat-kingdom run is refused: a fresh conversation would lose the
session that rat-kingdom resumes the run from."
  (rat-kingdom-agent-view--check-live buffer)
  (if-let* ((run (rat-kingdom-agent-view--read-run buffer)))
      (if (eq (plist-get run :role) 'king)
          (rat-kingdom-king-restart)
        (user-error "%s is a rat-kingdom run: a restart would start a \
fresh conversation and lose the session rat-kingdom resumes it from"
                    (or (rat-kingdom-agent-view--run-title run)
                        (plist-get run :id))))
    (when (y-or-n-p (format "Restart %s and clear its conversation? "
                            (buffer-name buffer)))
      (with-current-buffer buffer (agent-shell-restart)))))

;;;; Run actions
;;
;; What `k', `S' and `b' do on the card of a rat-kingdom run.  RUN is
;; what `rat-kingdom-buffer-run' returns.

(defun rat-kingdom-agent-view--run-stop-label (run)
  "Return the label of the button that stops RUN, or nil if none does."
  (pcase (plist-get run :role)
    ((or 'rat 'researcher 'foreman) "Stop")
    ((pred rat-kingdom-consul-role-p) "Dismiss")))

(defun rat-kingdom-agent-view--reactions (space)
  "Fire the reactions of SPACE when rat-kingdom is on."
  (when (bound-and-true-p rat-kingdom-mode)
    (rat-kingdom-reaction-run space)))

(defun rat-kingdom-agent-view--stop-run (run)
  "Stop RUN through rat-kingdom, after asking.
A worker is stopped with `rat-kingdom-run-stop', so its run is
stopped, not exited.  A consul, or a run in another conversational
role, is dismissed as `consul_dismiss' does, and a foreman stopped as
`foreman_stop' does.  The king is refused."
  (let ((space (rat-kingdom-space-default))
        (id (plist-get run :id))
        (name (or (plist-get run :name) (plist-get run :id))))
    (pcase (plist-get run :role)
      ((or 'rat 'researcher)
       (when (y-or-n-p (format "Stop the worker %s of the story %s%s? "
                               name (plist-get run :story)
                               (if-let* ((title (plist-get run :title)))
                                   (format " (%s)" title)
                                 "")))
         (rat-kingdom-run-stop space id)
         (rat-kingdom-agent-view--reactions space)
         (message "Stopped the worker %s of the story %s"
                  name (plist-get run :story))))
      ((and (pred rat-kingdom-consul-role-p) role)
       (when (y-or-n-p (format "Dismiss the %s %s? " role name))
         (rat-kingdom-consul-dismiss id)))
      ('foreman
       (let ((epic (or (plist-get (rat-kingdom-run-get space id) :epic)
                       (user-error "The foreman %s has no epic" name))))
         (when (y-or-n-p (format "Stop the foreman %s of the epic %s? "
                                 name epic))
           (let ((answer (rat-kingdom-foreman-stop space epic)))
             (rat-kingdom-agent-view--reactions space)
             (message "%s" answer)))))
      ('king
       (user-error "The king is not killed from here; R restarts it in \
place, and M-x rat-kingdom-king with a prefix starts a new session"))
      (role (user-error "No stop for a rat-kingdom run of the role %s"
                        role)))))

(defun rat-kingdom-agent-view--show-story (buffer)
  "Show the story of the run in BUFFER, as `story_show' does."
  (rat-kingdom-agent-view--check-live buffer)
  (let ((story (plist-get (rat-kingdom-agent-view--read-run buffer) :story)))
    (unless story
      (user-error "This card has no story"))
    (rat-kingdom-board-show-story (rat-kingdom-space-default) story)))

(defun rat-kingdom-agent-view--board (buffer)
  "Open the story board for the repository of the run in BUFFER.
The king's card, which has no repository, opens it for all of them."
  (rat-kingdom-agent-view--check-live buffer)
  (let ((run (rat-kingdom-agent-view--read-run buffer)))
    (unless run
      (user-error "This session is no rat-kingdom run"))
    (rat-kingdom-board (or (plist-get run :repo) 'all))))

(defun rat-kingdom-agent-view--action-face (kind)
  "Return the button face for permission action KIND."
  (cond ((string-prefix-p "allow" (or kind ""))
         'rat-kingdom-agent-view-button-allow)
        ((string-prefix-p "reject" (or kind ""))
         'rat-kingdom-agent-view-button-reject)
        (t 'rat-kingdom-agent-view-button)))

(defun rat-kingdom-agent-view--permission-action (session kind)
  "Return SESSION's oldest pending (PERMISSION . ACTION) of KIND, or nil.
KIND is an ACP permission kind such as \"allow_once\"."
  (seq-some (lambda (permission)
              (when-let* ((action (seq-find (lambda (a)
                                              (equal (map-elt a :kind) kind))
                                            (plist-get permission :actions))))
                (cons permission action)))
            (rat-kingdom-agent-view-session-permissions session)))

(defun rat-kingdom-agent-view--answer (session kinds)
  "Answer SESSION's oldest permission with the first of KINDS it offers."
  (let ((match (seq-some (lambda (kind)
                           (rat-kingdom-agent-view--permission-action
                            session kind))
                         kinds)))
    (unless match
      (user-error (if (rat-kingdom-agent-view-session-permissions session)
                      "No such option for this request"
                    "Nothing is waiting for permission here")))
    (rat-kingdom-agent-view-store-respond
     (rat-kingdom-agent-view-session-buffer session)
     (plist-get (car match) :tool-call-id)
     (map-elt (cdr match) :option-id))))

;;;; Rendering

(defun rat-kingdom-agent-view--button (label action &optional face help)
  "Return a button showing LABEL that calls ACTION when pushed.
FACE defaults to `rat-kingdom-agent-view-button'; HELP is its tooltip."
  (vui-button (format " %s " label)
    :on-click action
    :no-decoration t
    :face (or face 'rat-kingdom-agent-view-button)
    :help-echo help))

(defun rat-kingdom-agent-view--card-map (buffer)
  "Return the keymap active over BUFFER's card."
  (let ((map (make-sparse-keymap))
        (session (lambda () (or (rat-kingdom-agent-view-store-get buffer)
                                (user-error "That session is gone")))))
    (keymap-set map "RET" (lambda () (interactive)
                            (rat-kingdom-agent-view--open buffer)))
    (keymap-set map "o" (lambda () (interactive)
                          (rat-kingdom-agent-view--open buffer)))
    (keymap-set map "a" (lambda () (interactive)
                          (rat-kingdom-agent-view--answer
                           (funcall session) '("allow_once"))))
    (keymap-set map "A" (lambda () (interactive)
                          (rat-kingdom-agent-view--answer
                           (funcall session) '("allow_always"))))
    (keymap-set map "r" (lambda () (interactive)
                          (rat-kingdom-agent-view--answer
                           (funcall session)
                           '("reject_once" "reject_always"))))
    (keymap-set map "s" (lambda () (interactive)
                          (rat-kingdom-agent-view--show-permission buffer)))
    (keymap-set map "i" (lambda () (interactive)
                          (rat-kingdom-agent-view--interrupt buffer)))
    (keymap-set map "k" (lambda () (interactive)
                          (rat-kingdom-agent-view--kill buffer)))
    (keymap-set map "R" (lambda () (interactive)
                          (rat-kingdom-agent-view--restart buffer)))
    (keymap-set map "S" (lambda () (interactive)
                          (rat-kingdom-agent-view--show-story buffer)))
    (keymap-set map "b" (lambda () (interactive)
                          (rat-kingdom-agent-view--board buffer)))
    (keymap-set map "m" (lambda () (interactive)
                          (rat-kingdom-agent-view--check-live buffer)
                          (with-current-buffer buffer
                            (agent-shell-set-session-mode))))
    (keymap-set map "M" (lambda () (interactive)
                          (rat-kingdom-agent-view--check-live buffer)
                          (with-current-buffer buffer
                            (agent-shell-set-session-model))))
    (keymap-set map "t" (lambda () (interactive)
                          (rat-kingdom-agent-view--check-live buffer)
                          (with-current-buffer buffer
                            (agent-shell-view-traffic))))
    map))

(defun rat-kingdom-agent-view--render-header-line (session status width)
  "Return the first line of SESSION's card, in STATUS, WIDTH wide.
`rat-kingdom-agent-view-card-header-format' lays it out."
  (rat-kingdom-agent-view--render-line
   session status width rat-kingdom-agent-view-card-header-format))

(defun rat-kingdom-agent-view--render-meta-line (session width)
  "Return SESSION's details line, at most WIDTH wide."
  (let ((parts (delq nil (list (rat-kingdom-agent-view-session-model session)
                               (rat-kingdom-agent-view-session-mode session)
                               (rat-kingdom-agent-view--usage-text
                                (rat-kingdom-agent-view-session-usage
                                 session))))))
    (vui-text (rat-kingdom-agent-view--fit
               (string-join (seq-remove #'string-empty-p parts) " · ")
               width)
      :face 'rat-kingdom-agent-view-meta)))

(defun rat-kingdom-agent-view--render-activity (session status width)
  "Return what SESSION in STATUS is doing or why it stopped, or nil.
The line is cut to WIDTH columns."
  (let ((tool (rat-kingdom-agent-view-session-last-tool session)))
    (pcase status
      ('working
       (vui-text (rat-kingdom-agent-view--fit
                  (if tool
                      (format "↳ %s" (plist-get tool :title))
                    "↳ thinking…")
                  width)
         :face 'rat-kingdom-agent-view-activity))
      ('failed
       (vui-text (rat-kingdom-agent-view--fit
                  (format "✗ %s" (rat-kingdom-agent-view-session-error session))
                  width)
         :face 'rat-kingdom-agent-view-status-failed))
      ('stopped
       (vui-text (format "■ stopped: %s"
                         (string-replace
                          "_" " "
                          (rat-kingdom-agent-view-session-stop-reason session)))
         :face 'rat-kingdom-agent-view-meta)))))

(defun rat-kingdom-agent-view--render-permission (session permission width)
  "Return the block for SESSION's pending PERMISSION, WIDTH wide."
  (let* ((buffer (rat-kingdom-agent-view-session-buffer session))
         (bar (propertize "▌ " 'face 'rat-kingdom-agent-view-status-waiting))
         (kind (plist-get permission :kind))
         (heading (rat-kingdom-agent-view--fit
                   (concat (if kind (format "%s: " kind) "")
                           (or (plist-get permission :title) "Tool call"))
                   (- width 4))))
    (vui-vstack
     (vui-hstack :spacing 0
                 (vui-text bar)
                 (vui-text (concat "⚠ " heading)
                   :face 'rat-kingdom-agent-view-status-waiting))
     (vui-hstack
      :spacing 0
      (vui-text bar)
      (apply #'vui-hstack
             :spacing 1
             (append
              (mapcar (lambda (action)
                        (let ((tool-call-id (plist-get permission :tool-call-id))
                              (option-id (map-elt action :option-id)))
                          (rat-kingdom-agent-view--button
                           (map-elt action :option)
                           (lambda ()
                             (rat-kingdom-agent-view-store-respond
                              buffer tool-call-id option-id))
                           (rat-kingdom-agent-view--action-face
                            (map-elt action :kind)))))
                      (plist-get permission :actions))
              (list (rat-kingdom-agent-view--button
                     "Show"
                     (lambda ()
                       (rat-kingdom-agent-view--show-permission buffer))
                     nil "Open the shell at this request"))))))))

(defun rat-kingdom-agent-view--render-actions (session status)
  "Return the action buttons for SESSION in STATUS.
The card of a rat-kingdom run shows only what is safe for a run: the
king restarts in place and is not killed, another run has no Restart,
Stop or Dismiss takes the place of Kill, and Story and Board show the
run's story and its repository's story board."
  (let* ((buffer (rat-kingdom-agent-view-session-buffer session))
         (run (rat-kingdom-agent-view-run session))
         (role (plist-get run :role))
         (stop (rat-kingdom-agent-view--run-stop-label run)))
    (apply #'vui-hstack
           :spacing 1
           (delq nil
                 (list
                  (rat-kingdom-agent-view--button
                   "Open" (lambda () (rat-kingdom-agent-view--open buffer)))
                  (when (memq status '(working waiting))
                    (rat-kingdom-agent-view--button
                     "Interrupt"
                     (lambda () (rat-kingdom-agent-view--interrupt buffer))))
                  (when (and (memq status '(exited failed stopped ready done))
                             (or (null run) (eq role 'king)))
                    (rat-kingdom-agent-view--button
                     "Restart"
                     (lambda () (rat-kingdom-agent-view--restart buffer))
                     nil (and run "Restart the king's session in place")))
                  (when (plist-get run :story)
                    (rat-kingdom-agent-view--button
                     "Story"
                     (lambda () (rat-kingdom-agent-view--show-story buffer))
                     nil "Show the story, as story_show does"))
                  (when run
                    (rat-kingdom-agent-view--button
                     "Board"
                     (lambda () (rat-kingdom-agent-view--board buffer))
                     nil "Open the story board of the repository"))
                  (cond
                   ((null run)
                    (rat-kingdom-agent-view--button
                     "Kill" (lambda () (rat-kingdom-agent-view--kill buffer))))
                   (stop
                    (rat-kingdom-agent-view--button
                     stop
                     (lambda () (rat-kingdom-agent-view--kill buffer))
                     nil "Stop the run through rat-kingdom"))))))))

(defun rat-kingdom-agent-view--render-card (session width)
  "Return the card for SESSION, WIDTH wide."
  (let* ((buffer (rat-kingdom-agent-view-session-buffer session))
         (status (rat-kingdom-agent-view-session-status session))
         (inner (- width rat-kingdom-agent-view--pill-width 1)))
    (vui-region
     :keymap (rat-kingdom-agent-view--card-map buffer)
     :key buffer
     (vui-vstack
      :indent 1
      (rat-kingdom-agent-view--render-header-line session status width)
      (vui-vstack
       :indent (1+ rat-kingdom-agent-view--pill-width)
       (rat-kingdom-agent-view--render-meta-line session inner)
       (rat-kingdom-agent-view--render-activity session status inner)
       (mapcar (lambda (permission)
                 (rat-kingdom-agent-view--render-permission
                  session permission inner))
               (rat-kingdom-agent-view-session-permissions session))
       (rat-kingdom-agent-view--render-actions session status))))))

(defun rat-kingdom-agent-view--render-compact-line (session status width)
  "Return SESSION's one-line card in STATUS, WIDTH wide.
`rat-kingdom-agent-view-card-compact-format' lays it out."
  (rat-kingdom-agent-view--render-line
   session status width rat-kingdom-agent-view-card-compact-format))

(defun rat-kingdom-agent-view--render-compact-card (session width)
  "Return SESSION's compact card, WIDTH wide.
The card is one line unless SESSION is waiting on a permission or failed."
  (let* ((buffer (rat-kingdom-agent-view-session-buffer session))
         (status (rat-kingdom-agent-view-session-status session))
         (inner (- width rat-kingdom-agent-view--pill-width 1)))
    (vui-region
     :keymap (rat-kingdom-agent-view--card-map buffer)
     :key buffer
     (vui-vstack
      :indent 1
      (rat-kingdom-agent-view--render-compact-line session status width)
      (vui-vstack
       :indent (1+ rat-kingdom-agent-view--pill-width)
       (when (eq status 'failed)
         (rat-kingdom-agent-view--render-activity session status inner))
       (mapcar (lambda (permission)
                 (rat-kingdom-agent-view--render-permission
                  session permission inner))
               (rat-kingdom-agent-view-session-permissions session)))))))

(defun rat-kingdom-agent-view--full-height (sessions)
  "Return roughly how many lines full cards for SESSIONS take."
  (+ 6 (seq-reduce (lambda (lines s)
                     (+ lines 4 (* 2 (length
                                      (rat-kingdom-agent-view-session-permissions
                                       s)))))
                   sessions 0)))

(defun rat-kingdom-agent-view--compact-p (sessions)
  "Return non-nil when SESSIONS should be drawn as compact cards."
  (pcase rat-kingdom-agent-view-compact
    ('auto (let ((window (get-buffer-window (current-buffer) t)))
             (and window (> (rat-kingdom-agent-view--full-height sessions)
                            (window-body-height window)))))
    (value value)))

(defun rat-kingdom-agent-view--render-empty ()
  "Return the view shown when no sessions exist."
  (vui-vstack
   :indent 1
   (vui-text "No agent sessions yet." :face 'rat-kingdom-agent-view-meta)
   (vui-newline)
   (rat-kingdom-agent-view--button
    "+ New agent"
    (lambda () (call-interactively #'rat-kingdom-agent-view-new)))))

(defun rat-kingdom-agent-view--render-root ()
  "Return the whole dashboard."
  (let* ((rat-kingdom-agent-view--runs (make-hash-table :test #'eq))
         (width (rat-kingdom-agent-view--width))
         (sessions (rat-kingdom-agent-view--ordered-sessions))
         (compact (rat-kingdom-agent-view--compact-p sessions))
         (rat-kingdom-agent-view--project-column
          (rat-kingdom-agent-view--project-width
           sessions (if compact
                        rat-kingdom-agent-view-card-compact-format
                      rat-kingdom-agent-view-card-header-format)))
         (rule (propertize (make-string (+ 1 width) ?─)
                           'face 'rat-kingdom-agent-view-rule)))
    (vui-vstack
     (cond ((null sessions) (rat-kingdom-agent-view--render-empty))
           (compact
            (apply #'vui-vstack
                   (mapcar (lambda (session)
                             (rat-kingdom-agent-view--render-compact-card
                              session width))
                           sessions)))
           (t
            (apply #'vui-vstack
                   :spacing 1
                   (mapcar (lambda (session)
                             (rat-kingdom-agent-view--render-card
                              session width))
                           sessions))))
     ;; The key hints cost three lines a compact view cannot spare; ? has them.
     (unless compact
       (vui-vstack
        (vui-newline)
        (vui-text rule)
        (vui-text (rat-kingdom-agent-view--fit
                   (concat " " (substitute-command-keys
                                "\\<rat-kingdom-agent-view-mode-map>\
RET open · a/r allow/reject · i interrupt · \
\\[rat-kingdom-agent-view-next-attention] next waiting · \
\\[rat-kingdom-agent-view-new] new · \
\\[rat-kingdom-agent-view-toggle-compact] compact · \
\\[rat-kingdom-agent-view-help] help"))
                   (1+ width))
          :face 'rat-kingdom-agent-view-meta))))))

(defun rat-kingdom-agent-view--ticking-p ()
  "Return non-nil when some card shows a clock that runs."
  (seq-some (lambda (s) (memq (rat-kingdom-agent-view-session-status s)
                              '(working waiting starting)))
            (rat-kingdom-agent-view-store-sessions)))

(vui-defcomponent rat-kingdom-agent-view-dashboard ()
  "The agent view."
  :state ((tick 0))
  :render
  (progn
    (vui-use-effect ()
      (let* ((bump (vui-with-async-context (vui-set-state :tick #'1+)))
             (listener (lambda (_buffer) (funcall bump)))
             (beats 0)
             ;; Running clocks and the spinner change every second; ages
             ;; ("12m ago") only need a refresh now and then.
             (timer (run-with-timer
                     1 1 (lambda ()
                           (when (or (rat-kingdom-agent-view--ticking-p)
                                     (zerop (% (cl-incf beats) 30)))
                             (funcall bump)))))
             ;; A change to a run or its story redraws at most every
             ;; `rat-kingdom-agent-view-run-interval' seconds.
             (run-timer nil)
             (run-last 0)
             (run-bump (lambda ()
                         (setq run-timer nil
                               run-last (float-time))
                         (funcall bump)))
             (space-listener
              (lambda (_space op subject)
                (when (and (not run-timer)
                           (rat-kingdom-agent-view--run-change-p op subject))
                  (setq run-timer
                        (run-at-time
                         (max 0 (- (+ run-last
                                      rat-kingdom-agent-view-run-interval)
                                   (float-time)))
                         nil run-bump))))))
        (add-hook 'rat-kingdom-agent-view-store-change-functions listener)
        (add-hook 'rat-kingdom-space-change-functions space-listener)
        (lambda ()
          (cancel-timer timer)
          (when (timerp run-timer)
            (cancel-timer run-timer))
          (remove-hook 'rat-kingdom-agent-view-store-change-functions
                       listener)
          (remove-hook 'rat-kingdom-space-change-functions
                       space-listener))))
    (ignore tick)
    (rat-kingdom-agent-view--render-root)))

;;;; Commands

(defun rat-kingdom-agent-view--buffer-at-point ()
  "Return the shell buffer of the card at point, or nil."
  (let ((pos (point)))
    (or (get-text-property pos 'rat-kingdom-agent-view-buffer)
        (when-let* ((start (previous-single-property-change
                            (min (1+ pos) (point-max))
                            'rat-kingdom-agent-view-buffer)))
          (get-text-property (max (point-min) (1- start))
                             'rat-kingdom-agent-view-buffer)))))

(defun rat-kingdom-agent-view--card-starts ()
  "Return the buffer positions where cards begin, in order."
  (let ((pos (point-min)) starts)
    (while (setq pos (next-single-property-change
                      pos 'rat-kingdom-agent-view-buffer))
      (when (get-text-property pos 'rat-kingdom-agent-view-buffer)
        (push pos starts)))
    (nreverse starts)))

(defun rat-kingdom-agent-view-next (&optional n)
  "Move to the start of the Nth next card."
  (interactive "p")
  (let* ((n (or n 1))
         (starts (rat-kingdom-agent-view--card-starts))
         (targets (if (> n 0)
                      (seq-filter (lambda (p) (> p (point))) starts)
                    (reverse (seq-filter (lambda (p) (< p (point))) starts))))
         (target (nth (1- (abs n)) targets)))
    (if target
        (progn (goto-char target)
               (when-let* ((title (next-single-property-change
                                   target 'rat-kingdom-agent-view-buffer)))
                 (goto-char (1+ title))))
      (message "No more cards"))))

(defun rat-kingdom-agent-view-previous (&optional n)
  "Move to the start of the Nth previous card."
  (interactive "p")
  (rat-kingdom-agent-view-next (- (or n 1))))

(defun rat-kingdom-agent-view-next-attention ()
  "Move to the next card that is waiting on you, wrapping around."
  (interactive)
  (let* ((starts (rat-kingdom-agent-view--card-starts))
         (waiting (seq-filter
                   (lambda (pos)
                     (when-let* ((session (rat-kingdom-agent-view-store-get
                                           (get-text-property
                                            pos 'rat-kingdom-agent-view-buffer))))
                       (rat-kingdom-agent-view-session-needs-attention-p
                        session)))
                   starts))
         (target (or (seq-find (lambda (p) (> p (point))) waiting)
                     (car waiting))))
    (if target
        (goto-char (1+ (or (next-single-property-change
                            target 'rat-kingdom-agent-view-buffer)
                           target)))
      (message "Nothing needs you"))))

(defun rat-kingdom-agent-view--new-directory-default ()
  "Return the directory to offer when starting a new session.
That is the directory of the session at point, if any, else
`default-directory'."
  (let ((buffer (rat-kingdom-agent-view--buffer-at-point)))
    (file-name-as-directory
     (if (buffer-live-p buffer)
         (buffer-local-value 'default-directory buffer)
       default-directory))))

;;;###autoload
(defun rat-kingdom-agent-view-new (directory)
  "Start a new agent-shell session in DIRECTORY.
Interactively, prompt for it, offering the directory of the session
at point.

The agent works in DIRECTORY itself.  Left alone, agent-shell would
widen it to the enclosing project root, which for a directory under a
home that holds a project marker (say a Makefile) is the home
directory."
  (interactive
   ;; Read from the minibuffer even when a mouse click on the button
   ;; brought us here, which would otherwise open the system dialog.
   (let ((use-file-dialog nil))
     (list (read-directory-name
            "Start agent in: "
            (rat-kingdom-agent-view--new-directory-default) nil t))))
  ;; Run through its autoload, this command may come before agent-shell
  ;; is loaded, and `agent-shell-buffers' has no autoload.
  (unless (fboundp 'agent-shell-buffers)
    (require 'agent-shell))
  (let* ((directory (file-name-as-directory (expand-file-name directory)))
         (cwd (lambda () directory))
         (existing (agent-shell-buffers))
         (default-directory directory)
         (agent-shell-cwd-function cwd))
    (agent-shell-new-shell)
    ;; The session itself is created later, from the new shell buffer,
    ;; so the directory has to stay with that buffer.
    (dolist (buffer (agent-shell-buffers))
      (unless (memq buffer existing)
        (with-current-buffer buffer
          (setq-local agent-shell-cwd-function cwd))))))

(defun rat-kingdom-agent-view-refresh ()
  "Re-read every session from its shell."
  (interactive)
  (rat-kingdom-agent-view-store-refresh))

(defun rat-kingdom-agent-view-toggle-compact ()
  "Switch this dashboard between compact and full cards.
The choice holds for this buffer; `rat-kingdom-agent-view-compact'
sets the default."
  (interactive)
  (setq-local rat-kingdom-agent-view-compact
              (not (rat-kingdom-agent-view--compact-p
                    (rat-kingdom-agent-view-store-sessions))))
  (when-let* ((root (vui-get-instance (current-buffer))))
    (vui-rerender root))
  (message "rat-kingdom-agent-view: %s cards"
           (if rat-kingdom-agent-view-compact "compact" "full")))

(defun rat-kingdom-agent-view-help ()
  "Describe the dashboard's keys."
  (interactive)
  (describe-function 'rat-kingdom-agent-view-mode))

(defvar-keymap rat-kingdom-agent-view-mode-map
  :doc "Keymap for `rat-kingdom-agent-view-mode'.
Cards add their own keys on top."
  "n" #'rat-kingdom-agent-view-next
  "p" #'rat-kingdom-agent-view-previous
  "N" #'rat-kingdom-agent-view-next-attention
  "c" #'rat-kingdom-agent-view-new
  "g" #'rat-kingdom-agent-view-refresh
  "v" #'rat-kingdom-agent-view-toggle-compact
  "q" #'quit-window
  "?" #'rat-kingdom-agent-view-help)

(define-derived-mode rat-kingdom-agent-view-mode vui-mode "Agent-View"
  "Dashboard of agent-shell sessions.

Each card is one session.  With point on a card:

  RET, o   open the session
  a        allow the pending tool call once
  A        always allow it
  r        reject it
  s        show the request in the shell
  i        interrupt the running turn
  k        kill the session
  R        restart with a fresh conversation
  S        show the story of a rat-kingdom worker
  b        open the story board of a rat-kingdom run's repository
  m, M     set session mode, model
  t        view ACP traffic

On the card of a rat-kingdom run, k and R go through rat-kingdom.
k stops a worker with `rat-kingdom-run-stop' or a foreman as
`rat-kingdom-foreman-stop' does, dismisses a consul as
`rat-kingdom-consul-dismiss' does, and refuses the king.  R restarts
the king in place with `rat-kingdom-king-restart', and refuses any
other run, whose session rat-kingdom resumes.

Anywhere:

\\{rat-kingdom-agent-view-mode-map}"
  :group 'rat-kingdom-agent-view
  (setq-local truncate-lines t)
  (setq-local cursor-in-non-selected-windows nil))

;;;###autoload
(defun rat-kingdom-agent-view ()
  "Show the dashboard of agent-shell sessions."
  (interactive)
  (require 'agent-shell)
  (unless rat-kingdom-agent-view-tracking-mode
    (rat-kingdom-agent-view-tracking-mode 1))
  (let ((buffer (get-buffer-create rat-kingdom-agent-view-buffer-name)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'rat-kingdom-agent-view-mode)
        (rat-kingdom-agent-view-mode)))
    ;; Show the buffer before the first render so cards are laid out to
    ;; the window they will actually appear in.
    (let ((window (display-buffer
                   buffer rat-kingdom-agent-view-display-buffer-action)))
      (when window (select-window window)))
    (with-current-buffer buffer
      (if-let* ((root (vui-get-instance buffer)))
          (vui-rerender root)
        (vui-render (vui-component 'rat-kingdom-agent-view-dashboard) buffer)
        (vui-rerender-on-resize buffer)))
    buffer))

(provide 'rat-kingdom-agent-view)
;;; rat-kingdom-agent-view.el ends here
