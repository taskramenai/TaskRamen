# TaskRamen.ai
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Jobs Jolt Private Limited (TaskRamen.ai)

import json, os, re, time, subprocess, requests

CLAUDE_HOME = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
dotenv_path = os.path.join(CLAUDE_HOME, '.env')
HOME_DIR = os.environ.get('HOME') or os.path.dirname(CLAUDE_HOME)
ACCESS_JSON_PATH = os.path.join(HOME_DIR, '.claude', 'channels', 'telegram', 'access.json')
FORCE_RESTART_FLAG = os.environ.get('FORCE_RESTART_FLAG', '/tmp/claude_force_restart_requested')
FORCE_RESTART_HANDLED_FILE = os.environ.get('FORCE_RESTART_HANDLED_FILE', '/tmp/claude_force_restart_handled_update_id')


def _unquote_env_val(raw: str) -> str:
    val = raw.strip()
    if len(val) >= 2 and ((val[0] == "'" and val[-1] == "'") or (val[0] == '"' and val[-1] == '"')):
        return val[1:-1]
    return re.sub(r'\s+#.*$', '', val).strip()


def _read_force_restart_trigger() -> str:
    """Read FORCE_RESTART_TRIGGER live from .env (default 'restartforce321'; empty disables)."""
    found = False
    raw = os.environ.get('FORCE_RESTART_TRIGGER')
    try:
        with open(dotenv_path, 'r', encoding='utf-8') as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith('#'):
                    continue
                if line.startswith('export '):
                    line = line[7:].strip()
                if '=' not in line:
                    continue
                k, v = line.split('=', 1)
                if k.strip() == 'FORCE_RESTART_TRIGGER':
                    found = True
                    raw = _unquote_env_val(v)
        if not found:
            raw = None
    except OSError:
        pass
    if raw is None:
        return 'restartforce321'
    return raw.strip().lower()


def _sender_allowed(msg: dict, chat_id_str: str) -> bool:
    """Require main access.allowFrom membership when configured (blocks open-group members)."""
    sender_id = str((msg.get('from') or {}).get('id', '')).strip()
    try:
        with open(ACCESS_JSON_PATH, 'r', encoding='utf-8') as f:
            allow = json.load(f).get('allowFrom') or []
        allow_set = {str(x).strip() for x in allow if str(x).strip()}
        if allow_set:
            return bool(sender_id) and sender_id in allow_set
    except Exception:
        pass
    # Fallback when access.json is absent/empty: allow DMs (positive chat_id == sender_id).
    return bool(sender_id) and sender_id == chat_id_str


def _handle_force_restart_if_matched(update: dict, msg: dict, text: str, chat_id_str: str) -> bool:
    trigger = _read_force_restart_trigger()
    if not trigger or text.strip().lower() != trigger:
        return False
    if not _sender_allowed(msg, chat_id_str):
        return False
    upd_id = update.get('update_id', 0)
    handled_id = 0
    try:
        with open(FORCE_RESTART_HANDLED_FILE, 'r', encoding='utf-8') as f:
            handled_id = int(f.read().strip() or '0')
    except Exception:
        handled_id = 0
    if isinstance(upd_id, int) and upd_id > 0 and upd_id <= handled_id:
        return True
    try:
        if isinstance(upd_id, int) and upd_id > 0:
            with open(FORCE_RESTART_HANDLED_FILE, 'w', encoding='utf-8') as f:
                f.write(f'{upd_id}\n')
        with open(FORCE_RESTART_FLAG, 'w', encoding='utf-8') as f:
            f.write(f'{int(time.time())}\n')
    except OSError:
        pass
    try:
        requests.post(
            f"https://api.telegram.org/bot{TOKEN}/sendMessage",
            data={'chat_id': chat_id_str, 'text': '⚡ Force-restart command received — handing off to watchdog...'},
            timeout=10,
        )
    except Exception:
        pass
    return True


with open(dotenv_path) as f:
    for line in f:
        line = line.strip()
        # Tolerate malformed lines (no '='): a stray word in .env must not
        # crash-loop the whole Telegram bridge at startup.
        if line and not line.startswith('#') and '=' in line:
            key, val = line.split('=', 1)
            os.environ[key.strip()] = _unquote_env_val(val)

TOKEN = os.environ.get('TELEGRAM_BOT_TOKEN')
CHAT_ID = os.environ.get('TELEGRAM_CHAT_ID')
os.environ['TMUX_TMPDIR'] = '/tmp'

print("🚀 Tmux Telegram Injector (OpenRouter bridge) started...")
offset = 0

while True:
    try:
        # timeout= (client-side) on top of the long-poll timeout=10 query param:
        # without it a stalled connection hangs the poller forever.
        res = requests.get(f"https://api.telegram.org/bot{TOKEN}/getUpdates?offset={offset}&timeout=10", timeout=30).json()

        for update in res.get('result', []):
            if 'message' in update and 'text' in update['message']:
                msg = update['message']
                text = msg['text']
                if str(msg['chat']['id']) != CHAT_ID:
                    offset = update['update_id'] + 1
                    continue

                if _handle_force_restart_if_matched(update, msg, text, str(CHAT_ID)):
                    offset = update['update_id'] + 1
                    continue

                # Format the injection prompt
                prompt = f"[You must reply to this message using telegram MCP not just in chat] [Telegram]: {text}"

                # Try to inject up to 6 times (waiting 3 seconds between tries)
                for _ in range(6):
                    result = subprocess.run(
                        ["/usr/bin/tmux", "-L", "claudebot", "send-keys", "-t", "claudebot", prompt, "C-m"],
                        capture_output=True, text=True
                    )

                    # If tmux is running, the injection succeeds and stderr is empty
                    if "no server running" not in result.stderr:
                        print(f"✅ Successfully injected message: {text[:20]}...")
                        break

                    print("⏳ Tmux not ready yet. Waiting 3 seconds...")
                    time.sleep(3)

            # Always mark the message as read after successfully injecting (or exhausting retries)
            offset = update['update_id'] + 1

    except Exception as e:
        time.sleep(5)
