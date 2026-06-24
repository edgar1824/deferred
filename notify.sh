#!/usr/bin/env bash
# notify.sh — fire the deferred desktop notification WITH action
# buttons, wait (bounded) for a click, and open the chosen target.
#
# GNOME Shell advertises the `actions` capability but NOT `body-hyperlinks`, so
# a path in the body text can't be clickable — we use real action buttons. The
# catch: notify-send must stay alive to receive the click, so run.sh launches
# this detached (systemd-run --user transient unit) and it outlives the daily
# one-shot service. The notification is "fire-and-forget" only when nobody clicks.
#
# args: TITLE BODY URGENCY LEDGER REPORT PROJDIR PROJNAME
# test hooks: DV_FORCE_KEY=<key> skips the wait and dispatches directly;
#             DV_OPENER overrides xdg-open; DV_TERMINAL overrides the terminal.
set -uo pipefail

TITLE="${1:-deferred}"
BODY="${2:-}"
URGENCY="${3:-normal}"
LEDGER="${4:-}"
REPORT="${5:-}"
PROJDIR="${6:-}"
PROJNAME="${7:-}"

export DISPLAY="${DISPLAY:-:0}"
export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/bus}"

OPENER="${DV_OPENER:-xdg-open}"        # overridable for testing
WAIT_SECS="${DV_NOTIFY_WAIT:-3600}"    # how long the click handler stays alive

# Foreground (not backgrounded): wait for xdg-open's D-Bus handoff to the GUI app
# to complete before this script exits — otherwise the transient unit's cgroup is
# torn down mid-handoff and a slower target (a directory → Nautilus) never opens.
# xdg-open/gio return as soon as the app is launched, so this stays sub-second.
open_path() { [[ -n "$1" ]] && timeout 20 "$OPENER" "$1" >/dev/null 2>&1 </dev/null; }

# Open a markdown/text file in a TEXT EDITOR, not the `.md` default app — that
# default is often an office suite (OnlyOffice/LibreOffice) that rejects Markdown
# with "file format not supported". Route via the text/plain handler instead.
# DV_OPENER (set by `deferred editor`, e.g. a JetBrains launcher) is an explicit
# override tried first; if it fails (not on $PATH, non-zero exit) we fall through
# to the cascade below so the doc still opens.
open_doc() {
  local f="$1" deskid ed
  [[ -n "$f" ]] || return
  if [[ -n "${DV_OPENER:-}" ]]; then timeout 30 "$DV_OPENER" "$f" >/dev/null 2>&1 && return; fi
  # Prefer VS Code: the report renders (workbench.editorAssociations routes
  # last-run.md → the markdown preview editor); the ledger opens as editable
  # source. Instant when a VS Code window is already open.
  if command -v code >/dev/null 2>&1; then
    timeout 30 code "$f" >/dev/null 2>&1 && return
  fi
  deskid="$(xdg-mime query default text/plain 2>/dev/null)"
  if [[ -n "$deskid" ]] && command -v gtk-launch >/dev/null 2>&1; then
    timeout 20 gtk-launch "${deskid%.desktop}" "$f" >/dev/null 2>&1 && return
  fi
  for ed in gnome-text-editor gedit kate mousepad; do
    command -v "$ed" >/dev/null 2>&1 && { timeout 20 "$ed" "$f" >/dev/null 2>&1; return; }
  done
  timeout 20 xdg-open "$f" >/dev/null 2>&1   # last resort
}

# Launch $1 as a `bash -lc` command string in a GUI terminal, detached (setsid +
# the unit's KillMode=process keep it alive after this script exits).
launch_terminal() {
  local term="${DV_TERMINAL:-}" t geom="${DV_TERMINAL_GEOMETRY:-120x36}"
  if [[ -z "$term" ]]; then
    for t in gnome-terminal konsole xfce4-terminal kitty alacritty xterm; do
      command -v "$t" >/dev/null 2>&1 && { term="$t"; break; }
    done
  fi
  [[ -n "$term" ]] || return 1
  case "$term" in
    gnome-terminal) setsid "$term" --geometry="$geom" -- bash -lc "$1" >/dev/null 2>&1 </dev/null & ;;
    xterm)          setsid "$term" -geometry "$geom"  -e bash -lc "$1" >/dev/null 2>&1 </dev/null & ;;
    *)              setsid "$term" -e bash -lc "$1" >/dev/null 2>&1 </dev/null & ;;
  esac
}

open_terminal_probe() {
  [[ -n "$PROJNAME" ]] || { open_doc "$REPORT"; return; }
  launch_terminal "deferred $(printf %q "$PROJNAME") --probe; echo; read -rp 'press enter to close…' _" \
    || open_doc "$REPORT"
}

# Configurable "Open terminal" button: a shell in the repo dir. DV_NOTIFY_CMD (if
# set) runs first, then drops into an interactive shell so you can keep working
# and `deferred verify <n>` once a manual test passes.
open_terminal_shell() {
  local inner="" sh cmd
  sh="$(getent passwd "$(id -un)" 2>/dev/null | cut -d: -f7)"   # the user's login shell (zsh, …)
  [[ -x "$sh" ]] || sh="${SHELL:-/bin/bash}"
  # Default: run this project's quick ledger view on open, then drop to a shell.
  # Override with DV_NOTIFY_CMD; DV_NOTIFY_CMD=":" gives a bare shell.
  # `:-` (not `-`): run.sh / notify-test pass DV_NOTIFY_CMD="" when it's unset,
  # so an empty value must also fall back to the default.
  # DV_NOTIFY_CMD (when set) is user-supplied shell *code*, run verbatim; the
  # default embeds PROJNAME, and PROJDIR / $sh are values — all shell-quoted via
  # printf %q so a path or name with a space or quote can't break or inject.
  cmd="${DV_NOTIFY_CMD:-deferred $(printf %q "$PROJNAME")}"
  [[ -n "$PROJDIR" ]] && inner="cd $(printf %q "$PROJDIR"); "
  [[ -n "$cmd" ]] && inner+="$cmd; "
  inner+="exec $(printf %q "$sh") -i"
  launch_terminal "$inner" || open_path "$PROJDIR"
}

dispatch() {
  case "$1" in
    ledger)  open_doc "$LEDGER" ;;
    report)  open_doc "$REPORT" ;;
    terminal) open_terminal_shell ;;
    probe)    open_terminal_probe ;;
    default) [[ -n "$REPORT" ]] && open_doc "$REPORT" || open_doc "$LEDGER" ;;
    *)       : ;;   # dismissed / timed out / unknown
  esac
}

if [[ -n "${DV_FORCE_KEY:-}" ]]; then dispatch "$DV_FORCE_KEY"; exit 0; fi

# Buttons only for targets that exist; `default` = click on the notification body.
actions=()
[[ -n "$REPORT"  && -f "$REPORT"  ]] && actions+=( --action="report=Open report" )
[[ -n "$LEDGER"  && -f "$LEDGER"  ]] && actions+=( --action="ledger=Open ledger" )
[[ -n "$PROJDIR" && -d "$PROJDIR" ]] && actions+=( --action="terminal=Open terminal" )
# GNOME renders only ~3 banner buttons, so we cap at report/ledger/terminal; the
# probe is reachable via `deferred --probe` in the terminal. default = body click.
actions+=( --action="default=Open report" )

key="$(timeout "$WAIT_SECS" notify-send \
        --app-name="deferred" \
        --urgency="$URGENCY" \
        --icon=dialog-information \
        "${actions[@]}" \
        "$TITLE" "$BODY" 2>/dev/null)" || true

dispatch "$key"
