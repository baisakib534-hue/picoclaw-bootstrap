# picoclaw-bootstrap

Self-healing boot for the PicoClaw agent on Render. The PicoClaw service runs on a free Render plan with no persistent disk, so every container restart wipes the agent workspace. This repo makes the service restore itself at boot — no manual restore step.

## How it works

- `bootstrap.sh` — POSIX sh, fail-open. At container start it installs `curl` / `gcompat` / `nodejs` if missing, pulls every row of the Supabase `agent_files` table using `$SUPABASE_URL` + `$SUPABASE_SERVICE_KEY` from the environment (never hardcoded, never printed), and writes the workspace files (SOUL, skills, tools, configs, crons, state) to `$HOME/.picoclaw/workspace`. On any error it still exits 0 so the launcher starts.
- `entrypoint.sh` — runs `bootstrap.sh`, restores the launcher config and secrets (see below), then starts the launcher exactly as the stock image does (`picoclaw-launcher -console -public -no-browser`). v2 (2026-11-17): the launcher runs in the background and a SOUL guard watches the workspace for the life of the container — the launcher's first-run initialisation overwrites the restored SOUL.md with its 351-byte default, so whenever SOUL.md is missing or smaller than 1,000 bytes the guard re-runs `bootstrap.sh` so the full restored SOUL (and workspace file set) wins. A healthy SOUL is never touched. v3 (2026-11-27): also restores `/root/.picoclaw/config.json` (model, Telegram, max_tokens) from the Supabase snapshot row `config/launcher-config.json` (already in the workspace after bootstrap), re-checks it 20s after launch and restarts the launcher once if its init overwrote it, keeps a config guard alongside the SOUL guard, and auto-starts the gateway via the launcher's own API (`POST /api/process/start` on localhost:18800) with retries — no manual "Start Gateway" after a restart/redeploy. The deploy log proves each step ("restored launcher config.json", "gateway auto-start", "gateway status"). v3.1 (2026-11-27): the v3 test showed the launcher keeps API keys/tokens in `.security.yml`, NOT in `config.json` — so v3.1 also restores `/root/.picoclaw/.security.yml` (chmod 600) from the Supabase snapshot row `config/security.yml`, and if the launcher API keeps refusing auto-start (`{"error":"unauthorized"}` — it needs a dashboard session), the entrypoint falls back to starting the gateway binary directly (`picoclaw gateway`) and logs its health check.
- `Dockerfile` — builds on the stock image (`docker.io/sipeed/picoclaw:launcher`), copies in `bootstrap.sh` and `entrypoint.sh`, and sets the entrypoint. No start-command trickery is needed: Render's Docker Command cannot chain shell commands — it execs the first word directly, with no shell, so `sh -c "..."` wrappers and `;` chains both fail there.
- `.github/workflows/docker.yml` — on every push to `main` that touches these files, builds the image and pushes it to GHCR as `ghcr.io/baisakib534-hue/picoclaw-bootstrap:latest` (public).

## Render setup

- Service: `picoclaw` (srv-dbsr2nu1egvs73ekp660), image `ghcr.io/baisakib534-hue/picoclaw-bootstrap:latest`, Docker Command empty (the image entrypoint runs).
- Environment variables (persist across restarts): `SUPABASE_URL`, `SUPABASE_SERVICE_KEY`, `BOOTSTRAP_URL` (raw URL of this repo's `bootstrap.sh`), `TELEGRAM_BOT_TOKEN`.
- Deploy logs show `bootstrap: wrote 29 files to /root/.picoclaw/workspace` then `bootstrap: restore complete` when the restore runs.

## What does NOT survive a redeploy (known limits)

- The agent chat history. Everything else survives — see below.

## What DOES survive (v3)

- The workspace (SOUL, skills, tools, configs, crons, state) — restored by `bootstrap.sh` from Supabase (proven 2026-11-27: redeploy log "wrote 32 files", "restored SOUL.md (16032 bytes)").
- The launcher's own model config — restored by `entrypoint.sh` v3 from the Supabase snapshot row `config/launcher-config.json` (16,025 bytes, captured 2026-11-27 from the dashboard's Raw Config; no masked fields; `max_tokens` is 0 = no cap, per the owner's order). **Keep the snapshot current:** whenever the model, Telegram, or any launcher setting changes, re-capture Raw Config into that Supabase row (dashboard → Raw Config → Supabase Table Editor, `agent_files`, update the row) — otherwise the next redeploy restores the older snapshot.
- The secrets (FreeLLMAPI key + Telegram token) — restored by `entrypoint.sh` v3.1+ from the Supabase snapshot row `config/security.yml` (204 bytes, corrected 2026-11-27; YAML with `model_list.freellmapi.api_keys` + `channel_list.telegram.settings.token`). The launcher reads `.security.yml` at startup and it takes precedence over `config.json`. **The token path matters:** the v3.1 test proved `channels.telegram.token` is silently ignored — the correct path is `channel_list.telegram.settings.token`. **Keep this snapshot current too:** whenever a key or the token is rotated, update that Supabase row with the new values — otherwise the next redeploy restores the old key/token. v3.3 guards the restore: a snapshot whose indentation is broken (settings at the wrong level — the exact mangling that broke the v3.2 test) is skipped, never applied.
- The gateway starts itself — `entrypoint.sh` v3.2 calls the launcher's Process API after boot; if the API refuses, it checks the gateway health endpoint first (the launcher starts the gateway on boot itself, so an API "unauthorized" at boot does not mean the gateway is down) and only starts the gateway binary directly if it is actually not running.
- The dashboard password — restored by `entrypoint.sh` v3.4+ from the Supabase snapshot row `config/launcher-token.json` (`{"launcher_token": "<password>"}`), written to `/root/.picoclaw/launcher-config.json` (chmod 600) before the launcher starts. The launcher's built-in migration (0.3.1, `MigrateLegacyLauncherToken`) turns the token into the dashboard password at first boot, then removes it from the live file. **The token belongs ONLY in `launcher-config.json`:** the v3.4 test proved that putting it into `config.json` breaks the whole config — the core config loader rejects unknown fields and the gateway never starts (live service went down 2026-11-27, restored by removing the field and redeploying). **Keep this row current:** if the dashboard password is changed via the UI, update the row too, or the next redeploy resets it to the row's value.
- Render routing — the picoclaw service MUST have the `PORT` environment variable set to `18800` (set 2026-11-27; persists across redeploys). Without it, Render may detect the gateway's port 18790 as the primary port and route the public URL to the gateway (which answers 404) instead of the launcher dashboard.

## What DOES survive (workspace config files)

The model API keys and the Telegram token live inside the workspace, so
the bootstrap restore covers them — provided their rows exist in
Supabase `agent_files` (the agent syncs them there):

- `config/providers.json` — custom model API keys (freellmapi, Gemini, 9router).
- `config/telegram.json` — the Telegram bot token.
- `config/data-apis.json` — other keys (CoinMarketCap, Finnhub, Binance, Supabase).

## Revert

To go back to the stock image: in the Render dashboard, Settings → Image → Update Source → set the Image URL to `docker.io/sipeed/picoclaw:launcher` and leave the Docker Command empty. The service then runs the stock image with no bootstrap.
