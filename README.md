# deferred

A small, **strictly read-only** tracker for work that's **blocked on an external
event** — a backend deploy/PR, another app, a third party. Two flavours: work that's
*done but not yet verifiable*, and work that's *not built yet* because it's waiting on
a prerequisite. It probes each blocked item on a schedule and, the day it becomes
**actionable** — ready to verify, or ready to build — fires a desktop notification. It
never writes to your repos, backends, or the ledgers; you act on the ping and tick
items off.

It's an orchestration layer driven by [Claude Code](https://claude.com/claude-code)'s
headless CLI (`claude -p`). The per-project to-do lives in a `DEFERRED_VERIFICATION.md`
"ledger" inside each connected repo; this tool reads those ledgers and probes their
unblock conditions read-only.

## How it works

- Each connected repo has a root **`DEFERRED_VERIFICATION.md`** — a list of items,
  each with a read-only **probe**, the **signal** that means "now actionable", and an
  `action`: **verify** (the work is done — go test it) or **implement** (the work
  isn't built yet — its prerequisite landed, go build it).
- A daily **`run.sh`** loops the enabled repos, runs a strictly read-only `claude -p`
  probe in each (a guard hook blocks every write tool + mutating shell command),
  assembles one digest (`last-run.md`), and fires a desktop notification.
- A manual **`deferred`** CLI lets you check state, re-probe one project, tick items
  off, or preview the notification — any time, from any repo.

`method` (how the probe checks): **auto** — a read-only check yields a real pass/fail ·
**proxy** — the behaviour is write-path (can't be exercised read-only), but the *unblock
signal* is detectable read-only → then you act · **manual** — needs DB / auth / a live
session; only flagged.

`action` (what the ping means): **verify** (default) — the work is done, go test it ·
**implement** — the work isn't built yet, go build it now that its prerequisite landed.

## Requirements

- `bash`, `jq`, and the **`claude`** CLI ([Claude Code](https://claude.com/claude-code)) on `$PATH`
- *optional:* `systemd --user` (for the daily timer); a notification daemon +
  `notify-send` (libnotify) for the ping; `xdg-open`; an editor for the
  notification's Markdown — VS Code, JetBrains, or any other (see `deferred editor`)

## Install

```bash
git clone <this-repo> deferred
cd deferred
./install.sh
```

`install.sh` is idempotent (safe to re-run after pulling). It symlinks the `deferred`
CLI into `~/.local/bin`, generates machine-local config (`registry.json`,
`readonly-settings.json`), and installs a `systemd --user` timer (daily 09:07) — which
you enable with `systemctl --user enable --now deferred.timer`.

## Use

```bash
deferred                      # quick ledger view of the repo you're in
deferred <project>            # …by name
deferred <project> --probe    # live read-only probe of one project
deferred <project> verify <n> # tick item <n> verified  (also: reopen / rm <n>)
deferred notify-test          # preview the desktop notification
deferred editor jetbrains     # editor the notification opens docs in (also: vscode / webstorm / reset)
deferred list                 # registered projects
deferred --help
```

The daily notification has three buttons — **Open report** / **Open ledger**
(rendered Markdown) and **Open terminal** (a shell in the repo that runs
`deferred <project>`). It fires at `critical` urgency when something is actionable so it
stays on screen until you act.

### Choosing the editor

The report/ledger buttons open in **VS Code** by default (auto-detected — it renders
Markdown via an editor association). Prefer something else? `deferred editor <name>`
persists the choice:

```bash
deferred editor jetbrains   # first JetBrains IDE on $PATH (idea/webstorm/pycharm/…)
deferred editor webstorm    # a specific launcher (or: subl, zed, an absolute path)
deferred editor             # show the current setting
deferred editor reset       # back to auto
```

JetBrains renders `.md` through its bundled Markdown preview, so no setup beyond the
launcher (JetBrains Toolbox → *Settings → Generate shell scripts* installs `webstorm`,
`idea`, etc. into `~/.local/bin`). The choice is stored in `config.env` — the only
channel that reaches the **scheduled** daily run, since a `systemd --user` service
doesn't inherit your shell environment. (Under the hood it sets `DV_OPENER`; you can
also export that for a one-off, e.g. `DV_OPENER=idea deferred notify-test`.)

## Connect a project

1. Add an entry to `registry.json` — `{ "name", "path", "ledger", "enabled" }`.
2. Create a root **`DEFERRED_VERIFICATION.md`** in that repo. Log an item whenever work
   is blocked on an external signal: what it is, the exact **unblock trigger**, a
   read-only **probe** of that signal, the **expected** signal, and the **next step** to
   take once it's unblocked (the manual test to run, or what to build).

Items default to **verify** (done work, waiting to be tested). For work that *isn't
built yet* — blocked on a prerequisite — add `**action:** implement` to the item's
metadata line. The probe still just detects the signal read-only; the notification
then says **READY** ("go build it now") instead of **TESTABLE**, and the `deferred`
list tags it `[impl]`.

## Read-only by design (best-effort)

The probe is a *cooperative* read-only agent — `check-prompt.md` tells it to only read
and report — with two backstops:

1. `claude -p --allowedTools Read Grep Glob WebFetch Bash` — the structured write tools
   (`Write`/`Edit`/`MultiEdit`/`NotebookEdit`) are never granted, so they're hard-denied.
2. `--settings readonly-settings.json` wires `readonly-guard.sh`, a `PreToolUse` hook that
   denies those write tools outright and blocks **mutating Bash** — file ops, redirection
   to a file, in-place edits, interpreter `-c`/`-e` one-liners, `eval`/`bash -c`, git
   writes, package installs, mutating `curl`/`wget`/`kubectl`/`docker`/`systemctl`, DB
   writes — and **fails closed** (denies) if it can't parse the command (e.g. `jq` missing).

Stated plainly: the Bash guard is a *denylist over a shell*, so it's defense-in-depth, not a
hardened sandbox — a determined bypass is always possible. It reliably stops the common and
accidental mutations a probe might attempt; it is **not** a security boundary against a
hostile agent. For a hard guarantee, drop `Bash` from `allowedTools` (probes that only need
`git grep` / file reads can rely on `Grep`/`Glob`) or convert the denylist to an allowlist.

## Configuration (env)

| Var | Default | Effect |
|-----|---------|--------|
| `DV_MODEL` | `claude-sonnet-4-6` | model used for the probe |
| `DV_NOTIFY_WAIT` | `3600` | seconds the notification click-handler stays alive (`deferred notify-test` uses 300) |
| `DV_NOTIFY_CMD` | `deferred <project>` | command the *Open terminal* button runs (`:` for a bare shell) |
| `DV_OPENER` | auto (VS Code) | editor the *report* / *ledger* buttons open in (`deferred editor` persists it) |
| `DV_TERMINAL` | auto-detected | terminal emulator |
| `DV_TERMINAL_GEOMETRY` | `120x36` | terminal window size |
| `DV_HOME` | the repo dir | override the install location |
| `CLAUDE_BIN` | `~/.local/bin/claude` | path to the `claude` CLI |

## Files

| File | Role |
|------|------|
| `run.sh` | daily runner: probe each repo → digest + notification (the only writer) |
| `notify.sh` | builds + fires the actionable desktop notification |
| `deferred.sh` | the `deferred` CLI |
| `check-prompt.md` | the read-only ledger-check prompt (`<PROJECT>` / `<LEDGER>` substituted) |
| `readonly-guard.sh` | the `PreToolUse` deny hook |
| `readonly-settings.json.tmpl` | template wiring the guard hook (install generates the real file) |
| `registry.example.json` | sample registry (install copies it to `registry.json`) |
| `config.example.env` | sample preferences (DV_* knobs; copy to `config.env` or use `deferred editor`) |
| `install.sh` | setup script |

Runtime artifacts (`last-run.md`, `logs/`) and machine-local config (`registry.json`,
`readonly-settings.json`, `config.env`) are git-ignored.
