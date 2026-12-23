# rat-kingdom

Swarm orchestration for coding agents, inside Emacs. A king you talk to,
workers in their own Git worktrees, and a tuplespace they coordinate
through. See [DESIGN.md](DESIGN.md).

**Status:** early, and usable for one story at a time or a few in
parallel. You talk to a king; it starts stories; each story follows a
workflow from a worker through a check and a review to a merge into an
integration branch; work cut off by an Emacs restart is recovered. Tasks
come from a br (Rust Beads) workspace in each repository, and the king can
plan an epic there as tasks with dependencies and, once you agree, run it:
the engine starts each task's story as the task becomes ready. With
a2ui installed you review, edit and approve the king's epic plan in a
surface in Emacs. Workflows can be composed from mixins and aspects,
and a research workflow writes docs that later workers are told of. The
path through real agents has been run once for a worker and not yet for
the king.

## Using it

You need [agent-shell](https://github.com/xenodium/agent-shell) set up for
Claude Code, and `br`, the Rust Beads issue tracker, on `exec-path` (or
named by `rat-kingdom-task-br-program`). For Codex workers you also need
agent-shell's Codex support set up:
[codex-acp](https://github.com/agentclientprotocol/codex-acp) installed
and `agent-shell-openai-authentication` set.

rat-kingdom requires [naur.el](https://github.com/chazu/naur.el) 0.2.0 or
later, and loads it. naur.el is on no package archive, so install it from
GitHub before rat-kingdom. With the load path:

```elisp
(add-to-list 'load-path "/path/to/naur.el")
(add-to-list 'load-path "/path/to/rat-kingdom.el")
(require 'rat-kingdom)
```

With straight.el, register the recipe of naur.el first. straight.el
cannot find naur.el on MELPA:

```elisp
(straight-use-package '(naur :host github :repo "chazu/naur.el"))
(straight-use-package '(rat-kingdom :host github :repo "chazu/rat-kingdom.el"))
```

With use-package and straight.el:

```elisp
(use-package naur
  :straight (:host github :repo "chazu/naur.el"))

(use-package rat-kingdom
  :straight (:host github :repo "chazu/rat-kingdom.el")
  :after naur)
```

`M-x rat-kingdom-king` starts the king, a Claude Code session you talk to,
or shows it if it is running. Tell it which repository to work in and what
you want done. It registers the repository, writes stories, hands each to
a worker and reviews what comes back. It hears from the engine when a
story is merged, stops or wants a review, but only between its turns and
never while you have something half typed.

What happens to a story:

1. A worker, another Claude Code session or a Codex one, starts in the
   background in a worktree under `~/.emacs.d/rat-kingdom/worktrees/`, on a branch
   `rats/S-xxxx` cut from the repository's target branch, `rk/integration`.
2. When the worker reports that it is done, its commit is merged in a
   scratch worktree and the repository's check, if it has one, runs there.
3. In the `story` workflow the king then reviews the diff. In `story-lite`
   there is no review.
4. The target branch is moved to the merge. If it moved meanwhile, the
   story is checked again first.

A failed check, a merge conflict or a review that asks for changes sends
the story back to a new worker in the same worktree, with the reason. A
story that cannot go on is parked at `blocked` with a reason until the
king or you move it.

At most three workers run at once (`rat-kingdom-story-max-workers`; nil
for no limit). A story started beyond that waits "for a free worker" and
gets one, oldest first, as soon as another worker finishes, blocks, ends or
is stopped. Waiting does not count as one of its workers.

Workers do not all start at the same moment. After one starts, the next
waits ten seconds in the same queue (`rat-kingdom-story-start-interval`;
nil for no interval). A new agent connects to the tool endpoint in Emacs
in the seconds after it starts, and Emacs cannot answer while it starts
another worker.

An agent connects to the tool endpoint one time, when its session starts.
If Emacs does not answer then, the worker has no rat-kingdom tools: it can
work and commit, but it cannot call `finish`. The engine sees this, because
the endpoint notes which agents listed their tools. A worker whose agent
has not listed its tools three minutes after it started
(`rat-kingdom-run-connect-timeout`) is stopped, and a new worker starts in
the same worktree. The new worker is told what happened and which commits
are already on the branch. If the new worker has no tools either
(`rat-kingdom-story-tool-retries`, one replacement by default), the story
stops at `blocked` with the reason, and the king is told.
[docs/mcp-connect-failures.md](docs/mcp-connect-failures.md) has the cause
and the measurements.

If a worktree needs something before the code builds or its tests run,
such as installed dependencies, give the repository a setup command: tell
the king "add ~/src/app with check `npm test` and setup `npm ci`", or
answer the setup prompt of `M-x rat-kingdom-add-repo`. It runs, without a
shell, in each new worktree before its worker starts, and in the scratch
worktree before the check. A setup that fails stops the story with its
output.

Finished work lands on the target branch only. Your checkout is not
touched and nothing is pushed. Merge or discard that branch yourself.

A story may be given a target of its own instead (`story_start` with
`target`): an existing local branch that is not checked out anywhere. Its
worktree is cut from that branch and its work merged into it. This is
rarely needed by hand; the stories of an epic with a feature branch get
it (below).

### Tasks

br is required: every registered repository has a br workspace, the
`.beads` directory of your own checkout, and that is where rat-kingdom
reads its ready tasks, claims them for stories and closes them when the
work is merged. br is never run in a worker's worktree.

Registering a repository whose checkout has no `.beads` runs
`br init --prefix PREFIX` there and checks that br kept the prefix. The
prefix is the repository's name unless you give another: `task_prefix` to
the king's `repo_add`, or the prefix prompt of `M-x rat-kingdom-add-repo`.
The new workspace is kept out of Git: `/.beads/` is added, once, to
`info/exclude` in the repository's common Git directory (shared by its
linked worktrees), never to `.gitignore`, so `git status` does not change.
Set `rat-kingdom-task-br-untracked` to nil if you would sooner track
`.beads` yourself. A `.beads` that is already there, tracked or not, is
left exactly as it is.

`.rk`, which holds a repository's own configuration, and `.a2ui`, where
a2ui saves UIs, are kept out of Git the same way. The `:track`
configuration key says which of `.rk`, `.beads` and `.a2ui` to keep in
Git instead: ask the king to `config_set` it at the global or repo layer,
`:track (:a2ui t)` to commit saved UIs, say. `config_show` shows each
sub-key. Nothing is ever committed or removed from Git's index for you.

If br is not installed, refuses the prefix or keeps a different one,
registration fails with br's message and nothing is registered; whatever
br had made is removed. Turning on `rat-kingdom-mode` and `M-x
rat-kingdom-tasks-refresh` make the workspace of every registered
repository that lacks one. One that fails is reported as a warning and in
the king's `status`, and the others carry on.

### Planning an epic

Ask the king to plan a piece of work as an epic. It proposes the stories
and the dependencies between them, and waits for you to agree: in the
plan surface if you have a2ui (next section), otherwise in conversation.
Once you agree in conversation it calls `epic_create`, which takes the
repository, the epic's title, a description of its goal and how it will
be judged as a whole, and the stories as a JSON array. Each story has a `key` of its own in the plan
(`a`, `parser`), a `title` and a `description`, and may have `depends_on`
(keys of other stories), `agent`, `workflow` and `priority`.

The whole plan is checked before anything is written: every key unique,
every title and description given, every `depends_on` naming a key in
the plan, no cycle, every agent and workflow known, priorities from 0 to
4. Any problem creates nothing, and every problem is named. Then br gets
the epic (`--type epic`), each story as a task of it (`--parent`),
created after the tasks it depends on, and the dependencies
(`br dep add TASK DEPENDS-ON`). The king is shown the epic's id, a table
of each story's key, task, title, dependencies, agent and workflow, and
which tasks are ready now. If br fails partway, the answer says exactly
which ids were created and which dependencies recorded. br has no clean
delete, only tombstones, so nothing is removed; delete them with
`br delete` if you do not want them.

`task_create` adds one task the same way: a title and description,
and optionally a priority, a type (task, bug, feature or chore), an epic
as `parent`, the ids it `depends_on`, an `agent` and a `workflow`. The
parent and the tasks depended on must already exist.

Neither tool starts anything. A task becomes available when the tasks it
depends on are closed, as their stories are merged, and `status` lists it
under Available tasks with its epic and agent. Work starts when the epic
is run (next section), or when the king starts a story for one task with
`story_start` and its `task`. The task's agent and workflow are kept as
the br labels `rk-agent:NAME` and `rk-workflow:NAME`, and a story started
for the task uses them unless it is given others. An epic itself is never
available.

### Reviewing an epic plan

If [a2ui](https://github.com/chazu/a2ui.el) is installed, the king
proposes an epic with `epic_propose` instead, which takes the same
arguments as `epic_create` and checks the plan the same way. The plan
opens in an a2ui surface titled "Epic plan: TITLE", shown in your main
window area as a2ui shows surfaces (`a2ui-vui-display-action`), never in
the window you are in and without moving the cursor. The king's turn
ends at once; it is told what you decide.

The surface shows the repository, the epic's title and description, and
its stories in waves: wave 1 the stories that depend on nothing, each
later wave those whose dependencies are all in earlier ones. For each
story there is an include box, ticked; its key; its title and
description, which you can edit (`RET` on the description edits it in a
buffer of its own, `C-c C-c` to keep it); what it depends on; and
pickers for its agent and its workflow, which sets its review mode
(`story` is reviewed by the king, `story-lite` is not), with the king's
choices selected. Below them:

- **Start right away**, off unless you tick it, and **Max parallel**,
  empty for no limit.
- **Feature branch: land the epic as one unit**, off unless you tick
  it. It applies when the epic is started: its stories merge into a
  branch of its own, `rk/epic/ID`, which lands on the target after one
  check and the king's `epic_verdict` (see **Feature branch** in
  [Epics](#epics)). With Start right away also ticked, the epic is started
  with its branch; without it, the king is told you want one, so that it
  passes `feature_branch` to `epic_start` when it starts the epic.
- **Approve and create** keeps the stories ticked, with your edits,
  checks the plan again and creates the epic and its tasks, as
  `epic_create` does. If a story you kept depends on one you left out,
  or anything else is wrong, nothing is created and the surface says
  why. With Start right away ticked the epic is then run, as
  `epic_start` does, with a feature branch if you ticked that too; that
  counts as your approval, so the king does not ask again. The surface
  shows the epic's id and its tasks, and the king is told the same,
  including whether the epic has a feature branch.
- **Send back with notes** sends the plan back to the king with what you
  wrote, and nothing is created. The king revises it and proposes it
  again in a fresh surface.
- **Cancel** closes the surface, as does deleting it with `C-c C-k`, and
  the king is told you dismissed it.

Nothing is created or started until you press Approve. a2ui is optional:
rat-kingdom loads it only when a plan is shown. Without it,
`epic_propose` answers the king that the surface is unavailable, and the
plan is agreed in conversation and made with `epic_create`. A plan whose
surface is open when Emacs stops is lost, and the king is not told; ask
it to propose the plan again.

### The story board

`M-x rat-kingdom-board` shows the story board, a Kanban board of the
stories in the pipeline, in the selected window in place of its buffer
(or ask the king to show it: its tool `board_show` opens it for you).
Each column is a phase, the same for every workflow: Queued, Working,
Checking, Review, Merging, Done (ended in the last
`rat-kingdom-board-done-hours`, 24 by default) and Stopped (parked, or
cancelled in that time). A card shows the story's id, its worker's name,
its repository, epic, title and agent, and how long it has been there,
in a warning or error tone when it waits for review, is stopped, stuck
or running long. Its buttons open the worker's buffer, show the story
and its diff as `story_show` and `story_diff` do, and cancel it after
asking; verdicts stay the king's. A picker keeps the board to one
repository, and a check box hides Done and Stopped. `C-u M-x
rat-kingdom-board` asks for a repository, with completion, and opens the
board with the picker set to it (a blank answer shows all), and the
king's `board_show` does the same with its `repo` argument. A name that
is not registered is an error that lists the registered names. Opened
without a repository, a board that is already open keeps the
repository its picker is set to, and one that is not open shows all;
`board_show` with `all` true shows all of them in either case. The
king's answer says which repositories the board shows. The board updates
itself as stories move, at most twice a second, and is built afresh from
the space each time it is opened. `q` buries it and `g` draws it again.
The columns share the width of the window the board is shown in, each
at most `rat-kingdom-board-column-width` (32) characters wide, and stand
side by side when each has at least `rat-kingdom-board-min-column-width`
(18); in a narrower window each column is a section with its count. The
board is laid out again when its window changes width. Columns with no
cards are left out, and named on one line with their count of 0, unless
`rat-kingdom-board-hide-empty-columns` is nil. `rat-kingdom-board-phases` says which
column each kind of step, or a place or step by name, belongs in. The
board needs a2ui.

### The issue inspector

`M-x rat-kingdom-issue` shows all of one tracker issue. It asks for a
repository and an issue, with completion over the issues that are not
closed. The inspector takes the place of the buffer in the selected
window. The king can also show you an issue: ask it, or let it show one
while you talk about it. Its tool `issue_show` takes a `repo` and an
`id`, and changes nothing.

The first line has the issue's id, priority, type, status and age. It
also has the time since the last update, the parent epic, the labels and
the assignee. A second line has the fields that br keeps for some issues
only. These are the creator, the owner, the close date and reason, and
the deferred and due dates. The full title follows. Then come sections that
fold with `RET` or `TAB` on their headings:

- Description: the full Markdown.
- Acceptance: a checklist made from the `- [ ]` and `- [x]` lines of the
  description and of the acceptance criteria. Its heading counts the
  items done. The acceptance criteria follow in full. The inspector
  leaves this section out if the issue has neither.
- Design and Notes, if the issue has them.
- Dependencies: one line for each issue that blocks this one, each issue
  that this one blocks, and each child of an epic. A line has the other
  issue's id, status and title. The id is a button that shows that issue
  in the inspector. The inspector leaves the section out if there are
  none.
- Stories: each story that the engine ran for the issue. A row has the
  story's id, its workers, its workflow and its place or outcome. It
  also has the number of times the story went back to a worker, and the
  merge commit. The verdicts and their notes follow.
- Comments: the author, time and full text of each comment, oldest
  first. The inspector leaves the section out if there are none.

All sections start unfolded. A section that you fold stays folded until
you close the inspector, also for the next issue that you open. The
buttons are **Open parent epic**, **Refresh** and **Close**. No button
starts a story or changes the tracker. `q` buries the inspector, and `g`
draws it again. The inspector also draws itself again when one of the
issue's stories changes or a story starts for the issue. It does this at
most every `rat-kingdom-issue-interval` seconds (0.5). Nothing watches
the tracker's files. If you change the issue with `br`, press `g` or
Refresh to see it. The inspector needs a2ui.

### The epic ledger

`M-x rat-kingdom-ledger` shows every open epic of the registered
repositories, one line for each. With a prefix argument, it asks for one
repository. The ledger takes the place of the buffer in the selected
window. The king can also show it to you: ask it how the epics stand.
Its tool `ledger_show` takes an optional `repo`, changes nothing, and
answers with a one-line summary such as "5 open epics, 1 held".

A row is made to fit in `rat-kingdom-ledger-width` columns (100). It has:

- the epic's id, and its repository and title, cut to fit;
- a bar of the tasks closed, and the counts of the tasks closed, in
  progress, ready and blocked (`C/P/R/B`);
- the engine's state: not started, running (with the number of stories
  in progress), paused, landing, or held with the held task named. `+F`
  says that the epic has a foreman;
- the next ready task, the epic's age and the time since its last change;
- a sparkline of the tasks closed on each of the last 14 days, if br
  gives their close times.

The epics that need attention come first: those with a held task, then
those with blocked tasks and nothing ready or in progress. The running
epics follow, and then the others. Each group is sorted by priority.

Select a row with the box before it to expand it. Its tasks then show
under the table, with their id, priority, status, title and story in
progress. `RET` on the id of an epic or of a task shows it in the issue
inspector. The inspector's **Open parent epic** shows the ledger again,
with that epic expanded. A picker limits the ledger to one repository,
and a check box adds the epics closed in the last 7 days. Press
**Apply** after you change them. Above the rows, a bar and a sparkline
sum up all the epics shown.

No button starts, pauses or retries an epic. Ask the king for that. `q`
buries the ledger, and `g` draws it again. The ledger also draws itself
again when the engine changes an epic or one of its stories. It does
this at most every `rat-kingdom-ledger-interval` seconds (1), and each
time it reads the trackers again. If you change an epic with `br`, press
`g` to see it. The ledger needs a2ui.

### The agent view

`M-x rat-kingdom-agent-view` shows a live view of every agent-shell
session in Emacs: the king, the rats, and the shells you started
yourself. Each session is a card.

```
  ◆ NEEDS YOU  api  Refactor auth middleware                  Claude        0s
               Opus 5.5 · ctx 45.2k/200.0k (23%) · $0.42
               ▌ ⚠ edit: Edit src/auth/middleware.ts
               ▌  Allow   Always Allow   Reject   Show
                Open   Interrupt   Kill

  ◑ WORKING    foo  Fix flaky integration test in CI           Claude     1m03s
               Opus 5.5 · ctx 45.2k/200.0k (23%) · $0.42
               ↳ Run npm test -- --grep flaky
                Open   Interrupt   Kill
```

A card shows:

- the session's status;
- the project it works in;
- what it does now, which is its latest tool call;
- buttons for what you can do about it.

When a session asks for permission, the card shows the request with its
options as buttons. You can answer it without opening the shell.

#### Run cards

A session that rat-kingdom runs is a run: the king, a worker, a foreman,
a consul or a naur session. Its card says which run it is:

- The title names the run: `King`, `S-3a9c · Pip-3a9c: Fix the parser`
  for a worker, `Foreman Whiskers-T-1: Faster builds`,
  `Consul Scamper-5c1e: The release plan`, or for a naur session
  `Naur Name: topic`, `Naur survey Name: topic` or
  `Naur explore Name: topic`.
- The project is the run's repository.
- The right side shows the workflow step of a worker's story, such as
  `implement`.
- The right side also shows the run's state when it says more than the
  status pill. For example, `run blocked` shows on a worker whose agent is
  READY but whose run called the `block` tool. A run that called `finish`
  shows `run finished`.

The view reads these facts from `rat-kingdom-buffer-run` each time it
draws a card. The store keeps only what agent-shell says. The view follows
the changes to runs, stories and epics in the space. When a run or its
story changes, the view draws the cards again, at most every
`rat-kingdom-agent-view-run-interval` seconds (0.5). No agent-shell event
is needed. The cards of other sessions do not change.

The cards update from agent-shell's own events, so a card changes when its
agent does. Nothing polls. A timer draws the view again once a second, only
to keep the clocks running.

#### Order

`rat-kingdom-agent-view-order` sets the order of the cards:

| Value       | Order                                                     |
|-------------|-----------------------------------------------------------|
| `stable`    | creation order, so a card never moves (the default)       |
| `attention` | sessions that wait on you first, then working sessions    |
| `role`      | the king, consuls and naur sessions, then each repository's foremen and workers, then other sessions |

Under `role`, the repositories come in alphabetical order, and a
repository's foremen come before its workers and researchers. Cards in one
group keep creation order. The view reads each role from
`rat-kingdom-buffer-run`.

```elisp
(setopt rat-kingdom-agent-view-order 'role)
```

#### Render time

rk's MCP endpoint runs on the one Emacs thread, so a slow redraw delays
every agent. The view redraws all its cards each second while a clock
runs. These are the times of one redraw on Emacs 32.0.50 on an Apple M3,
the average of 50, in milliseconds. Every session works on a tool call, so
every clock runs. A "plain" session is one that rat-kingdom does not run. An
"rk" session is a run, and the view reads its run from the space.

| Cards | Kind  | Compact, compiled | Full, compiled | Compact, interpreted | Full, interpreted |
|------:|-------|------------------:|---------------:|---------------------:|------------------:|
| 1     | plain | 0.09              | 0.15           | 0.19                 | 0.25              |
| 1     | rk    | 0.11              | 0.17           | 0.21                 | 0.27              |
| 10    | plain | 0.65              | 0.84           | 1.93                 | 2.13              |
| 10    | rk    | 0.83              | 1.04           | 2.23                 | 2.50              |
| 30    | plain | 1.87              | 3.11           | 5.57                 | 6.22              |
| 30    | rk    | 2.92              | 3.54           | 6.72                 | 7.46              |

With 30 run cards, a burst of 100 changes to a run in the space costs the
listener 0.03 ms in all (0.06 ms interpreted). The listener checks a change
only until it has a redraw waiting, and that check takes 0.004 ms with 30
cards (0.02 ms interpreted). The 100 updates took 12.9 ms with the view
open and 12.2 ms without it. The burst caused two or three redraws, because
the view draws for changes to runs at most every
`rat-kingdom-agent-view-run-interval` seconds.

A redraw of 30 cards takes far less than 20 ms, so the clock timer is not
throttled. To measure again:

```sh
RAT_KINGDOM_BENCH=1 eldev --loading=byte-compiled test rat-kingdom-agent-view-bench
```

Leave out `--loading=byte-compiled` to time the interpreted code. The
benchmark is in `test/rat-kingdom-agent-view-bench.el`. `eldev test` skips
it when `RAT_KINGDOM_BENCH` is not set.

The view is in `rat-kingdom-agent-view.el`, and the store of sessions that
it draws from is in `rat-kingdom-agent-view-store.el`. Loading rat-kingdom
does not load them. `rat-kingdom-agent-view`, `rat-kingdom-agent-view-new`
and `rat-kingdom-agent-view-tracking-mode` are autoloaded. To give the view
a key:

```elisp
(keymap-global-set "C-c a d" #'rat-kingdom-agent-view)
```

#### Tracking

The view shows only the sessions that the store tracks.
`M-x rat-kingdom-agent-view` turns on `rat-kingdom-agent-view-tracking-mode`,
which tracks every agent-shell buffer that exists and every one that starts
from then on. To track sessions from the start of Emacs, before you first
open the view, turn the mode on in your init file:

```elisp
(rat-kingdom-agent-view-tracking-mode 1)
```

The store keeps nothing on disk. After a restart of Emacs it is built
again from the live shells.

#### Keys

| Key        | On a card                          |
|------------|------------------------------------|
| `RET`, `o` | open the session                   |
| `a`        | allow the pending tool call once   |
| `A`        | always allow it                    |
| `r`        | reject it                          |
| `s`        | show the request in the shell      |
| `i`        | interrupt the running turn         |
| `k`        | kill the session                   |
| `R`        | restart with a fresh conversation  |
| `S`        | show a worker's story              |
| `b`        | open the story board of the run    |
| `m` / `M`  | set session mode / model           |
| `t`        | view ACP traffic                   |

| Key       | Anywhere                                 |
|-----------|------------------------------------------|
| `n` / `p` | next / previous card                     |
| `N`       | next card waiting on you (wraps around)  |
| `TAB`     | next button                              |
| `c`       | new agent (prompts for a directory)      |
| `v`       | switch between compact and full cards    |
| `g`       | read every session again                 |
| `q`       | quit                                     |
| `?`       | describe the keys                        |

You can also click every button with the mouse.

On the card of a rat-kingdom run, `k` and `R` go through rat-kingdom,
because a plain kill or restart would harm the run. A killed buffer
records the run as `exited`, a lost worker, and a fresh conversation
drops the session id that rat-kingdom resumes the run from.

| Card     | `k`                                     | `R`                           |
|----------|-----------------------------------------|-------------------------------|
| worker   | asks, then stops the run (`stopped`)    | refused                       |
| foreman  | asks, then stops it as `foreman_stop`   | refused                       |
| consul   | asks, then dismisses it as `consul_dismiss` | refused                   |
| naur     | asks, then dismisses it as `consul_dismiss` | refused                   |
| king     | refused                                 | `rat-kingdom-king-restart`    |

`S` shows a worker's story as `story_show` does. `b` opens the story board
for the run's repository (all repositories on the king's card). The card's
buttons offer the same actions: Stop or Dismiss in place of Kill, and no
Restart except on the king's card. To end a story for good, use
`M-x rat-kingdom-cancel-story` or ask the king.

#### Statuses

| Status    | Meaning                                                |
|-----------|--------------------------------------------------------|
| NEEDS YOU | a permission request waits                             |
| WORKING   | running a turn; the card shows the latest tool call    |
| DONE      | a turn finished while the shell was out of view        |
| FAILED    | the last turn had an error                             |
| STOPPED   | the last turn ended early (cancelled, max tokens, ...) |
| READY     | idle                                                   |
| STARTING  | the agent is still starting up                         |
| EXITED    | the agent process is gone                              |

These statuses are a session's, not a story's. The store calls a session
with a pending permission request `waiting` (NEEDS YOU on the card). In
rat-kingdom, `blocked` always means a run whose agent called the `block`
tool. The card of such a run can show READY or DONE, with `run blocked`
on its right side.

#### Compact cards

By default each card is one line: the status, the project, the title, the
current tool call and the clock. A card opens up only when it needs you. A
pending permission shows its buttons, and a failure shows its error:

```
  ◆ NEEDS YOU  api  Refactor auth middleware                                 0s
               ▌ ⚠ edit: Edit src/auth/middleware.ts
               ▌  Allow   Always Allow   Reject   Show
  ◒ WORKING    foo  Fix flaky integration t…  ↳ Run npm test -- --gre…    1m03s
  ● DONE       api  Refactor auth middleware                            12m ago
```

Set `rat-kingdom-agent-view-compact` to nil for full cards, with details
and buttons. Set it to `auto` to make the cards compact only when the full
cards do not fit the window. Press `v` in the view to switch.

#### Card layout

Two options lay out the first line of a card. Each one lists the parts for
the left side and the parts for the right side:

```elisp
(setq rat-kingdom-agent-view-card-header-format   ; full cards
      '(:left (status project title) :right (step run-state agent clock)))
(setq rat-kingdom-agent-view-card-compact-format  ; compact cards
      '(:left (status project title activity) :right (step run-state clock)))
```

These are the defaults. The parts are:

| Part       | Shows                                                        |
|------------|--------------------------------------------------------------|
| `status`   | the status pill                                              |
| `project`  | the project the session works in                             |
| `title`    | the session title, a button that opens the session           |
| `activity` | the tool call a working session runs                         |
| `agent`    | the agent's name                                             |
| `dir`      | the session's directory, shortened                           |
| `clock`    | how long the turn has run, or how long ago it ended          |
| `role`     | a run's role: king, worker, researcher, foreman, consul, naur, naur survey or naur explore |
| `story`    | the id of a worker's story                                   |
| `step`     | the workflow step that a worker's story is in                |
| `run-state`| a run's state, when it says more than the status pill        |

The last four parts show nothing on the card of a session that is not a
run. A part function gets the run from `rat-kingdom-agent-view-run`.

The view leaves out a part that has nothing to show. The right side keeps
its full width. `title` and `activity` share the width that is left, and
the view cuts them to fit. The view cuts a project name at
`rat-kingdom-agent-view-project-max-width` columns (24). When `project`
comes before `title`, the view pads it, so that the titles line up.

The project of a run is its repository. The project of another session is
the name of the top of the session's Git work tree, or else the name of
its directory. Its face is `rat-kingdom-agent-view-project`.

To show the directory in place of the project:

```elisp
(setq rat-kingdom-agent-view-card-header-format
      '(:left (status title) :right (agent dir clock))
      rat-kingdom-agent-view-card-compact-format
      '(:left (status title activity) :right (dir clock)))
```

`rat-kingdom-agent-view-card-parts` maps each part to a function. The
function gets the session and its status, and returns a string, or nil to
leave the part out. Give the string a face with `propertize`. This part
shows the session's model:

```elisp
(defun my-agent-view-model (session _status)
  (when-let* ((model (rat-kingdom-agent-view-session-model session)))
    (propertize model 'face 'rat-kingdom-agent-view-meta)))

(add-to-list 'rat-kingdom-agent-view-card-parts
             '(model . my-agent-view-model))
(setq rat-kingdom-agent-view-card-compact-format
      '(:left (status project title activity) :right (model clock)))
```

The functions run on each redraw, which is once a second while a clock
runs, so keep them fast. The view cuts only `title` and `activity` to fit,
so keep other parts short. `rat-kingdom-agent-view-card-width` holds the
width of the card that the view draws. To draw a built-in part in a
different way, put an entry for it in front:
`(add-to-list 'rat-kingdom-agent-view-card-parts '(title . my-title))`.

#### Options

| Option                                        | Default            | Purpose                                 |
|-----------------------------------------------|--------------------|-----------------------------------------|
| `rat-kingdom-agent-view-display-buffer-action`| right side window  | where the view appears                  |
| `rat-kingdom-agent-view-open-action`          | `pop-to-buffer`    | how the view opens a session            |
| `rat-kingdom-agent-view-order`                | `stable`           | `attention` puts waiting sessions first |
| `rat-kingdom-agent-view-compact`              | `t`                | one-line cards: `t`, nil or `auto`      |
| `rat-kingdom-agent-view-card-header-format`   | see above          | first line of a full card               |
| `rat-kingdom-agent-view-card-compact-format`  | see above          | line of a compact card                  |
| `rat-kingdom-agent-view-card-parts`           | built-ins          | functions that draw the parts           |
| `rat-kingdom-agent-view-project-max-width`    | 24                 | widest a project name grows             |
| `rat-kingdom-agent-view-max-width`            | 100                | widest a card grows                     |
| `rat-kingdom-agent-view-confirm-kill`         | `t`                | ask before the view kills a session     |
| `rat-kingdom-agent-view-run-interval`         | 0.5                | fewest seconds between run redraws      |

All colours are faces in the group `rat-kingdom-agent-view`
(`M-x customize-group RET rat-kingdom-agent-view`).

### Epics

**Plan.** The king proposes the epic's stories and their dependencies,
in the plan surface or in conversation, and the epic is created once you
agree (above). Nothing runs yet, unless you ticked Start right away in
the plan surface.

**Start.** Unless you started it from the plan surface, the king asks
you before it calls `epic_start` with the
repository, the epic's id and, if you want, `max_parallel`, the most
stories of the epic in progress at once. From then on the engine starts a
story for each task of the epic as soon as the task is available: at
first those that depend on nothing, then each task once every task it
depends on is merged. A diamond a → (b, c) → d runs a, then b and c side
by side, then d. The worker cap still applies: a story beyond it waits
for a free worker as any other does. `epic_start` answers with the
stories it started, the ready tasks that wait for a place, and every task
still waiting with what it waits on. The epic's state is kept in the
space as one `epic` tuple, so a restart of Emacs keeps it; when
`rat-kingdom-mode` starts again, after recovering the stories that were
cut off, the running epics carry on, and no task is ever given a second
story.

**Review.** The king reviews each story as it always does. It does not
start the epic's stories; the engine does. When every task of the epic is
closed, the epic is done: the br epic is closed ("All 4 tasks merged")
and the king is told. An epic with a feature branch lands first, after one
more check and review of the whole (below).

**Holdups.** When a story of the epic stops (its worker blocked, its
setup failed, or it ran out of workers), the king is told once: which
story and task, why, and which other tasks of the epic now wait on it,
directly or through others. They stay waiting until it is merged; the
king can give it a new worker with `story_move`.

**Retry.** A story of the epic that ends without being merged, because it
was cancelled or moved to its end by hand, releases its task, but the
epic holds the task, so that the engine does not just start it again. So
does a task whose story could not be started, say because its
`rk-workflow:` label names no workflow. The king is told, and
`epic_retry` with the epic and the task lets the engine start it again.

**Pause, resume, cancel.** `epic_pause` starts nothing more while the
stories in progress carry on; `epic_resume` starts what is ready.
`epic_cancel` cancels every story of the epic in progress, as
`story_cancel` does, and starts nothing more. The br epic and its tasks
stay open in the tracker, for you to close, or to run again with
`epic_start`.

**Watching.** `status` has an Epics section for each epic that is running,
paused or landing: its state, how many of its tasks are merged, its
feature branch and what its landing waits for if it has one, its stories
in progress and where each is, the tasks held up behind a stopped story,
the held tasks, and how many tasks still wait on others. Each story's line
names its epic. `epic_show` gives one epic in full: a table of its tasks
with each one's status, story, agent and what it waits on.

**Feature branch.** Without one, each story of the epic merges into the
target as it passes, so a half-built epic sits on `rk/integration`. Ask
for the epic to land as one unit and the king calls `epic_start` with
`feature_branch`. The epic then gets a branch of its own, `rk/epic/ID`,
cut from the target's head (an existing branch of that name is used if it
continues from the target, and refused if it has diverged). Every story
of the epic, including one the king starts with `story_start` for a task
of it, is cut from that branch and merges into it, after its own check
and review as usual. The target does not move.

When every task is closed the epic is `landing` rather than done. Its
branch is merged into the target in a scratch worktree, and the setup and
check run there, as for a story. If that passes, the king is asked to
review the whole: `epic_diff` shows the branch's commits and its combined
diff against the target, and `epic_verdict` takes `pass` or `fix` with
notes.

- **pass** moves the target to the checked merge, only if the target has
  not moved since; if it has, the epic is checked again and lands without
  another review. The epic is done, the br epic closed ("Landed on
  rk/integration at abc1234"), and the branch kept for you to delete.
- **fix** adds a task to the epic whose description is the notes. The
  epic runs again, the engine starts the task on the epic's branch, and
  once it is merged the epic lands again.
- **A failed check, or a merge that conflicts** because the target moved,
  adds a task "Merge rk/integration into the epic branch and fix what
  breaks", with the check's output or the files in conflict. Its worker
  works on the epic's branch, merges the target in, and fixes it; then the
  epic lands again.

`epic_cancel` keeps the branch, with what its stories merged.

### Foremen

A big epic can have a foreman, so that its reviews do not flood the king.
A foreman is an agent of its own, `F-` and the epic's id, that runs one
epic for the king. The king starts one with `foreman_start` (the epic, and
optionally `codex` as its agent; Claude Code otherwise), or with
`foreman` on `epic_start`, when you ask or when the epic is big. Nothing
starts one by itself.

While it runs, news of the epic's stories goes to the foreman instead of
the king: review requests, stories that stop or look stuck, held tasks,
merges. It reviews with `story_diff`, `story_show` and `verdict`, steers
a worker with `tell` (the worker sees "Message from foreman F-…"), and
when a story is stuck it retries a held task with `epic_retry`, adds a
task to the epic with `task_create`, or tells the king with `report`. It
can also `query` the space, see its epic with `status`, and start a story
at once for a task of its epic with `story_start`. Every one of its tools
refuses a story or task outside its epic, and it has no `publish` and
none of the king's other tools. It works in the repository's checkout, but
is told never to edit files, and like every agent it cannot push.

The king still hears of the epic as a whole: that it is done, that it is
ready to land (the landing review stays with the king), and what the
foreman reports, as "[rat-kingdom] Report from the foreman of epic …".
`foreman_stop` hands reviews back to the king, with any news the foreman
had not read. A foreman stops by itself when its epic is done or
cancelled, and the king is told. If a foreman dies, news goes back to the
king, saying so. `status` and `epic_show` show "foreman F-… (Bean-T-1,
claude, working)", idle or stopped. After a restart a foreman takes up its
session again.

### Consuls

When you want to talk a project through while the king is busy, ask the
king for a consul ("start a consul in app about the cache"), or run `M-x
rat-kingdom-consul-start`. A consul is a rat of its own in one
repository, `C-` and four hex digits, whose only job is to discuss that
project with you, in its own buffer, which is shown when it starts. It
explores and explains the code, answers questions, proposes designs,
writes docs (approved at once, so every later worker is told of them),
and changes code when you ask, committing in its own worktree on its own
branch, `rats/consul-<name>-<hex>`; it never touches your checkout. The
king does not drive it and no news goes to it; `status` lists it. When
you are done, dismiss it, with the king's `consul_dismiss` or `M-x
rat-kingdom-consul-dismiss` (`C-c ~ d` in its buffer): if it committed
work, that becomes a story that the king reviews and merges as usual;
if not, its worktree and branch are removed. Uncommitted changes stop a
dismissal unless it is forced, which commits them first. A consul lasts
across restarts until it is dismissed; `M-x rat-kingdom-consul-show`
reopens its buffer.

### naur.el

naur.el is a separate package for theory building, and a dependency of
rat-kingdom. rat-kingdom always loads it (`rat-kingdom-naur.el`). It
offers the tools of naur.el to the roles `naur`, `naur-survey` and
`naur-explore`, together with `read_doc` and `note_fact`. It turns on
`naur-focus-mode` when `rat-kingdom-mode` turns on.

### Naur sessions

A naur session is a run that works with you on the theory of one
repository, in the sense of Peter Naur's "Programming as Theory
Building": what the system does, why it is built this way, and how its
parts connect. The theory document and its reasoning logs are its
written record. There are three roles:

| Role           | For                                                              | Changes                              |
|----------------|------------------------------------------------------------------|--------------------------------------|
| `naur`         | the owner designs forward, from theory to code, a heading at a time | the theory, its logs and the code    |
| `naur-survey`  | the owner writes down the theory of code that already exists, interviewed by the agent | the theory and its logs only |
| `naur-explore` | a newcomer learns an unfamiliar codebase                         | the theory (inferred headings), its logs and learning records only |

To start one, run `M-x rat-kingdom-naur-start`. It asks for a
repository, a role and a topic (which may be empty), then shows the
session's buffer. You can also ask the king ("start a naur-survey in app
about the parser"), which uses the tool `naur_start` (`repo`, `role`,
optionally `topic` and `agent`).

A naur session lives as a consul does. It has its own worktree and
branch, `rats/consul-<name>-<hex>`, cut from the target, with push
guards, and its own buffer. `status` lists it with the consuls, with its
role in parentheses. It is told rat-kingdom's workspace rules, then
naur.el's instructions for its role (`naur-role-instructions`). To end
one, dismiss it as you dismiss a consul: the king's `consul_dismiss`,
`M-x rat-kingdom-consul-dismiss`, `C-c ~ d` in its buffer, or `k` on its
card in the agent view. If it committed work, that becomes a story that
the king reviews and merges as usual. If not, its worktree and branch
are removed.

### Rats' names

Every rat has a name from `rat-kingdom-rat-names`, given in turn and
never to two live rats at once, shown with its story's or consul's hex:
Pip-3a9c is the first worker of S-3a9c, and its buffer is "rat Pip-3a9c
(S-3a9c.1)". Ids stay what the tools take.

### For other packages

To ask whether a buffer is a rat-kingdom agent, and which, call
`(rat-kingdom-buffer-run &optional BUFFER)`. It returns nil for any other
buffer, also when rat-kingdom is not started, and otherwise a plist such
as `(:role rat :id "S-3a9c.1" :name "Pip-3a9c" :story "S-3a9c" :title
"Fix the parser" :repo "demo" :state "working")`. It does not parse buffer
names, and reads titles from the space at each call.

### Choosing the agent

Each story's workers run Claude Code or OpenAI Codex. Tell the king which
("start a story in app, with codex, to …"): `story_start` takes `agent`,
`claude` or `codex`. Left out, it is the task's `rk-agent:` label if the
story is for a task that has one, and otherwise `rat-kingdom-default-agent`,
which is `claude` unless you change it. `M-x rat-kingdom-start-story` asks, with
that as the default. The king itself is always Claude Code.

The story keeps its agent. A worker that replaces another, after a failed
check, a merge conflict, a review that asks for changes or an Emacs restart,
runs the same agent, even if the default has changed since. `status` and
`story_show` say which agent each story has.

Workers and foremen that run Claude Code use the model in
`rat-kingdom-worker-model`, a Claude model id such as `"claude-opus-5-5"`.
It is nil by default, which leaves the model to agent-shell and Claude Code.
A story can name its own model: `story_start` takes `model`, which wins over
`rat-kingdom-worker-model` for every worker of that story. `story_show` shows
it. The setting has no effect on Codex workers or on the king, so `/model` in
the king's session works as before.

Codex runs in full access, the equivalent of `codex --yolo`: the codex-acp
session mode `agent-full-access`, which never asks for approval and has no
sandbox. rat-kingdom sets this on the sessions it starts. Your own
`agent-shell-openai-default-session-mode-id` is not changed. Codex reaches
rat-kingdom's tools (`finish`, `block`) through the same HTTP MCP endpoint
as Claude. codex-acp supports HTTP MCP servers.

`rat-kingdom-agent-shell-define-agent` adds another agent kind, or replaces
a built-in one. It takes a name and a function that returns an agent-shell
config.

### Pushing

No agent rat-kingdom starts, worker or king, Claude or Codex, can push,
whatever its permission mode. Each agent's process is started with Git
configuration in its environment (`GIT_CONFIG_COUNT`) that rewrites every
push URL to a remote helper that does not exist, so `git push` fails with
`rat-kingdom-refuses-to-push`, `--no-verify` or not. A Claude session is
also started with Claude tool rules denying `git push` and `gh`, and Emacs
refuses any permission request to run them. The king's session is the
exception for `gh`; see below. These layers write nothing to
your Git configuration or hooks, so your own pushes are unaffected by
them; the guard on rat-kingdom's own branches is below. A remote
with an explicit `pushurl` is not rewritten by Git. For Claude the other
two layers cover that case.

The king may use `gh` for everything except merging a pull request. Its
session is started with `rat-kingdom-agent-shell-king-denied-tools` in
place of the full list: `git push`, `gh pr merge` (also with options
before `pr`) and `gh api` calls with "merge" in their arguments, such
as the REST endpoint `pulls/N/merge` and GraphQL's `mergePullRequest`.
Emacs refuses a permission request from the king only for those
commands. The environment block is the same for the king, so it still
cannot push with Git, and it is told to make a GitHub write only when
you ask for it, and never to push through `gh`.

To read GitHub without `gh`, workers, consuls and foremen run
`rk-gh-read` from the package's `bin` directory, which their sessions get first on `PATH`. It runs `gh`
only when the command is one of `pr view|list|diff|checks|status`,
`issue view|list|status`, `run view|list`, `repo view`,
`release view|list`, `search repos|issues|prs|code|commits` and
`workflow view|list`, and refuses everything else, `api` and `--web`
included. If you install rat-kingdom with a package manager that copies
only Lisp files, keep `bin/` with them, or a symbolic link to the source.

For Codex, the environment is the only layer. Codex ignores Claude's tool
rules, and in full-access mode it never asks permission, so Emacs has
nothing to refuse. Codex's `gh` is not blocked either, beyond
`GH_PROMPT_DISABLED`, and neither is a push to a remote with a `pushurl`.
Codex passes its environment to the commands it runs unless your
`~/.codex/config.toml` filters it. Do not set
`shell_environment_policy.inherit` to `core` or `none` for Codex workers:
that drops `GIT_CONFIG_*` and with it the block. Setting
`ignore_default_excludes = false` drops the `GIT_CONFIG_KEY_n` variables,
so every Git command in Codex then fails, pushes included. See DESIGN.md,
section 12.

The one way to push is the king's `publish` tool, which pushes one local
branch to the branch of the same name on one remote. The king is told to
use it only when you have asked for that push in the conversation. It runs
Git in Emacs with your own credentials, never forces (a push that is not a
fast-forward is refused and the error is reported), and writes a
`published` tuple as a receipt. `M-x rat-kingdom-publish` does the same by
hand.

`publish` can also push one tag, such as `v0.2.0`, to the tag of the same
name on the remote. Give it `tag` and not `branch`. Only that tag is
pushed, never `--tags` or `--follow-tags`. The tag's commit must already
be on a branch of the remote, so publish the branch first. A tag that the
remote has at another object is refused: rat-kingdom never moves or
deletes a tag. If the remote has the tag already at the same object,
nothing is pushed. `M-x rat-kingdom-publish-tag` does the same by hand.

The king makes a tag with its `tag_create` tool, only when you ask for
that tag or for a release. The tool makes an annotated tag at the tip of
a local branch and never pushes it. The default message is the
repository's name and the version, for example `naur.el 0.3.0`. A
version tag such as `v0.3.0` must match the version file at that commit.
A tag that exists at another commit, in your repository or on the
remote, is refused. The answer says whether the branch is on the remote
at that commit, so that you know if the branch must be published before
the tag. The king pushes the tag with `publish` only when you ask for
that push.

When the king publishes a branch and the push changes the version in a
version file, such as `;; Version:` in `demo.el`, `publish` checks for a
tag of the new version, locally and on the remote. If there is none, its
answer adds one line, for example `The version is now 0.3.0 and there is
no tag v0.3.0.` The tag has no `v` if your version tags have none. The
king may tell you this as a proposal in one sentence. It makes no tag
until you agree.

Your own pushes of rat-kingdom's branches are guarded too, so that you do
not push them by accident. For the target (`rk/integration`), every
`rats/*` worker branch and an epic's feature branch, rat-kingdom sets
`branch.<name>.pushRemote` to `rat-kingdom-refuses-to-push::<name>` in the
repository's own Git configuration. A plain `git push`, or magit's push to
the push-remote, on one of them then fails with an error that names
rat-kingdom, whatever `push.default` says. A push that names the remote,
such as `git push origin rk/integration`, still works, and that is how
`publish` pushes. Your other branches are not touched, and nothing is
committed and no hook is installed. Set the configuration sub-key
`:git :push-guard` to nil, at the global or repo layer, to take the guard
off. The default is t. See DESIGN.md, section 12.

Everything the king does has a command, for when you would sooner do it
by hand: `rat-kingdom-add-repo`, `rat-kingdom-start-story`,
`rat-kingdom-move-story`, `rat-kingdom-review-story`,
`rat-kingdom-cancel-story`, `rat-kingdom-publish`,
`rat-kingdom-publish-tag`. `M-x rat-kingdom-inspect` shows the space. `M-x rat-kingdom-king-restart`
restarts the king's session in place, keeping the conversation, so that it
fetches its tools afresh. `M-x rat-kingdom-king-compact` compacts the king's conversation, as
`/compact` does; the king can do it itself with `compact_self`.

### After a restart

Turning on `rat-kingdom-mode`, which `rat-kingdom-king` does, recovers
what the last Emacs left in flight. A worker that was cut off is replaced
by a new one in the same worktree, told to look at what is there. A check
or setup that was running runs again, and so does the check of an epic
that was landing. Running epics carry on: the stories their ready tasks
have room for are started, and none twice. An epic's foreman that was cut
off takes up its session again. The king
takes up its earlier session; `C-u M-x rat-kingdom-king` starts a new one
instead.

### Telling a worker something

Ask the king to tell a story's worker something, a correction or a detail
it left out, and it calls `tell` with the story and the text. The message
waits in the space as a `message` tuple owned by the story, and the
answer says what became of it:

- a worker between turns is given it at once, as its next prompt;
- a worker in the middle of a turn is given it when the turn ends, and can
  read it sooner with its `inbox` tool, which workers are told to check
  during long turns and before they call `finish`;
- a story with no worker right now, because it is queued for a free
  worker, being checked or reviewed, or stopped, keeps it for its next
  worker, which finds it in its prompt.

A worker that has already reported with `finish` or `block` is never
given one. So a message sent while a story is at its check or review is
only read if the story goes back to a worker; if it passes and is merged,
the message is archived unread. `status` says how many messages wait on
each story, and `story_show` lists them. A message is removed only once
it has been handed over, so a restart keeps it, and a worker that
replaces one cut off by a restart finds it in its prompt.

### Facts

A worker that learns something a later worker in the same repository
would want to know, such as a convention, a pitfall, how to run the tests
or where something lives, records it with its `note_fact` tool: the fact,
and optionally a topic and the files it concerns. A fact is a `fact`
tuple scoped to the repository with no owner, so it outlives the story
that wrote it. Every worker started later in that repository is told the
repository's facts in its prompt, newest first, at most 40 of them and
8000 characters (`rat-kingdom-fact-brief-max-count`,
`rat-kingdom-fact-brief-max-chars`). A fact may be at most 1500
characters (`rat-kingdom-fact-max-length`).

The king can look into the space with `query`, which only reads: one
category, optionally narrowed by scope, identity, owner and a text the
payload contains, newest first, archived tuples too if asked. Ask it
"what facts do we have for myrepo?". It removes a fact that turned out
wrong with `fact_forget`. Other code can add its own section to a
worker's prompt through `rat-kingdom-story-brief-functions`.

### Reading docs

`M-x rat-kingdom-docs` lists the docs that research stories wrote, newest
first: id, repository, status, title, story and when each was written.
With a prefix argument it asks for a repository and lists only its docs.
`M-x rat-kingdom-doc-open` reads a doc's id, with completion, and shows
the doc. The list and the doc buffers do not need a2ui.

| Key   | Does in the list                                      |
|-------|-------------------------------------------------------|
| `RET` | open the doc at point (a click on its id or title does too) |
| `r`   | show only one repository's docs (empty for all)       |
| `a`   | approve the draft at point, after asking              |
| `k`   | forget the doc at point, after asking (`d` too)       |
| `g`   | read the space again                                  |

A doc buffer, `*rat-kingdom doc D-1a2b*`, is read-only. It shows the
doc's fields (title, repository, status, topic, story, run, when it was
written and who recorded it) and then its text. If markdown-mode is
installed, the text is in `markdown-view-mode`. Else it is in `text-mode`
with outline headings. In a doc buffer, `q` quits, `g` reads the doc
again and `l` shows the list.

`a` does to one doc what a pass verdict does to each draft of its story:
every later worker in the repository is told of it. `k` does what the
king's `doc_forget` does: the doc moves to the archive.

The king can also show you a doc: ask it to. Its tool `doc_show` takes an
`id`, opens the doc buffer for you and gives the king the doc's text. Its
tool `docs_show` opens the list, for one `repo` or for all. Both take the
place of the buffer in the main window, as `issue_show` does, and change
nothing. If the king's window is a side window or a dedicated one, it
keeps its window. With `quiet` true, `doc_show` reads the doc for the
king only and shows you nothing.

A doc id such as `D-5946` is a button in the king's shell, in the shells
of consuls and in the doc viewer, if it names a live doc. Click it, or
press `RET` on it, to open the doc. Its help-echo shows the doc's title.
Text that the agent writes later gets buttons too. The minor mode
`rat-kingdom-doc-links-mode` makes the buttons. Turn it on in another
buffer with `M-x rat-kingdom-doc-links-mode`.

Emacs also tells you in the echo area when docs are ready for you. When
a research story's drafts wait for review, you see one message, such as
`rat-kingdom: doc D-5946 is ready for review: Publishing version tags.
M-x rat-kingdom-doc-open`. When a pass verdict, or you with `a`, approves
docs, you see one message that they are approved. To turn these messages
off, set `rat-kingdom-doc-notify-user` to nil. The king's news does not
change.

### Workflows

A workflow is data: places, and the step taken from each.

```elisp
(rat-kingdom-workflow-define 'story-lite
  :places '(ready checking integrating done blocked)
  :start 'ready
  :final '(done)
  :steps '((implement :from ready :spawn rat :to checking)
           (check :from checking :check t :pass integrating :fail ready)
           (integrate :from integrating :merge t :to done :stale checking)))
```

A definition that does not hold together is refused: an unknown place, two
steps from one place, a place with no way on, no way to a final place. A
repository names the workflow its stories follow, and a story can name
its own.

Workflows can also be files, one per file, read and never evaluated:
`workflows/*.eld` in `rat-kingdom-directory` for every repository, and
`.rk/workflows/*.eld` in a repository's checkout for that repository
only. A file holds the same property list with `:name` added:

```elisp
(:name quick
 :doc "As story-lite, with a shorter worker limit."
 :places (ready checking integrating done blocked)
 :start ready
 :final (done)
 :steps ((implement :from ready :spawn rat :to checking :timeout 1800)
         (check :from checking :check t :pass integrating :fail ready)
         (integrate :from integrating :merge t :to done :stale checking)))
```

A repository's file shadows a global or built-in workflow of the same
name there, and a global file replaces a built-in one. A file that does
not hold together is ignored, and the king's `status` says why. Files
are read again when they change, and a changed workflow applies from a
story's next move. `workflow_list` shows where each workflow comes from.

A workflow step may also run named commands from `:commands` in the
story's worktree and commit what they change (`:run (format)`), check with
named commands in place of the configured check (`:check (lint test)`),
wait for a time (`:gate (:after 3600)`) or for a signal the king sends
with `story_signal` (`:gate (:signal deploy-ok)`), give its worker extra
instructions (`:spawn rat :brief "..."`), or run another workflow as a
child story in the same worktree and wait for it to end (`:workflow
lint`).

Mixins and aspects change a workflow without copying it. The mixin
`no-review` removes the review step, and `tdd` starts a worker that
writes failing tests before the first `implement`. An aspect adds a
step before, after or around steps the workflow has. A workflow file
names its own:

```elisp
(:name careful
 :doc "As story, test first, with the code formatted before the check."
 :places (ready checking review integrating done blocked)
 :start ready
 :final (done)
 :steps ((implement :from ready :spawn rat :to checking)
         (check :from checking :check (lint test) :pass review :fail ready)
         (review :from review :review king :pass integrating :fix ready)
         (integrate :from integrating :merge t :to done :stale checking))
 :mixins (tdd)
 :aspects ((:after implement :run (format))))
```

Mixins can be files too, `mixins/*.eld` in `rat-kingdom-directory` and
`.rk/mixins/*.eld` in a checkout, found as workflow files are. The
`:mixins` configuration key applies mixins to whatever workflow a
story runs, for a repository, an epic or a task: `(:mixins (no-review))`
in `.rk/config.eld`, say, or `repo_add` with `mixins`. `workflow_list`
shows each workflow expanded, with what it was built from, and
`story_show` names the mixins a story's workflow was expanded with.

The `research` workflow writes docs, not code. Its worker, a
researcher, writes them with `write_doc`; the king reviews them, a pass
approves them, and nothing is merged. Every later worker in the
repository is told the approved docs' titles and reads one with
`read_doc`. Ask the king to research something, or have it call
`story_start` with the workflow:

```json
{"repo": "app", "workflow": "research",
 "title": "How app expires sessions",
 "description": "Find where sessions are made, stored and expired, and write it up."}
```

The king reads docs with `doc_list` and `doc_show`, and removes a wrong
one with `doc_forget`. `doc_show` also shows the doc to you, unless the
king gives `quiet` true, and `docs_show` shows you the list of docs.

The `:git` configuration key says how stories' branches are named and
how their work lands. `:branch` is the format of a new story's branch
name, `"rats/%i"` by default, with `%i` the story id, `%s` a slug of its
title, `%r` the repository, `%e` the epic or `none` and `%%` a `%`; a
name already taken gets `-2`, `-3` and so on. `:integrate` is how a
story's work goes into its target, and how an epic's feature branch
lands: `merge` (the default, a `--no-ff` merge), `rebase` (the story's
commits replayed onto the target) or `squash` (one commit, `ID: TITLE`
and the worker's summary). `:push-guard`, t by default and settable only
at the global and repo layers, guards rat-kingdom's branches from a
`git push` that names no remote (see Pushing). `repo_add` takes `git` too,
without `:push-guard`. For example, in `.rk/config.eld`:

```elisp
(:git (:branch "rats/%s-%i" :integrate squash))
```

## Requirements

Emacs 29.1 or later, built with SQLite support, Git, and br (Rust Beads)
for tasks. rat-kingdom requires the package
[vui](https://github.com/d12frosted/vui.el) 1.4.0 or later, from MELPA,
and [naur.el](https://github.com/chazu/naur.el) 0.2.0 or later, from
GitHub (it is on no package archive).
Starting an agent and the agent view need agent-shell. The epic plan surface and the story
board need [a2ui](https://github.com/chazu/a2ui.el), which
is optional.

## The tuplespace

```elisp
(require 'rat-kingdom-space)

(setq space (rat-kingdom-space-open "~/.emacs.d/rat-kingdom/space.db"))

;; Write a tuple.
(rat-kingdom-space-out space 'available :scope "myrepo" :identity "T-1"
               :payload '(:priority 2))

;; Read by pattern.  $name is a variable, _ matches anything.
(rat-kingdom-space-scan space '(available :scope "myrepo" :priority $p))

;; Take one.  Only one taker gets it.
(rat-kingdom-space-in space '(available :scope "myrepo"))

;; Archive everything a finished story owned.
(rat-kingdom-space-sweep space "S-1")
```

## Reactions

```elisp
(require 'rat-kingdom-reaction)

;; When a task is available, take it and start a story for it.
(rat-kingdom-defreaction start-story
  :take (available :scope $repo :identity $task)
  (rat-kingdom-space-out rat-kingdom-reaction-space 'story
                         :scope $repo :identity $task
                         :payload '(:at ready)))

(rat-kingdom-reaction-attach space)
```

A firing is one transaction: the take and whatever the body writes commit
together, or not at all. The commentary in each file has the details.

## Looking inside

`M-x rat-kingdom-inspect` lists the space in `rat-kingdom-space-default-file`
(`~/.emacs.d/rat-kingdom/space.db`).

| Key   | Does                                     |
|-------|------------------------------------------|
| `t`   | list the live tuples                     |
| `l`   | list the operations log, newest first    |
| `A`   | list the archive, newest first           |
| `/`   | narrow the tuples to a pattern           |
| `RET` | show the row at point in full            |
| `d`   | retract the tuple at point, after asking |
| `+`   | write a tuple                            |
| `g`   | re-read the space                        |

## Development

```sh
eldev test
eldev compile -W
eldev lint
```

The tests do not depend on the machine or on the session that runs them.
Each test file requires `test/rat-kingdom-test-helper.el`, which runs every
rat-kingdom test with a Git configuration of its own (GIT_CONFIG_GLOBAL is a
temporary file with only a commit identity, and GIT_CONFIG_NOSYSTEM is set),
without the GIT_ variables and the variables of a rat-kingdom session, and
with `native-comp-enable-subr-trampolines` set to nil, so that a test that
stubs a primitive such as `call-process` needs no working native compiler.
A new test file must require it too.

rat-kingdom depends on [vui](https://github.com/d12frosted/vui.el), and
Eldev gets it from MELPA (`melpa-unstable` in `Eldev`). MELPA Stable has
only vui 1.4.0, which lacks upstream fix 6e22961 (the error boundary takes
back hook writes). Use MELPA (unstable) as the source of vui until vui tags
a newer release.

rat-kingdom also depends on naur.el, which is on no package archive.
Eldev clones it from GitHub and builds it as a package
(`eldev-use-vc-repository` in `Eldev`), pinned to the full hash of the
commit of naur.el 0.2.0. To test against another version of naur.el,
change that hash. A test that loads rat-kingdom in a fresh `emacs -Q`
puts naur.el's directory on its load path with
`rat-kingdom-test-naur-directory`.

The tests of the epic plan surface and the story board that draw them
with the real a2ui are
skipped unless a2ui can be loaded (Eldev gets vui, but a2ui is on no
archive). Name the directories that hold a2ui and vui, separated by colons:

```sh
RAT_KINGDOM_TEST_A2UI=~/.emacs.d/straight/build/a2ui:~/.emacs.d/straight/build/vui eldev test
```

After pulling or merging changes to rat-kingdom, run `M-x rat-kingdom-reload`
to load them into the running Emacs. Running agents, the open space, the tool
endpoint and the king are kept, and no agent is started or stopped, with one
exception. The king's tools and instructions are fixed when its session
starts, so a reload that changes them restarts the king's session in place:
it is stopped and its session taken up again, keeping the conversation, with
its tools fetched afresh and the new instructions given to it. That waits
until the king is between turns and you have nothing half typed in its
buffer; until then the reload message tells you, and the king is restarted
when it next ends a turn. News for the king waits meanwhile. With
`rat-kingdom-king-restart-on-reload` set to nil the reload only tells you to
run `M-x rat-kingdom-king-restart`.

Reloading only works if no default lives in a `defvar`'s initial value, since
`defvar` never overwrites a variable that is already bound. So:

- Put built-in configuration in a `defconst`, with the variable, if any,
  holding only what is added to it or nil meaning "the default".
- Start a hook variable as nil and register its built-in members with
  `add-hook` at top level, after the variable is defined.
- Keep `defvar` for state that must survive a reload: live runs, grants,
  timers, the open space, and registries filled by `-define` calls, which
  replace an entry of the same name.
- Add a new file to `rat-kingdom--files` in rat-kingdom.el. If
  rat-kingdom.el does not load the file, also add it to
  `rat-kingdom--optional-files`: a reload then loads it again only if its
  feature is loaded. The agent view's two files are optional in this way.

The king's instructions list its tools from the tools defined for the role
`king`, through `{tools}` in `rat-kingdom-king-instructions`. So a new king
tool is listed without editing them, and the reload that adds it restarts
the king to give it the new tool.

## License

GPL-3.0-or-later.
