# Workers that started without the rat-kingdom tools

Story S-10a8, 2026-12-01. This is the record of the cause, the
measurements and the changes.

## What happened

On 2026-12-01, 11 workers of the `void` repository started with no
rat-kingdom tools. Each one did its work and committed it. None could call
`finish`, `inbox` or `note_fact`, so each run stayed `working` until a
person moved the story. The engine showed nothing wrong.

In each session, Claude Code recorded `failedMcpServers` for the three
servers that Emacs serves: `rat-kingdom`, `emacs` and `a2ui`. The servers
that Emacs does not serve connected. The error was `ECONNRESET` (3
sessions), "connection timed out after 30000ms" (6) or `REQUEST_TIMEOUT`
(2). In a twelfth session (S-8770, 04:38Z) `emacs` and `a2ui` timed out
and `rat-kingdom` connected, so the three do not always fail together.

## The cause

Emacs has one thread. It answers the tool endpoint only when that thread
returns to the event loop. On that day Emacs often did not return to the
event loop for tens of seconds. An agent connects to its servers one time,
when its session starts, and Claude Code does not try a failed server
again. So a session that started in such a period had no tools for all of
its life.

The answer itself is cheap. The handler takes 5 microseconds for
`initialize` and 40 microseconds for a worker's `tools/list` (228
microseconds for the king's 39 tools). The time an agent waits is the time
until Emacs reads the request.

Three properties of Emacs changed a slow answer into a failure:

1. Claude Code stops after 30 seconds. A request that Emacs does not read
   in that time is a `CONNECT_TIMEOUT`.
2. Emacs gave the listening socket a backlog of five connections. A sixth
   connection that arrives while five wait is reset at once. That is the
   `ECONNRESET`. It needs no long wait, only six connections at one
   moment, for example three sessions that start together.
3. In one pass of its event loop Emacs accepts one connection of a server,
   and it reads the request in a later pass. Before each pass it runs
   every timer that is due. So an Emacs that always has work due answers
   slowly, even if no single piece of work is long.

## What was measured

### In the logs of the incident

The times are from the `ops` table of the space and from the session
transcripts.

- The log has 152 worker starts from 2026-11-30 22:00Z. For the 141 that
  had tools, the time from the start of the agent to its first prompt had
  a median of 3.2 seconds, and 38.6 seconds at most. For the 11 that had
  no tools it was between 13 and 137 seconds, with a median of 55 seconds.
- 85 tool calls that were alone in their message (`verdict` and
  `note_fact`) show how long Emacs took to act on a trivial call. The
  median was 0.8 seconds. 13 calls waited more than 10 seconds, 4 more
  than 20 seconds, and the longest 57 seconds.
- The start path held Emacs. To make a worktree and write the brief took
  between 0.2 and 4.1 seconds for each worker. From the record of a run
  to the start of its agent took 0.2 to 0.4 seconds for most workers, and
  between 4 and 10 seconds for 6 of the 11 failures.
- Three stories started together at 11:31:39Z, after a merge freed three
  tasks of an epic. Emacs made three worktrees and started three agents
  one after the other, with two more stories behind them. That took 16
  seconds with no return to the event loop for longer than a moment. Two
  of the three sessions got `ECONNRESET` and the third a timeout.
- The other failures that were examined (07:27Z, 10:48Z, 13:43Z and
  15:28Z) each came within a minute of a merge, or of a check that started
  or ended. Those steps run Git in Emacs and wait for it.

### In a separate Emacs

A batch Emacs 31.1 served the endpoint. A synchronous `sleep` held its
thread, as a Git command does. A client sent `initialize`.

| Emacs | Callers | Before | After |
|---|---|---|---|
| free | 1 | 0.02 s | 0.01 s |
| held 5 s | 1 | 4.6 s | 4.6 s |
| held 5 s | 12 at one moment | 5 answered after 4.6 s, 7 reset at once | 12 answered after 4.6 s |
| held 5 s | 40 at one moment | 5 answered, 35 failed | 40 answered after 4.6 s |
| held 5 s | 100 at one moment | not measured | 100 answered after 4.6 s |
| held 33 s | 3, which stop after 30 s | 3 timeouts | 3 timeouts |
| work always due, 3 s for each piece | 1 handshake of 3 requests | 17.3 s | 8.2 s |

The row before the last is the failure that no change to the endpoint can
prevent. For that one the engine must see the failure and recover.

With work always due in pieces of 2 seconds, six callers that connected
at one moment were answered after 1.2, 3.2, 5.2, 7.2, 9.2 and 11.3
seconds. Emacs accepts one connection of a server in each pass. That is
still so.

### What was not found

The logs do not say what held Emacs in the periods with no engine
activity. One `verdict` call waited 57 seconds with no write to the space
before it. These are the candidates, with what is known:

- Garbage collection. That Emacs had run for 13 days. It had collected
  59,931 times for 20,212 seconds in all, a mean of 0.34 seconds for each.
  On a quiet machine one collection took 0.13 seconds.
- The machine. Checks of `void` run `go test -race`, and several ran at
  one time with the workers' own tests. Swap was 8.1 of 9.2 GB in use. A
  loaded machine makes each Git command and each agent start longer; that
  agrees with the agent starts that took 4 to 10 seconds.
- Large agent buffers. The king's buffer was 3.3 MB.

A probe of the same Emacs, one request each second for 28 minutes with
five agents at work and no check running, never waited more than 0.17
seconds. So the long waits need the load of the incident. To find the
part of each candidate, sample Emacs during a wait: see the last section.

## What changed

1. The engine sees the failure. The endpoint notes, for each run, that the
   agent was given its URL and that it listed or called its tools. A
   worker whose agent has listed nothing 180 seconds after its start
   (`rat-kingdom-run-connect-timeout`) has no tools. The watchdog looks
   once a minute.
2. The engine recovers. The worker is stopped and a new one starts in the
   same worktree. Its brief says what happened and names the commits that
   are on the branch. The replacement is not one of the story's attempts.
   After one replacement (`rat-kingdom-story-tool-retries`) a story whose
   next worker has no tools stops at its failure place. `status` shows it
   as stopped with the reason, and the king gets the news.
3. The backlog of the listening socket is 128 (`rat-kingdom-mcp-backlog`).
   A connection to a busy Emacs now waits. It is not reset.
4. The endpoint reads a request in the pass that accepts its connection.
5. Workers start with an interval of 10 seconds
   (`rat-kingdom-story-start-interval`). A story that would start sooner
   waits in the queue for a free worker, and a timer serves the queue.

Why the engine reads the endpoint and not the transcript, and does not
ask the worker for a first tool call: the endpoint is where the failure
is. A request with the run's token either arrived or did not. That is
true for every agent kind, it needs nothing from the model, and it is
known three minutes after the start. `failedMcpServers` is a field of
Claude Code's transcript only. A first tool call that the prompt makes
mandatory shows the same thing later, and only if the model obeys.

What stays as it was: the `emacs` and `a2ui` servers are other packages
and keep their backlog of five. A worker needs only the rat-kingdom
tools. The longer backlog applies from the next start of the endpoint,
that is, of Emacs. Git still runs synchronously in the start, check and
merge steps.

## How to check the next time

- The run of a worker without tools: `story_show` says "Workers replaced
  because they started without the rat-kingdom tools", and a stopped
  story has the reason.
- The session: the first lines of
  `~/.claude/projects/<slug of the worktree>/<session>.jsonl` have an
  `attachment` with `failedMcpServers`.
- What holds Emacs: run `emacsclient --eval '(list gcs-done gc-elapsed)'`
  each second and note the time each call takes. A call that waits is a
  period in which Emacs did not read its sockets, and the change of
  `gc-elapsed` across it is the part of garbage collection. During a
  wait, `sample <pid of Emacs> 5` shows where the thread is.

## Appendix: the reproduction

Two files reproduce the table above. They are here and not in the
repository as files, because Eldev takes every `.el` file of the project
as part of the package.

Save the first as `busy-emacs.el` and the second as `callers.py`, outside
the repository. From the repository, start both at the same moment:

    emacs -Q --batch -L . -l /tmp/busy-emacs.el hold 5 /tmp/url &
    python3 /tmp/callers.py /tmp/url many 12

    emacs -Q --batch -L . -l /tmp/busy-emacs.el chain 3 /tmp/url &
    python3 /tmp/callers.py /tmp/url handshake

`hold SECONDS`: Emacs serves for one second, then a synchronous
subprocess holds it for SECONDS, as a Git command does, then it serves
again. `chain SECONDS`: Emacs always has work due. A timer holds it for
SECONDS and sets itself again at once, for 22 seconds. Emacs returns to
its event loop between two pieces of work, but never for long.

```elisp
;;; busy-emacs.el --- Serve the endpoint from a busy Emacs -*- lexical-binding: t; -*-

(require 'rat-kingdom-mcp)

(defvar busy-emacs-seconds 0
  "How long one piece of work holds Emacs.")

(defvar busy-emacs-end 0
  "When the chain of work ends.")

(defun busy-emacs-hold ()
  "Hold Emacs for `busy-emacs-seconds', as a synchronous subprocess does."
  (call-process "sleep" nil nil nil (number-to-string busy-emacs-seconds)))

(defun busy-emacs-chain ()
  "Hold Emacs, then set this work to run again at once."
  (busy-emacs-hold)
  (when (< (float-time) busy-emacs-end)
    (run-at-time 0 nil #'busy-emacs-chain)))

(defun busy-emacs-serve (seconds)
  "Serve the endpoint for SECONDS."
  (let ((end (+ (float-time) seconds)))
    (while (< (float-time) end)
      (accept-process-output nil 0.05))))

(pcase-let ((`(,mode ,seconds ,file) command-line-args-left))
  (setq command-line-args-left nil
        busy-emacs-seconds (string-to-number seconds))
  (rat-kingdom-mcp-define-tool "inbox" :description "Read messages."
                               :roles '(rat) :args nil
                               :function (lambda (_context _arguments)
                                           "No messages."))
  (with-temp-file file
    (insert (rat-kingdom-mcp-url (rat-kingdom-mcp-grant "S-test.1" 'rat))))
  (pcase mode
    ("hold"
     (busy-emacs-serve 1)
     (busy-emacs-hold)
     (busy-emacs-serve 3))
    ("chain"
     (setq busy-emacs-end (+ (float-time) 22))
     (run-at-time 1 nil #'busy-emacs-chain)
     (busy-emacs-serve 26))
    (_ (error "The first argument is hold or chain"))))
```

`many N`: N callers send `initialize` at one moment. `handshake`: one
caller sends `initialize`, then `notifications/initialized`, then
`tools/list`. Each request uses a new connection. The callers start 1.4
seconds after the program starts, so that Emacs is busy when they connect.

```python
import collections
import json
import sys
import threading
import time
import urllib.request


def post(url, message, timeout):
    request = urllib.request.Request(
        url,
        data=json.dumps(message).encode(),
        headers={"Content-Type": "application/json",
                 "Accept": "application/json, text/event-stream"})
    with urllib.request.urlopen(request, timeout=timeout) as response:
        response.read()


def many(url, count, timeout):
    results = [None] * count
    message = {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}}

    def call(index):
        start = time.time()
        try:
            post(url, message, timeout)
            results[index] = ("answered", time.time() - start)
        except Exception as error:
            reason = str(getattr(error, "reason", error))
            results[index] = (reason, time.time() - start)

    threads = [threading.Thread(target=call, args=(i,)) for i in range(count)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    print(dict(collections.Counter(result[0] for result in results)))
    print("answered after:",
          " ".join("%.1f" % result[1] for result in sorted(results, key=lambda r: r[1])
                   if result[0] == "answered"), "s")


def handshake(url):
    start = time.time()
    for name, message in (
            ("initialize", {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}}),
            ("initialized", {"jsonrpc": "2.0", "method": "notifications/initialized"}),
            ("tools/list", {"jsonrpc": "2.0", "id": 2, "method": "tools/list"})):
        post(url, message, 60)
        print("%s answered %.2f s after the start" % (name, time.time() - start))


if __name__ == "__main__":
    time.sleep(1.4)
    with open(sys.argv[1]) as file:
        endpoint = file.read().strip()
    if sys.argv[2] == "many":
        many(endpoint, int(sys.argv[3]), float(sys.argv[4]) if len(sys.argv) > 4 else 30)
    else:
        handshake(endpoint)
```
