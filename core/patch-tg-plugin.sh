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

    if ! python3 - "$target" "$CLAUDE_HOME" <<'PYEOF'
import json, re, sys

path = sys.argv[1]
claude_home = sys.argv[2]
with open(path, "r", encoding="utf-8") as f:
    src = f.read()

MARKER = "// [taskramen:force-restart]"
if MARKER in src:
    sys.exit(0)

ch_literal = json.dumps(claude_home)

def build_block(indent: str) -> str:
    lines = [
        f"{indent}{MARKER} Bypass Claude when an allowFrom-approved sender sends the emergency restart phrase.",
        f"{indent}// Checks access.allowFrom (not just gate()) so open-group members cannot trigger a restart,",
        f"{indent}// reads FORCE_RESTART_TRIGGER live from .env so edits/disabling take effect immediately,",
        f"{indent}// and skips update_ids already handled by monitor.sh's dead-poller fallback.",
        f"{indent}let _trForceRestartRaw: string | undefined = process.env.FORCE_RESTART_TRIGGER",
        f"{indent}try {{",
        f"{indent}  const _trEnvPath = `${{process.env.CLAUDE_HOME || {ch_literal}}}/.env`",
        f"{indent}  const _trEnvText = await Bun.file(_trEnvPath).text()",
        f"{indent}  let _trFound = false",
        f"{indent}  for (const _trLine of _trEnvText.split(/\\r?\\n/)) {{",
        f"{indent}    const _trTrim = _trLine.trim()",
        f"{indent}    if (!_trTrim || _trTrim.startsWith('#')) continue",
        f"{indent}    const _trM = /^(?:export\\s+)?FORCE_RESTART_TRIGGER\\s*=\\s*(.*)$/.exec(_trTrim)",
        f"{indent}    if (!_trM) continue",
        f"{indent}    _trFound = true",
        f"{indent}    let _trVal = _trM[1]!.trim()",
        f"{indent}    if ((_trVal.startsWith(\"'\") && _trVal.endsWith(\"'\")) || (_trVal.startsWith('\"') && _trVal.endsWith('\"'))) {{",
        f"{indent}      _trVal = _trVal.slice(1, -1)",
        f"{indent}    }} else {{",
        f"{indent}      _trVal = _trVal.replace(/\\s+#.*$/, '').trim()",
        f"{indent}    }}",
        f"{indent}    _trForceRestartRaw = _trVal",
        f"{indent}  }}",
        f"{indent}  if (!_trFound) _trForceRestartRaw = undefined",
        f"{indent}}} catch {{}}",
        f"{indent}const _trForceRestartTrigger = (_trForceRestartRaw === undefined ? 'restartforce321' : _trForceRestartRaw).trim().toLowerCase()",
        f"{indent}if (_trForceRestartTrigger && access.allowFrom.includes(String(ctx.from?.id)) && text.trim().toLowerCase() === _trForceRestartTrigger) {{",
        f"{indent}  let _trHandledId = 0",
        f"{indent}  try {{",
        f"{indent}    _trHandledId = parseInt((await Bun.file('/tmp/claude_force_restart_handled_update_id').text()).trim(), 10) || 0",
        f"{indent}  }} catch {{}}",
        f"{indent}  const _trUpdId = typeof ctx.update?.update_id === 'number' ? ctx.update.update_id : 0",
        f"{indent}  if (_trUpdId > 0 && _trUpdId <= _trHandledId) {{",
        f"{indent}    return",
        f"{indent}  }}",
        f"{indent}  if (_trUpdId > 0) {{",
        f"{indent}    await Bun.write('/tmp/claude_force_restart_handled_update_id', `${{_trUpdId}}\\n`).catch(() => {{}})",
        f"{indent}  }}",
        f"{indent}  await Bun.write('/tmp/claude_force_restart_requested', `${{Date.now()}}\\n`).catch(() => {{}})",
        f"{indent}  await ctx.reply('⚡ Force-restart command received — handing off to watchdog...').catch(() => {{}})",
        f"{indent}  return",
        f"{indent}}}",
        "",
    ]
    return "\n".join(lines) + "\n"

# Primary anchor: right before permission-reply intercept in handleInbound()
# (after gate(ctx) and `const access = result.access`).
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
