#!/bin/sh
# entrypoint.sh — self-healing container start for the PicoClaw agent.
#
# v3.4 (2026-11-27): restores EVERYTHING on boot, not just the workspace:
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
#       snapshot leaves the gateway with no model and no Telegram.
#       LESSON from the v3.1 test: the token's path in .security.yml is
#       channel_list.telegram.settings.token (NOT channels.telegram.token
#       — that path is silently ignored, the key path model_list.<name>
#       .api_keys works). The snapshot row now uses the correct path.
#   (d) the gateway auto-starts: first via the launcher's own Process
#       API (POST /api/process/start on localhost:18800). LESSON from the
#       v3.1 test: the launcher starts the gateway on boot ITSELF, so the
#       API's {"error":"unauthorized"} (no dashboard password exists yet
#       at boot) does NOT mean the gateway is down — the direct-start
#       fallback in v3.1 only ever hit a port conflict (a gateway was
#       already listening on 18790). v3.2 therefore checks the gateway
#       health endpoint FIRST and only starts the binary directly if the
#       gateway is actually not running.
# (e) the dashboard password, automatically: the launcher's own config
# file ($PICOCLAW_HOME/launcher-config.json) is restored from the
# Supabase snapshot row config/launcher-token.json, which holds
# {"launcher_token": "<password>"}. The launcher's built-in migration
# (0.3.1, MigrateLegacyLauncherToken) turns that token into the
# dashboard password at first boot, then removes it from the live
# file. LESSON from the v3.4 test: the token belongs ONLY in
# launcher-config.json — putting it into config.json breaks EVERYTHING,
# because the core config loader rejects unknown fields and the gateway
# never starts (live service went down 2026-11-27 23:19, restored by
# removing the field and redeploying). The Supabase row keeps the token
# for the next redeploy; if the dashboard password is ever changed via
# the UI, the row must be updated too or the next redeploy resets it.
# Render note: the service MUST have the PORT environment variable set
# to 18800, or Render may detect the gateway's port 18790 as the primary
# port and route the public URL to the gateway (404) instead of the
# launcher dashboard. PORT=18800 was set on the picoclaw service on
# 2026-11-27 and persists across redeploys.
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
  # Sanity check: must look like our snapshot (model key + telegram token
  # under channel_list.<name>.settings.token).
  if ! grep -q 'freellmapi' "$SECURITY_SNAPSHOT" 2>/dev/null || ! grep -q 'channel_list' "$SECURITY_SNAPSHOT" 2>/dev/null || ! grep -q 'settings' "$SECURITY_SNAPSHOT" 2>/dev/null || ! grep -q 'api_keys' "$SECURITY_SNAPSHOT" 2>/dev/null; then
    echo "bootstrap: snapshot config/security.yml does not look like our secrets file; skipping" >&2
    return 0
  fi
  # Structural check: reject the known-bad shape from the v3.2 test, where
  # a mangled write put "settings:" at the same level as "telegram:" (and
  # "token:" at column 0). That shape makes the loader create a bogus
  # channel literally named "settings", which breaks the whole config.
  # Valid shapes have settings at 4 spaces with token at 6, or the flat
  # token directly under the channel name — neither has these lines.
  if grep -q '^  settings:' "$SECURITY_SNAPSHOT" 2>/dev/null || grep -q '^token:' "$SECURITY_SNAPSHOT" 2>/dev/null; then
    echo "bootstrap: snapshot config/security.yml has broken indentation (settings/token at wrong level); skipping" >&2
    return 0
  fi
  mkdir -p "$PICOCLAW_HOME"
  cp "$SECURITY_SNAPSHOT" "$SECURITY_FILE"
  chmod 600 "$SECURITY_FILE"
  echo "bootstrap: restored .security.yml from Supabase snapshot"
}

# --- Restore the launcher token file (auto dashboard password) ---
# The launcher's own config file is SEPARATE from the core config:
# launcher-config.json holds launcher_token; config.json holds the
# model/Telegram settings. Never mix them (see the v3.4 lesson above).
TOKEN_SNAPSHOT="$WORKSPACE/config/launcher-token.json"
TOKEN_FILE="$PICOCLAW_HOME/launcher-config.json"
restore_launcher_token() {
  if [ ! -f "$TOKEN_SNAPSHOT" ]; then
    echo "bootstrap: no launcher token snapshot in workspace; skipping" >&2
    return 0
  fi
  # Must be valid JSON containing a non-empty launcher_token.
  if ! python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d.get("launcher_token")' "$TOKEN_SNAPSHOT" 2>/dev/null; then
    echo "bootstrap: snapshot config/launcher-token.json is not valid JSON with launcher_token; skipping" >&2
    return 0
  fi
  mkdir -p "$PICOCLAW_HOME"
  cp "$TOKEN_SNAPSHOT" "$TOKEN_FILE"
  chmod 600 "$TOKEN_FILE"
  echo "bootstrap: restored launcher-config.json (launcher_token) from Supabase snapshot"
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
restore_launcher_token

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
# the deploy log proves whether it worked. If the API keeps refusing,
# check the gateway health endpoint FIRST: the launcher starts the
# gateway on boot itself, so "unauthorized" from the API (no dashboard
# password exists yet at boot) does not mean the gateway is down. Only
# start the gateway binary directly if it is actually not running. ---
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
    HEALTH=$(curl -s -m 5 http://127.0.0.1:18790/health 2>/dev/null)
    case "$HEALTH" in
      *'"status":"ok"'*|*'"status": "ok"'*)
        echo "bootstrap: gateway already running (launcher started it on boot); skipping direct start"
        ;;
      *)
        echo "bootstrap: launcher API refused auto-start and gateway is not healthy; trying direct gateway start" >&2
        if command -v picoclaw >/dev/null 2>&1; then
          picoclaw gateway &
          echo "bootstrap: gateway started directly (pid $!)"
          sleep 10
          echo "bootstrap: gateway health: $(curl -s -m 5 http://127.0.0.1:18790/health 2>/dev/null || echo unreachable)"
        else
          echo "bootstrap: gateway auto-start did NOT report running after 3 attempts and no picoclaw binary found; start it from the dashboard" >&2
        fi
        ;;
    esac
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
