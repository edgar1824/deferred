#!/usr/bin/env bash
# Read-only guard for deferred scheduled probes.
#
# Wired via readonly-settings.json (passed to `claude` with --settings), so it
# is active ONLY during a probe run — never in interactive sessions.
#
# PreToolUse hook: reads the tool-call payload on stdin and denies any mutating
# tool. Write/Edit/MultiEdit/NotebookEdit are denied outright; Bash is denied
# when its command redirects to a file or matches a mutating pattern. Read /
# Grep / Glob / WebFetch and read-only Bash pass (empty stdout + exit 0 = allow).
#
# This is BEST-EFFORT defense-in-depth behind a probe agent that is already
# instructed to be read-only — a denylist over a shell can't be exhaustive (see
# README "Read-only by design"). It FAILS CLOSED: if it can't parse the payload
# (e.g. jq missing) it denies rather than allowing.
set -uo pipefail

# jq-free deny (works even when jq is unavailable). Reasons are fixed literals
# with no JSON-special characters.
deny() {
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"}}\n' "$1"
  exit 0
}

command -v jq >/dev/null 2>&1 || deny "deferred read-only guard: jq unavailable; failing closed."

payload="$(cat)"
tool="$(printf '%s' "$payload" | jq -r '.tool_name // empty' 2>/dev/null)"
[[ -n "$tool" ]] || deny "deferred read-only guard: unparseable tool call; failing closed."

case "$tool" in
  Write|Edit|MultiEdit|NotebookEdit)
    deny "deferred is read-only: the $tool tool is not permitted."
    ;;
  Bash)
    cmd="$(printf '%s' "$payload" | jq -r '.tool_input.command // empty' 2>/dev/null)"

    # Output redirection to a real file. Strip the harmless forms first
    # (fd dups like 2>&1 / >&2, and >/dev/null), then a remaining `>`/`>>`
    # followed by a filename-looking token is a file write. (A bare `>` in an
    # arithmetic/string comparison like `$1 > 5` is left alone — digits aren't
    # in the filename class.)
    stripped="$(printf '%s' "$cmd" | sed -E 's#[0-9]*>&[0-9-]##g; s#[0-9]*&?>>?[[:space:]]*/dev/null##g')"
    if printf '%s' "$stripped" | grep -qE '>>?[[:space:]]*[A-Za-z_/~.$]'; then
      deny "deferred is read-only: output redirection to a file is blocked."
    fi

    # Mutating command patterns. Anchor on start / whitespace / shell separators.
    mutating='(^|[[:space:];&|`(])(rm|mv|cp|tee|dd|truncate|mkdir|rmdir|touch|chmod|chown|chgrp|ln|install|ed|ex)[[:space:]]'
    mutating+='|sed[[:space:]]+(-i|--in-place)|perl[[:space:]]+-i'
    mutating+='|(^|[[:space:];&|`(])(python[0-9.]*|node|deno|bun|perl|ruby|php|Rscript)[[:space:]]+-{1,2}[A-Za-z]*(e|c|r|eval)([[:space:]]|$)'
    mutating+='|(^|[[:space:];&|`(])(eval|exec)[[:space:]]|(^|[[:space:];&|`(])(bash|sh|zsh|dash|ksh)[[:space:]]+-[a-z]*c[[:space:]]'
    mutating+='|find[[:space:]].*[[:space:]]-delete'
    mutating+='|psql|mysql|mysqldump|sqlite3|mongosh?|redis-cli[[:space:]]+(set|del|hset|hdel|lpush|rpush|flushall|flushdb|expire)'
    mutating+='|git[[:space:]]+(commit|push|add|reset|checkout|switch|merge|rebase|tag|stash|rm|clean|apply|restore|cherry-pick|fetch|pull|config|update-ref|update-index|worktree|notes|gc|repack|init|mv|am|format-patch|send-email|symbolic-ref|fast-import|filter-branch|prune)'
    mutating+='|(npm|pnpm|yarn)[[:space:]]+(i|install|ci|add|remove|rm|run|exec|publish|update|upgrade)|npx[[:space:]]'
    mutating+='|curl[[:space:]].*(-X[[:space:]]*(POST|PUT|PATCH|DELETE)|--request[[:space:]]*(POST|PUT|PATCH|DELETE)|--data|--form|-F[[:space:]]|-T[[:space:]]|--upload-file|-o[[:space:]]|-O([[:space:]]|$)|--output)'
    mutating+='|(^|[[:space:]])curl[[:space:]]+-d([[:space:]]|=)'
    mutating+='|wget[[:space:]].*(--post|--method=(POST|PUT|PATCH|DELETE)|-O[[:space:]]|--output-document)'
    mutating+='|kubectl[[:space:]]+(apply|delete|create|patch|edit|scale|cordon|drain|label|annotate|set|rollout|exec|cp)'
    mutating+='|helm[[:space:]]+(install|upgrade|uninstall|delete|rollback)'
    mutating+='|docker[[:space:]]+(run|rm|rmi|exec|build|push|kill|stop)'
    mutating+='|systemctl([[:space:]]+-[^[:space:]]+)*[[:space:]]+(start|stop|restart|enable|disable|mask|unmask|reload)'
    mutating+='|crontab[[:space:]]'

    if printf '%s' "$cmd" | grep -qiE "$mutating"; then
      deny "deferred is read-only: this Bash command appears to mutate state and is blocked."
    fi
    ;;
esac
exit 0
