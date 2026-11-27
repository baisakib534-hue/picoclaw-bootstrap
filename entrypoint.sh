#!/bin/sh
# entrypoint.sh — self-healing container start for the PicoClaw agent.
#
# v3.1 (2026-11-27): restores EVERYTHING on boot, not just the workspace:
#   (a) workspace files (SOUL, skills, tools, configs, crons, state)
#       from Supabase via bootstrap.sh (v1 behaviour, proven 2026-11-27:
#       redeploy log "wrote 32 files", "restored SOUL.md (16032 bytes)");
#   (b) the launcher's own config (/root/.picoclaw/config.json — model,
#       Telegram, max_tokens) from the Supabase snapshot row
#       config/launcher-config.json, which bootstrap.sh already wrote
#       into the workspace as config/launcher-config.json;
#   (c) the secrets (/root/.picoclaw/.security.yml — FreeLLMAPI key +
#       Telegram token) from the Supabase snapshot row
#       config/security.yml. LESSON from the v3 test (2026-11-27): the
#       launcher keeps secrets in .security.yml, NOT in config.json —
#       config.json has no api_key/token fields at all, so a config-only
#       snapshot leaves the gateway with no model and no Telegram;
#   (d) the gateway auto-starts: first via the launcher's own Process
#       API (POST /api/process/start on localhost:18800); the v3 test
#       showed that API returns {"error":"unauthorized"} without a
#       session, so on repeated failure the entrypoint falls back to
#       starting the gateway binary directly (`picoclaw gateway`) and
#       logs its health check — no manual "Start Gateway" after a
#       restart/redeploy either way.
# The dashboard password still cannot be restored automatically
# (launcher-auth.db lives outside the workspace and the agent cannot
# read it out); it is re-set once on /launcher-setup after a redeploy.
# FAIL-OPEN throughout: a restore failure must never stop the launcher.
set +e

WORKSPACE="${WORKSPACE:-$HOME/.picoclaw/workspace}"
PICOCLAW_HOME="${PICOCLAW_HOME:-$HOME/.picoclaw}"
SOUL="$WORKSPACE/SOUL.md"
SNAPSHOT="$WORKSPACE/config/launcher-config.json"
LAUNCHER_CONFIG="$PICOCLAW_HOME/config.json"
SECURITY_SNAPSHOT="$WORKSPACE/config/security.yml"
SECURITY_FILE="$PICOCLAW_HOME/.security.yml"

# --- Restore the launcher config from the Supabase snapshot (in workspace) ---
restore_launcher_config() {
  if [ ! -f "$SNAPSHOT" ]; then
    echo "bootstrap: no launcher config snapshot in workspace; skipping" >&2
    return 0
  fi
  # Validate JSON before trusting it (python3 is baked into the image).
  if ! python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$SNAPSHOT" 2>/dev/null; then
    echo "bootstrap: snapshot config/launcher-config.json is not valid JSON; skipping" >&2
    return 0
  fi
  mkdir -p "$PICOCLAW_HOME"
  cp "$SNAPSHOT" "$LAUNCHER_CONFIG"
  echo "bootstrap: restored launcher config.json from Supabase snapshot"
}

# --- Restore the secrets file from the Supabase snapshot (in workspace) ---
restore_security_yml() {
  if [ ! -f "$SECURITY_SNAPSHOT" ]; then
    echo "bootstrap: no security snapshot in workspace; skipping" >&2
    return 0
  fi
  # Sanity check: must look like our snapshot (model key + telegram token).
  if ! grep -q 'freellmapi' "$SECURITY_SNAPSHOT" 2>/dev/null || ! grep -q 'telegram' "$SECURITY_SNAPSHOT" 2>/dev/null || ! grep -q 'api_keys' "$SECURITY_SNAPSHOT" 2>/dev/null; then
    echo "bootstrap: snapshot config/security.yml does not look like our secrets file; skipping" >&2
    return 0
  fi
  mkdir -p "$PICOCLAW_HOME"
  cp "$SECURITY_SNAPSHOT" "$SECURITY_FILE"
  chmod 600 "$SECURITY_FILE"
  echo "bootstrap: restored .security.yml from Supabase snapshot"
}

# --- Does the live launcher config look like ours? (model present) ---
launcher_config_ok() {
  [ -f "$LAUNCHER_CONFIG" ] && grep -q '"freellmapi"' "$LAUNCHER_CONFIG" 2>/dev/null
}

if [ -f /usr/local/bin/bootstrap.sh ]; then
  sh /usr/local/bin/bootstrap.sh || true
fi

restore_launcher_config
restore_security_yml

picoclaw-launcher -console -public -no-browser &
LAUNCHER_PID=$!

# --- First-run check: the launcher's init overwrites workspace SOUL.md
# with its 351-byte default; it may do the same to config.json. If the
# live config lost our model shortly after start, restore it and restart
# the launcher ONCE so it boots with the right config. ---
(
  sleep 20
  if kill -0 "$LAUNCHER_PID" 2>/dev/null && ! launcher_config_ok; then
    echo "bootstrap: launcher init overwrote config.json; restoring snapshot and restarting launcher once"
    restore_launcher_config
    restore_security_yml
    kill "$LAUNCHER_PID" 2>/dev/null
    sleep 3
    picoclaw-launcher -console -public -no-browser &
    LAUNCHER_PID=$!
    echo "bootstrap: launcher restarted with restored config (new PID $LAUNCHER_PID)"
  fi
) &

# --- Gateway auto-start: ask the launcher to start its gateway once it
# answers on :18800. Retries a few times; logs whatever the API says so
# the deploy log proves whether it worked. If the API keeps refusing
# (it returns {"error":"unauthorized"} without a dashboard session),
# fall back to starting the gateway binary directly. ---
(
  started=""
  i=0
  while [ "$i" -lt 30 ]; do
    if curl -s -m 5 -o /dev/null "http://127.0.0.1:18800/api/process/status" 2>/dev/null; then
      break
    fi
    i=$((i + 1))
    sleep 2
  done
  tries=0
  while [ "$tries" -lt 3 ]; do
    RESP=$(curl -s -m 10 -X POST "http://127.0.0.1:18800/api/process/start" 2>/dev/null)
    echo "bootstrap: gateway auto-start attempt $((tries + 1)): $RESP"
    sleep 5
    STATUS=$(curl -s -m 5 "http://127.0.0.1:18800/api/process/status" 2>/dev/null)
    echo "bootstrap: gateway status: $STATUS"
    case "$STATUS" in
      *'"process_status": "running"'*|*'"process_status":"running"'*)
        started="yes"
        break
        ;;
    esac
    tries=$((tries + 1))
    sleep 10
  done
  if [ -z "$started" ]; then
    echo "bootstrap: launcher API refused auto-start; trying direct gateway start" >&2
    if command -v picoclaw >/dev/null 2>&1; then
      picoclaw gateway &
      echo "bootstrap: gateway started directly (pid $!)"
      sleep 10
      echo "bootstrap: gateway health: $(curl -s -m 5 http://127.0.0.1:18790/health 2>/dev/null || echo unreachable)"
    else
      echo "bootstrap: gateway auto-start did NOT report running after 3 attempts and no picoclaw binary found; start it from the dashboard" >&2
    fi
  fi
) &

# Background SOUL + config + secrets guard: fast checks while first-run
# init runs, then a once-a-minute check for the rest of the container's
# life. A re-apply is logged; healthy files are left alone.
(
  checks=0
  while kill -0 "$LAUNCHER_PID" 2>/dev/null; do
    SIZE=0
    if [ -f "$SOUL" ]; then
      SIZE=$(wc -c < "$SOUL" 2>/dev/null || echo 0)
    fi
    if [ "$SIZE" -lt 1000 ]; then
      echo "bootstrap-guard: SOUL.md is $SIZE bytes (launcher default); re-applying workspace"
      sh /usr/local/bin/bootstrap.sh || true
      echo "bootstrap-guard: re-apply complete"
    fi
    if ! launcher_config_ok; then
      echo "bootstrap-guard: launcher config.json lost our model; restoring snapshot"
      restore_launcher_config
      echo "bootstrap-guard: launcher config restore complete"
    fi
    if [ -f "$SECURITY_SNAPSHOT" ] && [ ! -f "$SECURITY_FILE" ]; then
      echo "bootstrap-guard: .security.yml missing; restoring snapshot"
      restore_security_yml
    fi
    checks=$((checks + 1))
    # First 3 minutes: check every 5s (first-run init window).
    # Afterwards: check every 60s.
    if [ "$checks" -lt 36 ]; then
      sleep 5
    else
      sleep 60
    fi
  done
) &

wait $LAUNCHER_PID
