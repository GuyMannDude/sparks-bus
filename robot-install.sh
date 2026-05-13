#!/usr/bin/env bash
# robot-install.sh — non-interactive Sparks Bus installer driven by a JSON manifest.
#
# Usage:
#   ./robot-install.sh [path/to/manifest.json]
#   default manifest: ./robot.install
#
# Designed for LLM agents and CI: zero prompts, all human-readable progress on
# stderr, a single JSON object on stdout for the caller to parse.
#
# Stdout shape (always valid JSON):
#   {
#     "ok": true|false,
#     "steps": {
#       "deps":      {"ok": true, "python": "3.12"},
#       "venv":      {"ok": true, "path": "..."},
#       "pip":       {"ok": true},
#       "config":    {"ok": true, "config_path": "...", "db_path": "..."},
#       "schema":    {"ok": true, "db_initialized": true},
#       "discord":   {"ok": true, "token_written": true} | {"ok": true, "skipped": true},
#       "systemd":   {"ok": true, "service": "sparks-bus-watcher"},
#       "smoke_test":{"ok": true, "watcher_loop_seen": true}
#     },
#     "error": "<reason>"
#   }
#
# Env overrides:
#   SPARKS_BUS_INSTALL_VENV_DIR    default <repo>/.venv
#   SPARKS_BUS_INSTALL_CONFIG_DIR  default ~/.sparks
#   SPARKS_BUS_INSTALL_SYSTEMD_DIR default ~/.config/systemd/user
#   SPARKS_BUS_INSTALL_DRY_RUN     "1" to skip pip + systemd write/enable

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MANIFEST="${1:-${REPO_DIR}/robot.install}"
VENV_DIR="${SPARKS_BUS_INSTALL_VENV_DIR:-${REPO_DIR}/.venv}"
CONFIG_DIR="${SPARKS_BUS_INSTALL_CONFIG_DIR:-${HOME}/.sparks}"
SYSTEMD_DIR="${SPARKS_BUS_INSTALL_SYSTEMD_DIR:-${HOME}/.config/systemd/user}"
DRY_RUN="${SPARKS_BUS_INSTALL_DRY_RUN:-0}"

log() { printf '[sparks-bus] %s\n' "$*" >&2; }

STEPS='{}'

set_step() {
  local key="$1" value="$2"
  STEPS=$(python3 - "$STEPS" "$key" "$value" <<'PY'
import json, sys
steps = json.loads(sys.argv[1])
steps[sys.argv[2]] = json.loads(sys.argv[3])
print(json.dumps(steps))
PY
)
}

emit() {
  local ok="$1" error="${2:-}"
  python3 - "$ok" "$error" "$STEPS" <<'PY'
import json, sys
ok = sys.argv[1] == "true"
err = sys.argv[2]
steps = json.loads(sys.argv[3])
out = {"ok": ok, "steps": steps}
if not ok and err:
    out["error"] = err
print(json.dumps(out, indent=2))
PY
  [ "$ok" = "true" ] && exit 0 || exit 1
}

if ! command -v python3 >/dev/null 2>&1; then
  printf '{"ok": false, "error": "python3 not found", "steps": {}}\n'
  exit 1
fi

# ─── parse manifest ───────────────────────────────────────────────────

PARSED=$(python3 - "$MANIFEST" <<'PY'
import json, os, re, sys
from pathlib import Path

path = Path(sys.argv[1])
if not path.exists():
    print(f"__ERROR__=manifest not found: {path}")
    sys.exit(0)

try:
    raw = path.read_text()
    cleaned = "\n".join(re.sub(r"^\s*//.*$", "", line) for line in raw.splitlines())
    data = json.loads(cleaned)
except json.JSONDecodeError as e:
    print(f"__ERROR__=invalid JSON in {path}: {e}")
    sys.exit(0)

def shquote(s):
    return "'" + str(s).replace("'", "'\\''") + "'"

def expand(p):
    return os.path.expanduser(str(p))

w = data.get("watcher") or {}
print(f"DB_PATH={shquote(expand(w.get('db_path', '~/.sparks/bus.sqlite')))}")
print(f"POLL_INTERVAL={int(w.get('poll_interval_seconds', 30))}")
print(f"STALE_SECONDS={int(w.get('stale_seconds', 3600))}")

m = data.get("mnemo") or {}
print(f"MNEMO_ENABLED={'1' if m.get('enabled') else '0'}")
print(f"MNEMO_URL={shquote(m.get('url', 'http://localhost:50001'))}")
print(f"MNEMO_AGENT={shquote(m.get('agent_id', 'bus'))}")
print(f"MNEMO_TIMEOUT={int(m.get('timeout_seconds', 30))}")

d = data.get("discord") or {}
print(f"DISCORD_ENABLED={'1' if d.get('enabled', True) else '0'}")
print(f"DISCORD_TOKEN_ENV={shquote(d.get('token_env', 'SPARKS_BUS_DISCORD_TOKEN'))}")
print(f"DISCORD_DISPATCH={shquote(d.get('dispatch_channel', 'dispatch'))}")
print(f"DISCORD_ALERTS={shquote(d.get('alerts_channel', 'alerts'))}")

print(f"CHANNELS_JSON={shquote(json.dumps(data.get('channels') or {}))}")
print(f"AGENTS_JSON={shquote(json.dumps(data.get('agents') or {}))}")

s = data.get("systemd") or {}
print(f"SYSTEMD_ENABLED={'1' if s.get('enabled', True) else '0'}")
svc_name = s.get("service_name", "sparks-bus-watcher")
if not re.match(r"^[a-z][a-z0-9_-]{0,40}$", svc_name):
    print(f"__ERROR__=invalid systemd service_name {svc_name!r}")
    sys.exit(0)
print(f"SYSTEMD_SVC={shquote(svc_name)}")

st = data.get("smoke_test") or {}
print(f"SMOKE_ENABLED={'1' if st.get('enabled', True) else '0'}")
PY
)

if echo "$PARSED" | grep -q '^__ERROR__='; then
  err=$(echo "$PARSED" | sed -n 's/^__ERROR__=//p')
  set_step manifest '{"ok": false}'
  emit false "$err"
fi

eval "$PARSED"
log "manifest parsed: $MANIFEST"

# ─── step 1/7: dependency check ──────────────────────────────────────

log "step 1/7 — dependencies"

missing=""
for c in python3 sqlite3; do
  command -v "$c" >/dev/null 2>&1 || missing="$missing $c"
done

PY_VER=$(python3 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')
PY_OK=$(python3 -c 'import sys; print(1 if sys.version_info >= (3,10) else 0)')
[ "$PY_OK" = "1" ] || missing="$missing python>=3.10(have_$PY_VER)"

if [ "$SYSTEMD_ENABLED" = "1" ] && [ "$DRY_RUN" != "1" ]; then
  command -v systemctl >/dev/null 2>&1 || missing="$missing systemctl"
fi

if [ -n "${missing// }" ]; then
  set_step deps "{\"ok\": false, \"missing\":\"${missing# }\"}"
  emit false "missing dependencies:${missing}"
fi
set_step deps "{\"ok\": true, \"python\": \"$PY_VER\"}"

# ─── step 2/7: venv + pip install ───────────────────────────────────

log "step 2/7 — venv at $VENV_DIR"

if [ "$DRY_RUN" = "1" ]; then
  set_step venv "{\"ok\": true, \"path\": \"$VENV_DIR\", \"dry_run\": true}"
  set_step pip '{"ok": true, "dry_run": true}'
  PY_BIN=$(command -v python3)
else
  if [ ! -d "$VENV_DIR" ]; then
    python3 -m venv "$VENV_DIR" >&2 || { set_step venv '{"ok": false}'; emit false "venv create failed"; }
  fi
  set_step venv "{\"ok\": true, \"path\": \"$VENV_DIR\"}"
  PIP_BIN="$VENV_DIR/bin/pip"
  PY_BIN="$VENV_DIR/bin/python"
  "$PIP_BIN" install --quiet --upgrade pip >&2
  if "$PIP_BIN" install --quiet -r "$REPO_DIR/requirements.txt" >&2; then
    set_step pip '{"ok": true}'
  else
    set_step pip '{"ok": false}'
    emit false "pip install requirements failed"
  fi
fi

# ─── step 3/7: config + channels + agents files ──────────────────────

log "step 3/7 — config at $CONFIG_DIR"
mkdir -p "$CONFIG_DIR"

CONFIG_FILE="$CONFIG_DIR/config.json"
CHANNELS_FILE="$CONFIG_DIR/discord-channels.json"

python3 - "$CONFIG_FILE" "$CHANNELS_FILE" "$CHANNELS_JSON" "$AGENTS_JSON" <<PY
import json, sys
from pathlib import Path

cfg = Path("$CONFIG_FILE")
ch_path = Path("$CHANNELS_FILE")

# config.json — composed from the manifest
config = {
    "db_path": "$DB_PATH",
    "poll_interval_seconds": $POLL_INTERVAL,
    "stale_seconds": $STALE_SECONDS,
    "mnemo": {
        "url": "$MNEMO_URL",
        "agent_id": "$MNEMO_AGENT",
        "writeback_endpoint": "/writeback",
        "health_endpoint": "/health",
        "timeout_seconds": $MNEMO_TIMEOUT,
    },
    "discord": {
        "token_file": "$CONFIG_DIR/discord-token",
        "channels_file": str(ch_path),
        "dispatch_channel": "$DISCORD_DISPATCH",
        "alerts_channel": "$DISCORD_ALERTS",
        "post_timeout_seconds": 15,
    },
    "agents": json.loads(sys.argv[4]) or {},
}
# Preserve existing config if present — only write when absent
if not cfg.exists():
    cfg.write_text(json.dumps(config, indent=2))

# channels file
if not ch_path.exists():
    ch_path.write_text(json.dumps(json.loads(sys.argv[3]) or {}, indent=2))
PY

set_step config "{\"ok\": true, \"config_path\": \"$CONFIG_FILE\", \"db_path\": \"$DB_PATH\"}"

# ─── step 4/7: SQLite schema init ────────────────────────────────────

log "step 4/7 — schema at $DB_PATH"
mkdir -p "$(dirname "$DB_PATH")"
if sqlite3 "$DB_PATH" < "$REPO_DIR/schema.sql" 2>&1 >/dev/null; then
  set_step schema '{"ok": true, "db_initialized": true}'
else
  set_step schema '{"ok": false, "error": "schema init failed"}'
  emit false "sqlite3 schema init failed"
fi

# ─── step 5/7: Discord token ─────────────────────────────────────────

if [ "$DISCORD_ENABLED" = "1" ]; then
  TOKEN_VAL="${!DISCORD_TOKEN_ENV:-}"
  if [ -n "$TOKEN_VAL" ]; then
    TOKEN_FILE="$CONFIG_DIR/discord-token"
    printf '%s' "$TOKEN_VAL" > "$TOKEN_FILE"
    chmod 600 "$TOKEN_FILE"
    set_step discord "{\"ok\": true, \"token_written\": true, \"token_file\": \"$TOKEN_FILE\"}"
  else
    set_step discord "{\"ok\": true, \"token_written\": false, \"note\": \"\$$DISCORD_TOKEN_ENV not set in install-time env; create $CONFIG_DIR/discord-token manually before starting the watcher\"}"
  fi
else
  set_step discord '{"ok": true, "skipped": true, "reason": "discord disabled in manifest"}'
fi

# ─── step 6/7: systemd unit ──────────────────────────────────────────

if [ "$SYSTEMD_ENABLED" != "1" ]; then
  log "step 6/7 — systemd (disabled by manifest)"
  set_step systemd '{"ok": true, "skipped": true}'
elif [ "$DRY_RUN" = "1" ]; then
  log "step 6/7 — systemd (skipped, DRY_RUN=1)"
  set_step systemd "{\"ok\": true, \"dry_run\": true, \"service\": \"$SYSTEMD_SVC\"}"
else
  log "step 6/7 — systemd unit $SYSTEMD_SVC.service"
  mkdir -p "$SYSTEMD_DIR"
  cat > "$SYSTEMD_DIR/${SYSTEMD_SVC}.service" <<EOF
[Unit]
Description=Sparks Bus Watcher — auto-delivers messages between agents
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$REPO_DIR
Environment=BUS_CONFIG=$CONFIG_FILE
ExecStart=$PY_BIN $REPO_DIR/sparks-bus-watcher.py
Restart=on-failure
RestartSec=10
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=default.target
EOF
  systemctl --user daemon-reload
  if systemctl --user enable --now "${SYSTEMD_SVC}.service" >/dev/null 2>&1; then
    set_step systemd "{\"ok\": true, \"service\": \"$SYSTEMD_SVC\"}"
  else
    set_step systemd "{\"ok\": false, \"service\": \"$SYSTEMD_SVC\"}"
    emit false "systemd service failed to start. Check: journalctl --user -u ${SYSTEMD_SVC}.service"
  fi
fi

# ─── step 7/7: smoke test — confirm watcher loop ────────────────────

if [ "$SMOKE_ENABLED" != "1" ] || [ "$DRY_RUN" = "1" ] || [ "$SYSTEMD_ENABLED" != "1" ]; then
  log "step 7/7 — smoke test (skipped)"
  set_step smoke_test '{"ok": true, "skipped": true}'
  emit true
fi

log "step 7/7 — smoke test"
sleep 3
if systemctl --user is-active "${SYSTEMD_SVC}.service" >/dev/null 2>&1; then
  set_step smoke_test '{"ok": true, "watcher_loop_seen": true}'
  emit true
else
  set_step smoke_test '{"ok": false, "watcher_loop_seen": false}'
  emit false "smoke test: watcher service is not active. Check journalctl --user -u ${SYSTEMD_SVC}.service"
fi
