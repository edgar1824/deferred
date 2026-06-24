#!/usr/bin/env bash
# deferred — manual, on-demand view + status edits for a project's
# deferred ledger.
#
#   deferred [<project>]              quick ledger view (instant, no agent)
#   deferred [<project>] --probe      live read-only probe (~1-2 min, uses claude)
#   deferred [<project>] verify <n>   mark item <n> verified
#   deferred [<project>] reopen <n>   mark item <n> open again
#   deferred [<project>] rm <n>       delete item <n> (-y to skip confirm)
#   deferred list                     list registered projects
#   deferred -h | --help
#
# <project> defaults to the repo you're standing in, or the sole registered one.
# The --probe path reuses the SAME read-only settings + prompt the daily run.sh
# uses; it never writes. The quick view only parses the ledger markdown. The
# verify/reopen/rm verbs are the ONE write path — explicit, human-invoked edits
# to the ledger, kept entirely separate from the read-only probe so the
# "tooling never auto-verifies" invariant holds (you decide; this just types it).
set -uo pipefail

# Self-locating: this script's real dir (resolves the ~/.local/bin/deferred
# symlink and works from any clone location). Override with DV_HOME.
DV_HOME="${DV_HOME:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)}"
REGISTRY="$DV_HOME/registry.json"
SETTINGS="$DV_HOME/readonly-settings.json"
PROMPT_TMPL="$DV_HOME/check-prompt.md"
CLAUDE="${CLAUDE_BIN:-$HOME/.local/bin/claude}"
MODEL="${DV_MODEL:-claude-sonnet-4-6}"

die() { echo "deferred: $*" >&2; exit 1; }

usage() {
  cat <<'EOF'
deferred — view + edit a project's ledger state

usage:
  deferred [<project>]              quick ledger view (open / verified items)
  deferred [<project>] --probe      live read-only probe (~1-2 min, uses claude)
  deferred [<project>] verify <n>   mark item <n> verified
  deferred [<project>] reopen <n>   mark item <n> open again
  deferred [<project>] rm <n>       delete item <n>   (-y skips confirmation)
  deferred [<project>] notify-test  fire a test desktop notification (preview the buttons)
  deferred list                     list registered projects
  deferred -h | --help

<project> defaults to the repo you're in, or the only registered one.
<n> is the item number shown in the first column of the quick view.
The quick view is instant and free; --probe spawns the read-only agent.

status   open = awaiting your verify · verified = confirmed
method   auto = read-only pass/fail · proxy = signal detectable, then manual test · manual = needs db/auth/local
EOF
}

[[ -f "$REGISTRY" ]] || die "no registry at $REGISTRY"
command -v jq >/dev/null 2>&1 || die "jq not found"

# --- arg parse: flags, then positionals (project / verb / verb-arg) ---
PROBE=0; ASSUME_YES=0
POS=()
for a in "$@"; do
  case "$a" in
    --probe)     PROBE=1 ;;
    -y|--yes)    ASSUME_YES=1 ;;
    -h|--help)   usage; exit 0 ;;
    -*)          die "unknown flag: $a  (try: deferred --help)" ;;
    *)           POS+=("$a") ;;
  esac
done

is_verb() { case "$1" in list|ls|verify|reopen|rm|notify-test) return 0 ;; *) return 1 ;; esac; }

NAME=""; VERB=""; VARG=""; EXTRA=0
if [[ ${#POS[@]} -gt 0 ]] && is_verb "${POS[0]}"; then
  VERB="${POS[0]}"; VARG="${POS[1]:-}"; [[ ${#POS[@]} -gt 2 ]] && EXTRA=1
elif [[ ${#POS[@]} -gt 0 ]]; then
  NAME="${POS[0]}"
  if [[ ${#POS[@]} -gt 1 ]] && is_verb "${POS[1]}"; then
    VERB="${POS[1]}"; VARG="${POS[2]:-}"; [[ ${#POS[@]} -gt 3 ]] && EXTRA=1
  elif [[ ${#POS[@]} -gt 1 ]]; then
    EXTRA=1
  fi
fi
[[ "$EXTRA" == "1" ]] && die "too many arguments  (try: deferred --help)"

list_projects() {
  echo "registered projects (x = enabled):"
  jq -r '.projects[] | [ (if .enabled then "x" else " " end), .name, .path ] | @tsv' "$REGISTRY" \
    | while IFS=$'\t' read -r en name path; do
        printf "  [%s] %-14s %s\n" "$en" "$name" "$path"
      done
}

case "$VERB" in list|ls) list_projects; exit 0 ;; esac

# --- resolve which project ---
if [[ -z "$NAME" ]]; then
  cwd="$(pwd -P)"
  NAME="$(jq -r --arg cwd "$cwd" '
    .projects[] | select(.path as $p | ($cwd == $p) or ($cwd | startswith($p + "/"))) | .name' \
    "$REGISTRY" | head -n1)"
fi
if [[ -z "$NAME" ]]; then
  if [[ "$(jq '.projects | length' "$REGISTRY")" == "1" ]]; then
    NAME="$(jq -r '.projects[0].name' "$REGISTRY")"
  else
    echo "deferred: no project given and none matches \$PWD — pick one:" >&2
    list_projects >&2
    exit 2
  fi
fi

PPATH="$(jq -r --arg n "$NAME" '.projects[] | select(.name==$n) | .path // empty' "$REGISTRY")"
LEDGER="$(jq -r --arg n "$NAME" '.projects[] | select(.name==$n) | .ledger // "DEFERRED_VERIFICATION.md"' "$REGISTRY")"
[[ -n "$PPATH" ]] || { echo "deferred: unknown project: $NAME" >&2; list_projects >&2; exit 2; }
[[ -d "$PPATH" ]] || die "path not found for '$NAME': $PPATH"
LEDGER_PATH="$PPATH/$LEDGER"
[[ -f "$LEDGER_PATH" ]] || die "ledger not found: $LEDGER_PATH"

# item_info <n> -> "status<TAB>title" for the `### <n>.` block, empty if absent
item_info() {
  awk -v t="$1" '
    /^### / { num=$0; sub(/^### /,"",num); sub(/\..*/,"",num); cur=(num==t)
              if (cur) { title=$0; sub(/^### [0-9]+\.[ \t]*/,"",title); sub(/\r$/,"",title) }
              next }
    cur && /\*\*Status:\*\*/ { s=$0; sub(/.*\*\*Status:\*\*[ \t]*/,"",s); sub(/[ \t].*/,"",s); gsub(/\r/,"",s)
                              print s "\t" title; cur=0 }
  ' "$LEDGER_PATH"
}

# rewrite the ledger via an awk filter, atomically
rewrite_ledger() {  # awk program in $1, extra -v args follow
  local prog="$1"; shift
  local tmp; tmp="$(mktemp "${LEDGER_PATH}.XXXXXX")" || die "mktemp failed"
  if awk "$@" "$prog" "$LEDGER_PATH" > "$tmp" && [[ -s "$tmp" ]]; then
    mv "$tmp" "$LEDGER_PATH"
  else
    rm -f "$tmp"; die "failed to rewrite $LEDGER"
  fi
}

status_change() {  # $1 = new status (verified|open)
  local ns="$1" t="$VARG" info old title
  [[ "$t" =~ ^[0-9]+$ ]] || die "$VERB needs an item number, e.g. deferred $NAME $VERB 3"
  info="$(item_info "$t")"
  [[ -n "$info" ]] || die "no item numbered $t in $LEDGER  (try: deferred $NAME list)"
  old="${info%%$'\t'*}"; title="${info#*$'\t'}"
  if [[ "$old" == "$ns" ]]; then echo "item $t already '$ns' — $title"; return 0; fi
  rewrite_ledger '
    /^### / { num=$0; sub(/^### /,"",num); sub(/\..*/,"",num); cur=(num==t); print; next }
    cur && /\*\*Status:\*\*/ { sub(/\*\*Status:\*\*[ \t]*[A-Za-z]+/, "**Status:** " ns); cur=0; print; next }
    { print }
  ' -v t="$t" -v ns="$ns"
  echo "item $t  $old → $ns  — $title"
}

delete_block() {
  local t="$VARG" title ans
  [[ "$t" =~ ^[0-9]+$ ]] || die "rm needs an item number, e.g. deferred $NAME rm 3"
  title="$(item_info "$t" | cut -f2)"
  [[ -n "$title" ]] || die "no item numbered $t in $LEDGER  (try: deferred $NAME list)"
  if [[ "$ASSUME_YES" != "1" ]]; then
    [[ -t 0 ]] || die "refusing to delete non-interactively — pass -y (item $t: $title)"
    printf 'delete item %s "%s" from %s? [y/N] ' "$t" "$title" "$LEDGER" >&2
    read -r ans
    case "$ans" in y|Y|yes|YES) ;; *) echo "aborted." >&2; return 1 ;; esac
  fi
  # skip the target block from its `### <n>.` heading until the next `### ` heading
  # or the `## ` tail section. NOT on `---`: a thematic break can appear inside an
  # item body, and terminating there would orphan the rest of the block.
  rewrite_ledger '
    /^### / { num=$0; sub(/^### /,"",num); sub(/\..*/,"",num); if (num==t) { skip=1; next } else skip=0 }
    /^## / { skip=0 }
    skip { next }
    { print }
  ' -v t="$t"
  echo "removed item $t — $title  (other items keep their numbers)"
}

# Fire a one-off test desktop notification for this project — the same actionable
# notification the daily run produces, launched detached so it outlives this CLI.
fire_notify_test() {
  local notifier="$DV_HOME/notify.sh" report="$DV_HOME/last-run.md" stamp
  [[ -f "$notifier" ]] || die "notifier missing: $notifier"
  [[ -f "$report" ]] || report=""   # offer the report button only if a digest exists
  command -v systemd-run >/dev/null 2>&1 || die "systemd-run not available"
  systemctl --user stop 'dv-notify-test-*' 2>/dev/null; systemctl --user reset-failed 'dv-notify-test-*' 2>/dev/null
  stamp="$(date +%H%M%S)"
  systemd-run --user --collect --unit="dv-notify-test-${stamp}-$$" \
    --description="deferred test notification" \
    --property=KillMode=process \
    --setenv=DISPLAY="${DISPLAY:-:0}" \
    --setenv=WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-}" \
    --setenv=DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/bus}" \
    --setenv=XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" \
    --setenv=XDG_CURRENT_DESKTOP="${XDG_CURRENT_DESKTOP:-}" \
    --setenv=DV_NOTIFY_WAIT="${DV_NOTIFY_WAIT:-300}" \
    --setenv=DV_NOTIFY_CMD="${DV_NOTIFY_CMD:-}" \
    --setenv=DV_TERMINAL="${DV_TERMINAL:-}" \
    --setenv=DV_TERMINAL_GEOMETRY="${DV_TERMINAL_GEOMETRY:-}" \
    --setenv=PATH="$PATH" \
    -- "$notifier" \
       "deferred — test ($NAME)" \
       "notification preview · buttons: report / ledger / terminal" \
       critical "$LEDGER_PATH" "$report" "$PPATH" "$NAME" \
    || die "could not launch the notifier (systemd-run --user failed)"
  echo "test notification fired for '$NAME' (critical; ${DV_NOTIFY_WAIT:-300}s window)"
}

case "$VERB" in
  verify)      status_change "verified"; exit 0 ;;
  reopen)      status_change "open";     exit 0 ;;
  rm)          delete_block;             exit $? ;;
  notify-test) fire_notify_test;         exit $? ;;
esac

# --- probe path: spawn the read-only agent for this one project ---
if [[ "$PROBE" == "1" ]]; then
  [[ -x "$CLAUDE" ]] || die "claude binary not found at $CLAUDE (set CLAUDE_BIN)"
  [[ -f "$PROMPT_TMPL" ]] || die "prompt template missing: $PROMPT_TMPL"
  [[ -f "$SETTINGS" ]] || die "read-only settings missing: $SETTINGS"
  echo "deferred: probing '$NAME' read-only with $MODEL (this runs the agent; ~1-2 min)…" >&2
  prompt="$(cat "$PROMPT_TMPL")"; prompt="${prompt//<PROJECT>/$NAME}"; prompt="${prompt//<LEDGER>/$LEDGER}"
  ( cd "$PPATH" && printf '%s' "$prompt" | "$CLAUDE" -p \
      --allowedTools Read Grep Glob WebFetch Bash \
      --permission-mode default \
      --model "$MODEL" \
      --settings "$SETTINGS" \
      --append-system-prompt "You are strictly read-only: never modify files or run mutating commands." )
  exit $?
fi

# --- quick path: parse the ledger markdown; item number is the first column ---
awk -v name="$NAME" '
  /^### / {
    num = $0; sub(/^### /, "", num); sub(/\..*/, "", num)
    title = $0; sub(/^### [0-9]+\.[ \t]*/, "", title); sub(/\r$/, "", title)
    bm = ""; ba = ""; pend = 1; next
  }
  # method/action may be on their own lines OR share the **Status:** line, so capture
  # them anywhere in the block before the (block-terminating) Status line.
  pend && /\*\*method:\*\*/ { bm = $0; sub(/.*\*\*method:\*\*[ \t]*/, "", bm); sub(/[ \t].*/, "", bm); gsub(/\r/, "", bm) }
  pend && /\*\*action:\*\*/ { ba = $0; sub(/.*\*\*action:\*\*[ \t]*/, "", ba); sub(/[ \t].*/, "", ba); gsub(/\r/, "", ba) }
  pend && /\*\*Status:\*\*/ {
    pend = 0
    s = $0; sub(/.*\*\*Status:\*\*[ \t]*/, "", s); sub(/[ \t].*/, "", s); gsub(/\r/, "", s)
    disp = (ba == "implement") ? "[impl] " title : title
    n++; cnt[s]++
    items[n] = sprintf("  %2s  %-9s %-7s %s", num, s, (bm == "" ? "-" : bm), disp)
  }
  END {
    o = cnt["open"] + 0; v = cnt["verified"] + 0; other = n - o - v
    hdr = sprintf("deferred — %s   %d open · %d verified", name, o, v)
    if (other > 0) hdr = hdr sprintf(" · %d other", other)
    print hdr; print ""
    if (n == 0) { print "  (no items tracked)"; exit }
    for (i = 1; i <= n; i++) print items[i]
    print ""
    print "  status   open = pending · verified = done (verified, or built)"
    print "  method   auto = read-only pass/fail · proxy = signal detectable, then manual test · manual = needs db/auth/local"
    print "  action   (default) verify · [impl] = build it once its signal fires (not done yet)"
  }
' "$LEDGER_PATH"
