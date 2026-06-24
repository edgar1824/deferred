#!/usr/bin/env bash
# install.sh — set up deferred on this machine: link the `deferred`
# CLI onto $PATH, generate machine-local config, and install the systemd --user
# timer. Idempotent — safe to re-run after pulling updates.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
BIN_DIR="$HOME/.local/bin"
UNIT_DIR="$HOME/.config/systemd/user"
say() { printf '  %s\n' "$*"; }

echo "deferred — installing from $REPO_DIR"

echo "[1/4] dependencies"
missing=()
for c in bash jq claude; do command -v "$c" >/dev/null 2>&1 || missing+=("$c"); done
if ((${#missing[@]})); then
  say "MISSING required: ${missing[*]}  (jq: your package manager · claude: the Claude Code CLI)"
  exit 1
fi
say "ok: bash, jq, claude"
command -v notify-send >/dev/null 2>&1 || say "warn: notify-send not found — desktop notifications won't fire"
command -v systemctl  >/dev/null 2>&1 || say "warn: systemctl not found — the daily timer won't be installed"

echo "[2/4] link the 'deferred' CLI"
mkdir -p "$BIN_DIR"
ln -sf "$REPO_DIR/deferred.sh" "$BIN_DIR/deferred"
say "linked $BIN_DIR/deferred -> deferred.sh"
case ":$PATH:" in *":$BIN_DIR:"*) ;; *) say "note: $BIN_DIR is not on \$PATH — add it in your shell rc";; esac

echo "[3/4] machine-local config"
if [[ ! -f "$REPO_DIR/registry.json" ]]; then
  cp "$REPO_DIR/registry.example.json" "$REPO_DIR/registry.json"
  say "created registry.json (from example) — edit it to register your repos"
else
  say "kept existing registry.json"
fi
tmpl_content="$(cat "$REPO_DIR/readonly-settings.json.tmpl")"
printf '%s\n' "${tmpl_content//__DV_HOME__/$REPO_DIR}" > "$REPO_DIR/readonly-settings.json"
say "wrote readonly-settings.json"

echo "[4/4] systemd --user timer (daily)"
if command -v systemctl >/dev/null 2>&1; then
  mkdir -p "$UNIT_DIR"
  cat > "$UNIT_DIR/deferred.service" <<UNIT
[Unit]
Description=deferred daily read-only checker

[Service]
Type=oneshot
ExecStart=$REPO_DIR/run.sh
UNIT
  cat > "$UNIT_DIR/deferred.timer" <<'UNIT'
[Unit]
Description=Run deferred once a day

[Timer]
# 09:07 local; Persistent catches up a run missed while the machine was off.
OnCalendar=*-*-* 09:07:00
Persistent=true

[Install]
WantedBy=timers.target
UNIT
  systemctl --user daemon-reload || say "warn: daemon-reload failed (no user session bus?)"
  say "installed units — enable with: systemctl --user enable --now deferred.timer"
else
  say "skipped (no systemctl)"
fi

cat <<DONE

Done. Next:
  • deferred --help                       what the CLI can do
  • edit $REPO_DIR/registry.json          register your repos (name, path, ledger, enabled)
  • deferred <project> --probe            run a live read-only probe of one project
  • systemctl --user enable --now deferred.timer   schedule the daily run
DONE
