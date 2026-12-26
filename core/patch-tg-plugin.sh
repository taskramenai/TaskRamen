#!/bin/bash

# TaskRamen.ai
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Jobs Jolt Private Limited (TaskRamen.ai)

# core/patch-tg-plugin.sh — Idempotently patch Anthropic's cached Telegram
# channel plugin (server.ts) so an emergency trigger phrase (default:
# "restartforce321", overridable via FORCE_RESTART_TRIGGER in .env; empty
# disables) is intercepted right inside the independent Bun poller process,
# AFTER gate(ctx) verifies allowFrom, and writes /tmp/claude_force_restart_requested
# for monitor.sh to execute `core/restart.sh all` — completely bypassing Claude.
#
# Safe by construction:
#   - Idempotent: checks for the `// [taskramen:force-restart]` marker first.
#   - Preserves an untouched backup (server.ts.orig) before modifying.
#   - Verifies TypeScript syntax with `bun build --no-bundle` when bun is
#     available, rolling back automatically on any parse failure.
#   - If upstream server.ts changes and no known anchor matches, leaves the
#     file untouched and exits non-zero (callers treat as non-fatal).
#
# Usage:
#   core/patch-tg-plugin.sh                 # patch all cached telegram server.ts
#   core/patch-tg-plugin.sh /path/server.ts # patch a single explicit file

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLAUDE_HOME="${CLAUDE_HOME:-$(dirname "$SCRIPT_DIR")}"
HOME="${HOME:-$(dirname "$CLAUDE_HOME")}"

MARKER="// [taskramen:force-restart]"

_find_bun() {
    if command -v bun >/dev/null 2>&1; then
        command -v bun
    elif [[ -x "$HOME/.bun/bin/bun" ]]; then
        echo "$HOME/.bun/bin/bun"
    fi
}

_patch_one() {
    local target="$1"
    [[ -f "$target" ]] || return 1

    if grep -qF "$MARKER" "$target" 2>/dev/null; then
        return 0
    fi

    local pre_copy
    pre_copy=$(mktemp) || return 1
    cp "$target" "$pre_copy" || { rm -f "$pre_copy"; return 1; }

    # Keep a permanent clean upstream backup on first patch.
    if [[ ! -f "${target}.orig" ]]; then
        cp "$target" "${target}.orig" 2>/dev/null || true
    fi

    if ! python3 - "$target" <<'PYEOF'
import re, sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    src = f.read()

MARKER = "// [taskramen:force-restart]"
if MARKER in src:
    sys.exit(0)

def build_block(indent: str) -> str:
    lines = [
        f"{indent}{MARKER} Bypass Claude when the user sends the emergency restart phrase.",
        f"{indent}// Runs after gate(ctx), so only allowFrom-approved senders can trigger it.",
        f"{indent}const _trForceRestartRaw = process.env.FORCE_RESTART_TRIGGER",
        f"{indent}const _trForceRestartTrigger = (_trForceRestartRaw === undefined ? 'restartforce321' : _trForceRestartRaw).trim().toLowerCase()",
        f"{indent}if (_trForceRestartTrigger && text.trim().toLowerCase() === _trForceRestartTrigger) {{",
        f"{indent}  await Bun.write('/tmp/claude_force_restart_requested', `${{Date.now()}}\\n`).catch(() => {{}})",
        f"{indent}  await ctx.reply('⚡ Force-restart command received — handing off to watchdog...').catch(() => {{}})",
        f"{indent}  return",
        f"{indent}}}",
        "",
    ]
    return "\n".join(lines) + "\n"

# Primary anchor: right before permission-reply intercept in handleInbound()
# (after gate(ctx) has already dropped any non-allowlisted sender).
m = re.search(r'^([ \t]*)const permMatch = PERMISSION_REPLY_RE\.exec\(text\)[ \t]*$', src, re.MULTILINE)
if m:
    block = build_block(m.group(1))
    patched = src[:m.start()] + block + src[m.start():]
else:
    # Fallback anchor: right after msgId binding inside handleInbound().
    m2 = re.search(r'^([ \t]*)const msgId = ctx\.message\?\.message_id[ \t]*\r?\n', src, re.MULTILINE)
    if not m2:
        sys.stderr.write(f"[patch-tg-plugin] WARNING: known handleInbound anchor not found in {path}; leaving untouched.\n")
        sys.exit(2)
    block = "\n" + build_block(m2.group(1))
    patched = src[:m2.end()] + block + src[m2.end():]

with open(path, "w", encoding="utf-8") as f:
    f.write(patched)
PYEOF
    then
        cp "$pre_copy" "$target" 2>/dev/null || true
        rm -f "$pre_copy"
        return 1
    fi

    # Verify TypeScript syntax with bun when available; roll back on error.
    local bun_bin
    bun_bin=$(_find_bun)
    if [[ -n "$bun_bin" ]]; then
        if ! "$bun_bin" build --no-bundle --target=bun "$target" --outfile=/dev/null >/dev/null 2>&1; then
            echo "[patch-tg-plugin] ERROR: syntax verification failed on $target — rolling back" >&2
            cp "$pre_copy" "$target" 2>/dev/null || true
            rm -f "$pre_copy"
            return 1
        fi
    fi

    rm -f "$pre_copy"
    echo "[patch-tg-plugin] Patched $target with force-restart intercept" >&2
    return 0
}

targets=()
if [[ "$#" -gt 0 ]]; then
    targets=("$@")
else
    shopt -s nullglob
    for f in \
        "$HOME/.claude/plugins/cache/claude-plugins-official/telegram"/*/server.ts \
        "$CLAUDE_HOME/.claude/plugins/cache/claude-plugins-official/telegram"/*/server.ts; do
        targets+=("$f")
    done
    shopt -u nullglob
fi

if [[ "${#targets[@]}" -eq 0 ]]; then
    exit 0
fi

# Deduplicate symlinked paths (in container mode ~/.claude points to $CLAUDE_HOME/.claude).
declare -A seen=()
rc=0
for f in "${targets[@]}"; do
    real=$(realpath "$f" 2>/dev/null || echo "$f")
    [[ -n "${seen[$real]:-}" ]] && continue
    seen[$real]=1
    _patch_one "$f" || rc=1
done

exit "$rc"
