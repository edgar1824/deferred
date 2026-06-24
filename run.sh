#!/usr/bin/env bash
# deferred — daily read-only checker across registered projects.
#
# Loops the ENABLED projects in registry.json, runs a strictly read-only
# `claude` probe inside each repo (read-only enforced by readonly-settings.json),
# assembles ONE combined digest, writes last-run.md, and fires a notify-send.
#
# This wrapper is the ONLY component permitted to write — and it writes only its
# OWN output (the digest log + the desktop notification). The claude agent it
# spawns never writes: it reads the ledger, probes, and prints findings.
set -uo pipefail

# Self-locating: this script's real dir (works from any clone location, and when
# systemd ExecStart points at it). Override with DV_HOME.
DV_HOME="${DV_HOME:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)}"

# Load persisted preferences (config.env) at LOW precedence — an explicit env value
# wins over the file. This is the ONLY channel by which a `deferred editor` choice
# (DV_OPENER) reaches this scheduled run: a systemd --user service inherits none of
# your shell environment, so an exported var in .zshrc would be invisible here.
if [[ -f "$DV_HOME/config.env" ]]; then
  while IFS='=' read -r _k _v; do
    [[ "$_k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue   # skip comments / blanks
    [[ -n "${!_k:-}" ]] && continue                        # env already set → keep it
    export "$_k=$_v"
  done < "$DV_HOME/config.env"
fi

REGISTRY="$DV_HOME/registry.json"
SETTINGS="$DV_HOME/readonly-settings.json"
PROMPT_TMPL="$DV_HOME/check-prompt.md"
LASTRUN="$DV_HOME/last-run.md"
LOGDIR="$DV_HOME/logs"
CLAUDE="${CLAUDE_BIN:-$HOME/.local/bin/claude}"
MODEL="${DV_MODEL:-claude-sonnet-4-6}"

# Make desktop notifications work under a systemd --user service.
export DISPLAY="${DISPLAY:-:0}"
export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/bus}"

mkdir -p "$LOGDIR"
DATE="$(date '+%Y-%m-%d')"
STAMP="$(date '+%Y-%m-%d_%H%M%S')"

[[ -f "$REGISTRY" ]] || { echo "no registry at $REGISTRY" >&2; exit 1; }

headers=""        # one summary line per project
body=""           # per-project detail
actionable_total=0
fb_name=""; fb_dir=""; fb_ledger=""    # action fallback: first valid enabled project
hot_name=""; hot_dir=""; hot_ledger="" # first project that has actionable items

count="$(jq '[.projects[] | select(.enabled)] | length' "$REGISTRY")"
for i in $(seq 0 $((count - 1))); do
  sel="[.projects[] | select(.enabled)][$i]"
  name="$(jq -r "$sel.name" "$REGISTRY")"
  path="$(jq -r "$sel.path" "$REGISTRY")"
  ledger="$(jq -r "$sel.ledger // \"DEFERRED_VERIFICATION.md\"" "$REGISTRY")"

  if [[ ! -d "$path" ]]; then
    headers+=$'\n'"• ${name} — ⚠ path not found: ${path}"
    continue
  fi
  [[ -z "$fb_name" ]] && { fb_name="$name"; fb_dir="$path"; fb_ledger="$path/$ledger"; }

  prompt="$(cat "$PROMPT_TMPL")"; prompt="${prompt//<PROJECT>/$name}"; prompt="${prompt//<LEDGER>/$ledger}"

  out="$( cd "$path" && printf '%s' "$prompt" | "$CLAUDE" -p \
      --allowedTools Read Grep Glob WebFetch Bash \
      --permission-mode default \
      --model "$MODEL" \
      --settings "$SETTINGS" \
      --append-system-prompt "You are strictly read-only: never modify files or run mutating commands." \
      2>"$LOGDIR/${name}_${STAMP}.err" )"
  rc=$?

  printf '%s\n' "$out" > "$LOGDIR/${name}_${STAMP}.out"

  if [[ $rc -ne 0 || -z "$out" ]]; then
    headers+=$'\n'"• ${name} — ⚠ check failed (see logs/${name}_${STAMP}.err)"
    body+=$'\n'"## ${name}"$'\n'"check failed (exit ${rc}). See logs/${name}_${STAMP}.err"$'\n'
    continue
  fi

  summary="$(printf '%s\n' "$out" | grep -m1 '^SUMMARY:' | sed 's/^SUMMARY:[[:space:]]*//')"
  detail="$(printf '%s\n' "$out" | grep -v '^SUMMARY:')"
  [[ -z "$summary" ]] && summary="${name} — (no summary line; see log)"
  headers+=$'\n'"• ${summary}"

  n="$(printf '%s' "$summary" | grep -oE '[0-9]+ (actionable|testable|ready)' | grep -oE '^[0-9]+' | head -1 || true)"
  [[ -n "$n" ]] && actionable_total=$((actionable_total + n))
  if [[ -n "$n" && "$n" -gt 0 && -z "$hot_name" ]]; then hot_name="$name"; hot_dir="$path"; hot_ledger="$path/$ledger"; fi

  body+=$'\n'"## ${name}"$'\n'"${detail}"$'\n'
done

{
  echo "# deferred — ${DATE}"
  echo
  echo "## summary"
  printf '%s\n' "${headers#$'\n'}"
  echo
  echo "## detail"
  printf '%s\n' "${body#$'\n'}"
} > "$LASTRUN"

title="deferred — ${DATE}"
if [[ $actionable_total -gt 0 ]]; then
  body_short="⚠️ ${actionable_total} actionable${headers}"
  urgency="critical"   # GNOME keeps critical notifications on screen until acted on,
                       # so the action buttons stay clickable (normal/low auto-hide in ~1s)
else
  body_short="✓ nothing new${headers}"
  urgency="low"
fi
# Action target: the project that has testable items, else the first valid one.
if [[ -n "$hot_name" ]]; then
  act_name="$hot_name"; act_dir="$hot_dir"; act_ledger="$hot_ledger"
else
  act_name="$fb_name"; act_dir="$fb_dir"; act_ledger="$fb_ledger"
fi

# Fire the notification WITH action buttons (Open report / ledger / terminal). The
# click handler must outlive this one-shot, so launch it as a
# detached transient user unit — systemd would otherwise kill the service cgroup
# (and the waiting notify-send) the moment run.sh exits. Fall back to a plain,
# action-less notification if the detached launch isn't available.
if ! command -v systemd-run >/dev/null 2>&1 || ! systemd-run --user --collect \
      --unit="dv-notify-${STAMP}" \
      --description="deferred notification" \
      --property=KillMode=process \
      --setenv=DISPLAY="${DISPLAY:-:0}" \
      --setenv=WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-}" \
      --setenv=DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS}" \
      --setenv=XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" \
      --setenv=XDG_CURRENT_DESKTOP="${XDG_CURRENT_DESKTOP:-}" \
      --setenv=DV_NOTIFY_WAIT="${DV_NOTIFY_WAIT:-3600}" \
      --setenv=DV_NOTIFY_CMD="${DV_NOTIFY_CMD:-}" \
      --setenv=DV_OPENER="${DV_OPENER:-}" \
      --setenv=DV_TERMINAL="${DV_TERMINAL:-}" \
      --setenv=DV_TERMINAL_GEOMETRY="${DV_TERMINAL_GEOMETRY:-}" \
      --setenv=PATH="${PATH}" \
      -- "$DV_HOME/notify.sh" \
         "$title" "$body_short" "$urgency" "$act_ledger" "$LASTRUN" "$act_dir" "$act_name" \
      2>/dev/null; then
  notify-send -u "$urgency" -a "deferred" "$title" "${body_short}

(full report: ${LASTRUN})" 2>/dev/null || true
fi

cat "$LASTRUN"
