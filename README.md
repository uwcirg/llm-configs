# llm-configs

GitOps Compose stack for shared LLM access on one MIG slice of an NVIDIA H200. Researchers use a chat UI or an OpenAI-compatible API. They do not get a shell on the host.

A systemd timer on the host runs `git fetch` and `git reset --hard origin/main`, then `docker compose pull` and `docker compose up --detach`. There is no webhook and no push-to-deploy workflow.

```mermaid
flowchart LR
  Internet --> Traefik
  Traefik --> OpenWebUI[Open WebUI]
  Traefik --> Bifrost
  OpenWebUI --> Bifrost
  OpenWebUI --> Ollama
  Bifrost --> Ollama
  OpenWebUI --> Postgres
  Bifrost --> BifrostData[bifrost-data SQLite]
```

Ollama and Postgres publish no host ports. Only Traefik listens on 80 and 443.

Bifrost stores config and request logs in the `bifrost-data` volume (SQLite). Provider and Open WebUI key seeds come from [`bifrost/config.json`](bifrost/config.json); extra virtual keys created in the Bifrost UI persist in that volume.

## PoC only — replace before production

This checkout favors a working default over hardening:

- Postgres superuser is `postgres` with a hard-to-guess default password set in Compose (`p9Kx2mQ7vL4nR8wT`). Still plaintext in git.
- Traefik dashboard Basic Auth is `admin` / `admin`.
- Bifrost dashboard has no password until you create the first admin with `BIFROST_SETUP_TOKEN` from `bifrost.env`.
- Open WebUI chat uses a dedicated Bifrost virtual key (`BIFROST_OPENWEBUI_KEY`). Compose defaults it and Bifrost seeds it from `bifrost/config.json` on boot. Direct API callers create their own keys in the Bifrost Governance UI.
- Open WebUI passwords default to `admin`, `researcher`, and `user` (`WEBUI_ADMIN_PASSWORD`, `RESEARCHER_PASSWORD`, `USER_PASSWORD` in `.env`).
- Nothing here restricts SSH or other host ports.

## What you must set

Host-level values live in the project `.env` (Compose interpolation for DNS and the MIG device). Service-specific settings live in per-service env files.

```bash
cd /opt/llm-configs
cp .env.example .env
cp ollama.env.example ollama.env
cp bifrost.env.example bifrost.env
cp openwebui.env.example openwebui.env
# edit .env: set BASE_DOMAIN and NVIDIA_VISIBLE_DEVICES
# edit bifrost.env: set BIFROST_SETUP_TOKEN (openssl rand -hex 32)
```

| Variable | Example | Purpose |
|----------|---------|---------|
| `BASE_DOMAIN` | `example.org` | Zone for the three public names below |
| `NVIDIA_VISIBLE_DEVICES` | `MIG-xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx` | The one MIG slice this stack may use |

Optional overrides:

- Ollama tuning → [`ollama.env.example`](ollama.env.example)
- Bifrost setup token → [`bifrost.env.example`](bifrost.env.example)
- Open WebUI secret and optional OIDC/SSO → [`openwebui.env.example`](openwebui.env.example)
- `ACME_EMAIL`, `BIFROST_OPENWEBUI_KEY`, Open WebUI passwords → comments in [`.env.example`](.env.example)

App `DATABASE_URL`s are built in Compose from `POSTGRES_USER` / `POSTGRES_PASSWORD`, so they stay aligned with the Postgres service. Override `BIFROST_OPENWEBUI_KEY` in `.env` if you do not want the Compose default; Bifrost seeds that exact key (name `openwebui`) from [`bifrost/config.json`](bifrost/config.json).

### DNS

Create an A, AAAA, or CNAME for each name, aimed at this host:

- `chat.$BASE_DOMAIN` — Open WebUI
- `llm.$BASE_DOMAIN` — Bifrost
- `traefik-dashboard.$BASE_DOMAIN` — Traefik dashboard

Ports 80 and 443 must be reachable from the Internet. Let's Encrypt uses the HTTP-01 challenge. Traefik redirects other HTTP requests to HTTPS. The account email defaults to `cirg-adm@uw.edu`.

### MIG device

```bash
nvidia-smi --list-gpus
```

A sliced GPU lists a `MIG-…` UUID under the physical GPU. Put that UUID in `NVIDIA_VISIBLE_DEVICES`. Compose passes it to the Ollama container as `NVIDIA_VISIBLE_DEVICES` and as the NVIDIA device reservation, so this project stays on that slice.

The host needs Docker Engine, the Compose plugin, and the NVIDIA container toolkit.

## First boot

Clone this repo to `/opt/llm-configs` (the systemd unit uses that path). Copy the env examples above, set `.env` and `BIFROST_SETUP_TOKEN`, then:

```bash
docker compose up --detach
```

Postgres creates database `openwebui` from [`postgres/init/01-databases.sql`](postgres/init/01-databases.sql) the first time the data volume is empty. A `keycloak` database is left commented for later. Init does not run again on an existing volume. Bifrost does not use Postgres; its SQLite files live in `bifrost-data`.

No Ollama models are pulled for you. Model weights persist in the named volume `ollama-models`.

Ollama tuning defaults live in [`ollama.env.example`](ollama.env.example) (`OLLAMA_MAX_LOADED_MODELS`, `OLLAMA_NUM_PARALLEL`, `OLLAMA_MAX_QUEUE`, `OLLAMA_KEEP_ALIVE`, `OLLAMA_FLASH_ATTENTION`).

After Bifrost is up, open `https://llm.$BASE_DOMAIN`, enable password protection, create the first admin, and paste `BIFROST_SETUP_TOKEN`. The token is only checked for that first account.

## Accounts

PoC credentials by service. Open WebUI signup is disabled.

| Service | Where | Login / key | Password / secret | Purpose |
|---------|-------|-------------|-------------------|---------|
| Open WebUI | `https://chat.$BASE_DOMAIN` | `admin@localhost` | `WEBUI_ADMIN_PASSWORD` (default `admin`) | Chat UI admin (users, model pull) |
| Open WebUI | same | `researcher@localhost` | `RESEARCHER_PASSWORD` (default `researcher`) | Chat UI standard user |
| Open WebUI | same | `user@localhost` | `USER_PASSWORD` (default `user`) | Second chat UI user |
| Bifrost | `https://llm.$BASE_DOMAIN` | admin you create | your password + `BIFROST_SETUP_TOKEN` once | Management UI (providers, virtual keys, logs) |
| Bifrost | Open WebUI → Bifrost | Bearer `BIFROST_OPENWEBUI_KEY` | — | Virtual key for Open WebUI chat; seeded from config |
| Bifrost | `https://llm.$BASE_DOMAIN` API | Bearer (your virtual key) | — | Direct OpenAI-compatible REST; create keys in Bifrost Governance |
| Ollama | internal Docker network only | — | — | No public login. Model pull goes through Open WebUI admin; inference goes through Bifrost |

Open WebUI accounts are created only when its user table is empty. An existing `postgres-data` volume keeps the previous `admin@$BASE_DOMAIN` accounts until that volume is recreated.

The Open WebUI admin pulls models in **Admin Settings → Models → Pull a model from Ollama.com**. That request goes straight to Ollama. Bare Ollama ids are hidden from the chat picker so inference does not skip the proxy. After a pull, chat (and `GET /v1/models`) shows the model as `ollama/<tag>`, for example `ollama/llama3.2:latest`. Those calls go to Bifrost with `BIFROST_OPENWEBUI_KEY`.

```bash
curl "https://llm.${BASE_DOMAIN}/v1/chat/completions" \
  --header "Authorization: Bearer ${YOUR_BIFROST_VIRTUAL_KEY}" \
  --header "Content-Type: application/json" \
  --data '{"model":"ollama/llama3.2","messages":[{"role":"user","content":"Hello"}]}'
```

The Traefik dashboard is `https://traefik-dashboard.$BASE_DOMAIN` with Basic Auth `admin` / `admin`.

### Optional Open WebUI SSO (external Keycloak)

SSO is off until you set client credentials and the discovery URL in `openwebui.env`. Local password login stays available either way. Keycloak is not deployed in this stack.

Compose already sets SSO defaults on the Open WebUI service: `ENABLE_OAUTH_SIGNUP`, `ENABLE_OAUTH_ROLE_MANAGEMENT`, `OAUTH_ROLES_CLAIM=realm_access.roles`, `OAUTH_ALLOWED_ROLES=chat-user`, `OAUTH_ADMIN_ROLES=chat-admin`, `OAUTH_PROVIDER_NAME=Keycloak`, `OAUTH_MERGE_ACCOUNTS_BY_EMAIL`, and `OPENID_REDIRECT_URI` (`https://chat.$BASE_DOMAIN/oauth/oidc/callback`). Users whose claim matches neither allowlist are refused; local password accounts are unaffected. Uncomment and fill in [`openwebui.env.example`](openwebui.env.example):

- `OAUTH_CLIENT_ID` / `OAUTH_CLIENT_SECRET` / `OPENID_PROVIDER_URL`

#### Keycloak client and roles

1. Create a confidential OpenID Connect client (for example `llm-chat`).
2. Set the valid redirect URI to `https://chat.$BASE_DOMAIN/oauth/oidc/callback` (same as Compose `OPENID_REDIRECT_URI`).
3. Create realm roles that match the allowlists (for example `chat-user`, `chat-admin`) and assign them to users.
4. Open WebUI reads roles from the **ID token** and **userinfo**, not the access token. Keycloak often puts realm roles only on the access token by default. Add a **User Realm Role** protocol mapper on the client (or its dedicated client scope) with:
   - Token Claim Name: `realm_access.roles` (matches Compose `OAUTH_ROLES_CLAIM`)
   - Multivalued: On
   - Add to ID token: On
   - Add to userinfo: On
5. In the client **Client scopes → Evaluate** screen, pick a test user and confirm **Generated ID token** and **Generated user info** include `realm_access.roles` with the expected role names. Recreate the Open WebUI container after changing `openwebui.env`, then sign out and SSO again.

## systemd timer

The timer tracks `origin/main`. Merge this branch to `main` before enabling it, and keep a remote named `origin`. `.env` and the service `*.env` files are gitignored, so a reset does not delete them.

If the clone is not `/opt/llm-configs`, edit `WorkingDirectory` and `ExecStart` in [`deploy/llm-gitops.service`](deploy/llm-gitops.service) first.

```bash
sudo cp deploy/llm-gitops.service deploy/llm-gitops.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now llm-gitops.timer
```

The timer waits 2 minutes after boot, then runs 5 minutes after each successful start (`OnUnitActiveSec=5min`). Logs go to the journal and to `/var/log/llm-gitops.log`.

```bash
systemctl list-timers llm-gitops.timer
journalctl --unit llm-gitops.service
```

## Rotating the PoC passwords

- **Postgres.** Change `POSTGRES_PASSWORD` in Compose (or set it in the project `.env`). App `DATABASE_URL`s pick up the new value automatically. The init SQL does not contain the password. Changing the variable does not alter a database that already exists. On a live volume, `ALTER USER postgres WITH PASSWORD '…'` inside the container, then recreate the app containers. To start over, remove the `postgres-data` volume (that deletes Open WebUI chat history).
- **Open WebUI.** Change passwords in the admin UI for existing users. `WEBUI_ADMIN_PASSWORD` / `RESEARCHER_PASSWORD` / `USER_PASSWORD` in `.env` apply only on first boot (empty user table / bootstrap create). Rotate `WEBUI_SECRET_KEY` in `openwebui.env`; existing sessions stop working.
- **Bifrost setup token.** Only needed to create the first dashboard admin. After that, manage the admin password in the Bifrost UI. Rotate Open WebUI’s key by setting a new `BIFROST_OPENWEBUI_KEY` in `.env`, then recreating Bifrost and Open WebUI so the seeded key and client match.
- **Bifrost virtual keys.** Create, disable, or rotate researcher keys in the Bifrost Governance UI. They live in `bifrost-data`, not in git.
- **Traefik dashboard.** Generate a new apr1 hash (`openssl passwd --apr1`) and replace the `dashboard-auth` label. In the Compose file write each `$` as `$$`.

## Cutover from LiteLLM

This stack no longer runs LiteLLM. Existing LiteLLM virtual keys and the LiteLLM Postgres tables are not portable.

On a host that previously ran LiteLLM:

1. Copy `bifrost.env.example` to `bifrost.env`, set `BIFROST_SETUP_TOKEN`, and set `BIFROST_OPENWEBUI_KEY` (you may reuse the old Open WebUI key value).
2. Rename `LITELLM_OPENWEBUI_KEY` to `BIFROST_OPENWEBUI_KEY` in the project `.env` if you overrode it.
3. `docker compose up --detach` (or wait for the GitOps timer).
4. Open `https://llm.$BASE_DOMAIN`, create the Bifrost admin with the setup token.
5. Confirm Open WebUI lists `ollama/…` models and chat works.
6. Re-issue researcher API keys in the Bifrost Governance UI.
7. Optionally `DROP DATABASE litellm;` inside Postgres and remove leftover `litellm.env`.

## Not in this iteration

- No Keycloak in this stack. Open WebUI can use an external Keycloak via commented vars in [`openwebui.env.example`](openwebui.env.example). The Postgres init script has a commented `keycloak` database.
- No vLLM. Add a `vllm` provider under `providers` in [`bifrost/config.json`](bifrost/config.json) when that service exists (set `network_config.allow_private_network` and the vLLM base URL).
- No usage guardrails beyond Bifrost’s default governance. Budgets and rate limits are unset; tighten them on each virtual key in the Bifrost UI.
- No firewall rules for SSH or other host ports.
