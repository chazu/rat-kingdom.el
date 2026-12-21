;;; rat-kingdom-agent-view-store.el --- Event-fed store of agent-shell sessions -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chaz Straney

;; Author: Chaz Straney <chaz.straney@gmail.com>
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is not part of GNU Emacs.

;;; Commentary:

;; The model behind the agent view.  It tracks every `agent-shell'
;; buffer and keeps one `rat-kingdom-agent-view-session' record per
;; buffer.
;;
;; The code came from deathless 8cfd921.
;;
;; agent-shell already pushes everything a view needs as events (see
;; `agent-shell-subscribe-to'): a prompt was submitted, a tool call
;; changed, a permission is wanted, the turn is over, the shell is gone.
;; The store subscribes to each shell, treats every event as a signal to
;; read that shell's state again, and keeps the few facts the shell
;; itself forgets: when the turn started, the last tool call, the last
;; error, and whether a finished turn has been seen yet.
;;
;; Consumers listen on `rat-kingdom-agent-view-store-change-functions'.
;; Nothing here polls, and nothing here knows about the UI.  Nothing is
;; kept on disk: after a restart of Emacs the store is built again from
;; the live shells.
;;
;; The store reads agent-shell's internal state only through the
;; helpers of rat-kingdom-agent-shell.el (DESIGN.md, section 8.4).

;;; Code:

(require 'cl-lib)
(require 'map)
(require 'seq)
(require 'subr-x)
(require 'rat-kingdom-agent-shell)

(defvar agent-shell-mode-hook)
(declare-function agent-shell-subscribe-to "agent-shell")
(declare-function agent-shell-unsubscribe "agent-shell")
(declare-function agent-shell-buffers "agent-shell")

(defgroup rat-kingdom-agent-view nil
  "A view of every agent-shell session."
  :group 'rat-kingdom
  :prefix "rat-kingdom-agent-view-")

;;;; Session record

(cl-defstruct (rat-kingdom-agent-view-session
               (:constructor rat-kingdom-agent-view-session--create)
               (:copier nil))
  "What the agent view knows about one agent shell."
  (buffer nil :documentation "The `agent-shell' buffer.")
  (created nil :documentation "When the store started tracking it.")
  (agent nil :documentation "Agent display name, e.g. \"Claude\".")
  (title nil :documentation "Session title, or the first prompt.")
  (model nil :documentation "Current model display name.")
  (mode nil :documentation "Current session mode display name.")
  (cwd nil :documentation "Working directory, abbreviated.")
  (usage nil :documentation "agent-shell usage alist.")
  (alive t :documentation "Non-nil while the shell and agent processes run.")
  (ready nil :documentation "Non-nil once the ACP session is up.")
  (permissions nil :documentation "Pending permission plists, oldest first.")
  (turn-start nil :documentation "`float-time' the running turn began.")
  (finished-at nil :documentation "`float-time' the last turn ended.")
  (stop-reason nil :documentation "ACP stop reason of the last turn.")
  (last-tool nil :documentation
             "Plist (:title :kind :status) of the last tool call.")
  (error nil :documentation "Message of the last error in this turn.")
  (unseen nil :documentation "Non-nil when a turn ended while out of view.")
  (subscription nil :documentation "agent-shell subscription token."))

(defun rat-kingdom-agent-view-session-status (session)
  "Return the status of SESSION as a symbol.

One of `exited', `waiting' (a permission request waits), `working',
`starting', `failed' (the last turn hit an error), `stopped' (the
last turn ended for a reason other than finishing), `done' (a turn
finished out of view and has not been looked at) or `ready'."
  (let ((reason (rat-kingdom-agent-view-session-stop-reason session)))
    (cond
     ((not (rat-kingdom-agent-view-session-alive session)) 'exited)
     ((rat-kingdom-agent-view-session-permissions session) 'waiting)
     ((rat-kingdom-agent-view-session-turn-start session) 'working)
     ((not (rat-kingdom-agent-view-session-ready session)) 'starting)
     ((rat-kingdom-agent-view-session-error session) 'failed)
     ((and reason (not (equal reason "end_turn"))) 'stopped)
     ((rat-kingdom-agent-view-session-unseen session) 'done)
     (t 'ready))))

(defun rat-kingdom-agent-view-session-needs-attention-p (session)
  "Return non-nil when SESSION is waiting on the user."
  (memq (rat-kingdom-agent-view-session-status session)
        '(waiting done failed)))

;;;; Store

(defvar rat-kingdom-agent-view--sessions (make-hash-table :test #'eq)
  "Map of shell buffer to its `rat-kingdom-agent-view-session'.")

(defvar rat-kingdom-agent-view--counter 0
  "Tie-breaker that keeps creation order stable within one `float-time'.")

(defvar rat-kingdom-agent-view-store-change-functions nil
  "Abnormal hook run after a session changes.
Each function is called with the shell buffer that changed, or nil
when the set of sessions changed as a whole.")

(defun rat-kingdom-agent-view-store-sessions ()
  "Return the tracked sessions, oldest first."
  (sort (hash-table-values rat-kingdom-agent-view--sessions)
        (lambda (a b)
          (< (car (rat-kingdom-agent-view-session-created a))
             (car (rat-kingdom-agent-view-session-created b))))))

(defun rat-kingdom-agent-view-store-get (buffer)
  "Return the session tracked for BUFFER, or nil."
  (gethash buffer rat-kingdom-agent-view--sessions))

(defun rat-kingdom-agent-view--notify (buffer)
  "Tell listeners that BUFFER's session changed."
  (run-hook-with-args 'rat-kingdom-agent-view-store-change-functions buffer))

;;;; Reading agent-shell state
;;
;; agent-shell keeps its state in a buffer-local alist.  Every read of
;; it goes through this section and `rat-kingdom-agent-shell-state', so
;; a change upstream breaks one place.

(defun rat-kingdom-agent-view--state (buffer)
  "Return BUFFER's agent-shell state alist, or nil."
  (rat-kingdom-agent-shell-state buffer))

(defun rat-kingdom-agent-view--live-process-p (proc)
  "Return non-nil when PROC is a process that is still running."
  (and (processp proc) (process-live-p proc)))

(defun rat-kingdom-agent-view--alive-p (buffer state)
  "Return non-nil when BUFFER's shell and agent processes both run.
STATE is BUFFER's agent-shell state.  A shell whose agent has not
been started yet counts as alive."
  (and (buffer-live-p buffer)
       (rat-kingdom-agent-view--live-process-p (get-buffer-process buffer))
       (let ((client (map-elt state :client)))
         (or (null client)
             (rat-kingdom-agent-view--live-process-p
              (map-elt client :process))))))

(defun rat-kingdom-agent-view--model-name (state)
  "Return the display name of STATE's current model, or nil."
  (when-let* ((id (map-nested-elt state '(:session :model-id))))
    (or (seq-some (lambda (model)
                    (and (equal (map-elt model :model-id) id)
                         (map-elt model :name)))
                  (map-nested-elt state '(:session :models)))
        id)))

(defun rat-kingdom-agent-view--mode-name (state)
  "Return the display name of STATE's current session mode, or nil."
  (when-let* ((id (map-nested-elt state '(:session :mode-id))))
    (or (rat-kingdom-agent-shell-session-mode-name
         id (map-nested-elt state '(:session :modes)))
        id)))

(defun rat-kingdom-agent-view--permissions (state)
  "Return STATE's pending permission requests as plists, oldest first.
Each plist has :tool-call-id, :request-id, :title, :kind and
:actions, the agent-shell permission actions (alists with
:option, :kind and :option-id)."
  (let (result)
    (map-do (lambda (tool-call-id tool-call)
              (when-let* ((request-id
                           (map-elt tool-call :permission-request-id)))
                (push (list :tool-call-id tool-call-id
                            :request-id request-id
                            :title (map-elt tool-call :title)
                            :kind (map-elt tool-call :kind)
                            :actions (map-elt tool-call :permission-actions))
                      result)))
            (map-elt state :tool-calls))
    ;; `push' reversed the tool calls, which agent-shell keeps newest first.
    result))

(defun rat-kingdom-agent-view--agent-name (state)
  "Return the agent display name recorded in STATE."
  (or (map-nested-elt state '(:agent-config :mode-line-name))
      (map-nested-elt state '(:agent-config :buffer-name))
      "Agent"))

(defun rat-kingdom-agent-view--busy-p (buffer)
  "Return non-nil when shell-maker reports BUFFER as busy."
  (rat-kingdom-agent-shell-in-turn-p buffer))

(defun rat-kingdom-agent-view--sync (session)
  "Refresh SESSION from its buffer's agent-shell state."
  (let* ((buffer (rat-kingdom-agent-view-session-buffer session))
         (state (rat-kingdom-agent-view--state buffer)))
    (if (not state)
        (setf (rat-kingdom-agent-view-session-alive session) nil
              (rat-kingdom-agent-view-session-permissions session) nil
              (rat-kingdom-agent-view-session-turn-start session) nil)
      (setf (rat-kingdom-agent-view-session-agent session)
            (rat-kingdom-agent-view--agent-name state)
            (rat-kingdom-agent-view-session-title session)
            (map-nested-elt state '(:session :title))
            (rat-kingdom-agent-view-session-model session)
            (rat-kingdom-agent-view--model-name state)
            (rat-kingdom-agent-view-session-mode session)
            (rat-kingdom-agent-view--mode-name state)
            (rat-kingdom-agent-view-session-cwd session)
            (abbreviate-file-name
             (directory-file-name
              (buffer-local-value 'default-directory buffer)))
            (rat-kingdom-agent-view-session-usage session)
            (map-elt state :usage)
            (rat-kingdom-agent-view-session-alive session)
            (rat-kingdom-agent-view--alive-p buffer state)
            (rat-kingdom-agent-view-session-ready session)
            (and (map-elt state :initialized)
                 (map-nested-elt state '(:session :id))
                 t)
            (rat-kingdom-agent-view-session-permissions session)
            (rat-kingdom-agent-view--permissions state))
      (unless (rat-kingdom-agent-view-session-alive session)
        (setf (rat-kingdom-agent-view-session-turn-start session) nil
              (rat-kingdom-agent-view-session-permissions session) nil)))
    session))

;;;; Events

(defun rat-kingdom-agent-view--apply-event (session event)
  "Fold agent-shell EVENT into SESSION.
Return non-nil when SESSION may have changed."
  (let ((data (map-elt event :data))
        (now (float-time)))
    (pcase (map-elt event :event)
      ;; Streamed text arrives once per chunk; nothing shown depends on it.
      ('agent-message-chunk nil)
      ('input-submitted
       (setf (rat-kingdom-agent-view-session-turn-start session) now
             (rat-kingdom-agent-view-session-stop-reason session) nil
             (rat-kingdom-agent-view-session-error session) nil
             (rat-kingdom-agent-view-session-last-tool session) nil
             (rat-kingdom-agent-view-session-unseen session) nil)
       t)
      ('tool-call-update
       (let ((tool-call (map-elt data :tool-call)))
         (when (map-elt tool-call :title)
           (setf (rat-kingdom-agent-view-session-last-tool session)
                 (list :title (map-elt tool-call :title)
                       :kind (map-elt tool-call :kind)
                       :status (map-elt tool-call :status)))))
       t)
      ('turn-complete
       (setf (rat-kingdom-agent-view-session-turn-start session) nil
             (rat-kingdom-agent-view-session-finished-at session) now
             (rat-kingdom-agent-view-session-stop-reason session)
             (map-elt data :stop-reason)
             (rat-kingdom-agent-view-session-unseen session)
             (not (get-buffer-window
                   (rat-kingdom-agent-view-session-buffer session) 'visible)))
       t)
      ('error
       (setf (rat-kingdom-agent-view-session-error session)
             (or (map-elt data :message) "Request failed"))
       t)
      (_ t))))

(defun rat-kingdom-agent-view--on-event (buffer event)
  "Handle agent-shell EVENT emitted by shell BUFFER."
  (condition-case-unless-debug err
      (if (eq (map-elt event :event) 'clean-up)
          (rat-kingdom-agent-view-store-untrack buffer)
        (when-let* ((session (rat-kingdom-agent-view-store-get buffer)))
          (when (rat-kingdom-agent-view--apply-event session event)
            (rat-kingdom-agent-view--sync session)
            (rat-kingdom-agent-view--notify buffer))))
    (error (message "rat-kingdom-agent-view: %s"
                    (error-message-string err)))))

;;;; Tracking

(defun rat-kingdom-agent-view-store-track (&optional buffer)
  "Start tracking agent-shell BUFFER (default: the current buffer).
Return its session.  Tracking a buffer twice is harmless."
  (let ((buffer (or buffer (current-buffer))))
    (or (rat-kingdom-agent-view-store-get buffer)
        (when (rat-kingdom-agent-view--state buffer)
          (let ((session (rat-kingdom-agent-view-session--create
                          :buffer buffer
                          :created (cons (float-time)
                                         (cl-incf
                                          rat-kingdom-agent-view--counter)))))
            (rat-kingdom-agent-view--sync session)
            ;; Joining a shell mid-turn: the real start time is lost.
            (when (rat-kingdom-agent-view--busy-p buffer)
              (setf (rat-kingdom-agent-view-session-turn-start session)
                    (float-time)))
            (setf (rat-kingdom-agent-view-session-subscription session)
                  (agent-shell-subscribe-to
                   :shell-buffer buffer
                   :on-event (lambda (event)
                               (rat-kingdom-agent-view--on-event
                                buffer event))))
            (with-current-buffer buffer
              (add-hook 'kill-buffer-hook #'rat-kingdom-agent-view--on-kill
                        nil t))
            (puthash buffer session rat-kingdom-agent-view--sessions)
            (rat-kingdom-agent-view--notify nil)
            session)))))

(defun rat-kingdom-agent-view-store-untrack (buffer)
  "Stop tracking BUFFER and forget its session."
  (when-let* ((session (rat-kingdom-agent-view-store-get buffer)))
    (remhash buffer rat-kingdom-agent-view--sessions)
    (when (and (buffer-live-p buffer)
               (rat-kingdom-agent-view-session-subscription session))
      (with-current-buffer buffer
        (ignore-errors
          (agent-shell-unsubscribe
           :subscription (rat-kingdom-agent-view-session-subscription
                          session)))
        (remove-hook 'kill-buffer-hook #'rat-kingdom-agent-view--on-kill t)))
    (rat-kingdom-agent-view--notify nil)))

(defun rat-kingdom-agent-view--on-kill ()
  "Forget the session of the buffer being killed."
  (rat-kingdom-agent-view-store-untrack (current-buffer)))

(defun rat-kingdom-agent-view-store-scan ()
  "Track every existing agent-shell buffer and drop dead entries."
  (dolist (buffer (hash-table-keys rat-kingdom-agent-view--sessions))
    (unless (buffer-live-p buffer)
      (remhash buffer rat-kingdom-agent-view--sessions)))
  (when (fboundp 'agent-shell-buffers)
    (mapc #'rat-kingdom-agent-view-store-track (agent-shell-buffers))))

(defun rat-kingdom-agent-view-store-refresh ()
  "Re-read every tracked session from its shell and notify listeners."
  (rat-kingdom-agent-view-store-scan)
  (maphash (lambda (_buffer session) (rat-kingdom-agent-view--sync session))
           rat-kingdom-agent-view--sessions)
  (rat-kingdom-agent-view--notify nil))

(defun rat-kingdom-agent-view--on-window-change (_frame)
  "Mark sessions whose buffer is now on screen as seen."
  (maphash (lambda (buffer session)
             (when (and (rat-kingdom-agent-view-session-unseen session)
                        (get-buffer-window buffer 'visible))
               (setf (rat-kingdom-agent-view-session-unseen session) nil)
               (rat-kingdom-agent-view--notify buffer)))
           rat-kingdom-agent-view--sessions))

;;;###autoload
(define-minor-mode rat-kingdom-agent-view-tracking-mode
  "Track agent-shell sessions for the agent view.
While on, every new agent-shell buffer is tracked as it starts."
  :global t
  :group 'rat-kingdom-agent-view
  (if rat-kingdom-agent-view-tracking-mode
      (progn
        (add-hook 'agent-shell-mode-hook #'rat-kingdom-agent-view-store-track)
        (add-hook 'window-buffer-change-functions
                  #'rat-kingdom-agent-view--on-window-change)
        (rat-kingdom-agent-view-store-scan))
    (remove-hook 'agent-shell-mode-hook #'rat-kingdom-agent-view-store-track)
    (remove-hook 'window-buffer-change-functions
                 #'rat-kingdom-agent-view--on-window-change)
    (mapc #'rat-kingdom-agent-view-store-untrack
          (hash-table-keys rat-kingdom-agent-view--sessions))))

;;;; Actions on a shell

(defun rat-kingdom-agent-view-store-respond (buffer tool-call-id option-id)
  "Answer BUFFER's permission request TOOL-CALL-ID with OPTION-ID."
  (let* ((state (or (rat-kingdom-agent-view--state buffer)
                    (user-error "Shell is gone")))
         (request-id (map-nested-elt state (list :tool-calls tool-call-id
                                                 :permission-request-id))))
    (unless request-id
      (user-error "That permission request is no longer pending"))
    (rat-kingdom-agent-shell-send-permission-response
     buffer request-id tool-call-id option-id)))

(provide 'rat-kingdom-agent-view-store)
;;; rat-kingdom-agent-view-store.el ends here
