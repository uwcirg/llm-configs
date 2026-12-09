# llm-configs

GitOps Compose stack for shared LLM access on one MIG slice of an NVIDIA H200. Researchers use a chat UI or an OpenAI-compatible API. They do not get a shell on the host.

A systemd timer on the host runs `git fetch` and `git reset --hard origin/main`, then `docker compose pull` and `docker compose up --detach`. There is no webhook and no push-to-deploy workflow.

```mermaid
flowchart LR
  Internet --> Traefik
  Traefik --> OpenWebUI[Open WebUI]
  Traefik --> Agentgateway
  OpenWebUI --> Agentgateway
  OpenWebUI --> Ollama
  Agentgateway --> Ollama
  CatalogSync[catalog-sync] --> Ollama
  CatalogSync --> CatalogFile[ollama-catalog.json]
  CatalogFile --> Agentgateway
  OpenWebUI --> Postgres
  Agentgateway --> Sqlite[(SQLite)]
```

Ollama and Postgres publish no host ports. Only Traefik listens on 80 and 443.

Agentgateway serves the OpenAI-compatible API and its admin UI on `https://llm.$BASE_DOMAIN` (UI under `/ui`). A small catalog-sync job polls Ollama’s `/api/tags` and writes a model-catalog overlay so `/v1/models` lists pulled models as `ollama/<tag>`.

## PoC only — replace before production

This checkout favors a working default over hardening:

- Postgres superuser is `postgres` with a hard-to-guess default password set in Compose (`p9Kx2mQ7vL4nR8wT`). Still plaintext in git.
- Traefik dashboard Basic Auth is `admin` / `admin`.
- Agentgateway UI Basic Auth defaults to `admin` / `admin` (`AGENTGATEWAY_UI_USER` / `AGENTGATEWAY_UI_PASSWORD` in `.env`; hashed into `/data/htpasswd` by `agentgateway-init`).
- Open WebUI chat uses a dedicated agentgateway virtual key (`AGENTGATEWAY_OPENWEBUI_KEY`). Compose defaults it and injects it into both agentgateway and Open WebUI. Direct API callers create their own keys in the agentgateway UI.
- Open WebUI admin password defaults to `admin` (`WEBUI_ADMIN_PASSWORD` in `.env`). Other users sign in with SSO.
- Extra virtual keys created in the agentgateway UI live in the `agentgateway-data` SQLite volume (hybrid storage), not in git.
- Nothing here restricts SSH or other host ports.

## What you must set

Host-level values live in the project `.env` (Compose interpolation for DNS and the MIG device). Service-specific settings live in per-service env files.

```bash
cd /opt/llm-configs
cp .env.example .env
cp ollama.env.example ollama.env
cp agentgateway.env.example agentgateway.env
cp openwebui.env.example openwebui.env
# edit .env: set BASE_DOMAIN and NVIDIA_VISIBLE_DEVICES
```

| Variable | Example | Purpose |
|----------|---------|---------|
| `BASE_DOMAIN` | `example.org` | Zone for the three public names below |
| `NVIDIA_VISIBLE_DEVICES` | `MIG-xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx` | The one MIG slice this stack may use |

Optional overrides:

- Ollama tuning → [`ollama.env.example`](ollama.env.example)
- Agentgateway notes → [`agentgateway.env.example`](agentgateway.env.example)
- Open WebUI secret and optional OIDC/SSO → [`openwebui.env.example`](openwebui.env.example)
- `ACME_EMAIL`, `AGENTGATEWAY_OPENWEBUI_KEY`, `AGENTGATEWAY_UI_USER` / `AGENTGATEWAY_UI_PASSWORD`, Open WebUI passwords → comments in [`.env.example`](.env.example)

Open WebUI’s `DATABASE_URL` is built in Compose from `POSTGRES_USER` / `POSTGRES_PASSWORD`, so it stays aligned with the Postgres service. Override `AGENTGATEWAY_OPENWEBUI_KEY` in `.env` if you do not want the Compose default; the same value is declared in agentgateway’s `apiKey` policy and passed to Open WebUI as `OPENAI_API_KEY`.

### DNS

Create an A, AAAA, or CNAME for each name, aimed at this host:

- `chat.$BASE_DOMAIN` — Open WebUI
- `llm.$BASE_DOMAIN` — agentgateway (API + UI)
- `traefik-dashboard.$BASE_DOMAIN` — Traefik dashboard

Ports 80 and 443 must be reachable from the Internet. Let's Encrypt uses the HTTP-01 challenge. Traefik redirects other HTTP requests to HTTPS. The account email defaults to `cirg-adm@uw.edu`.

### MIG device

```bash
nvidia-smi --list-gpus
```

A sliced GPU lists a `MIG-…` UUID under the physical GPU. Put that UUID in `NVIDIA_VISIBLE_DEVICES`. Compose passes it to the Ollama container as `NVIDIA_VISIBLE_DEVICES` and as the NVIDIA device reservation, so this project stays on that slice.

The host needs Docker Engine, the Compose plugin, and the NVIDIA container toolkit.

## First boot

Clone this repo to `/opt/llm-configs` (the systemd unit uses that path). Copy the env examples above, set `.env`, then:

```bash
docker compose up --detach
```

Postgres creates database `openwebui` from [`postgres/init/01-databases.sql`](postgres/init/01-databases.sql) the first time the data volume is empty. A `keycloak` database is left commented for later. Init does not run again on an existing volume.

No Ollama models are pulled for you. Model weights persist in the named volume `ollama-models`. Agentgateway analytics, logs, and UI-created virtual keys persist in `agentgateway-data` (SQLite). The catalog-sync job writes into `agentgateway-catalog`. See [Pulling a model](#pulling-a-model).

Ollama tuning defaults live in [`ollama.env.example`](ollama.env.example) (`OLLAMA_MAX_LOADED_MODELS`, `OLLAMA_NUM_PARALLEL`, `OLLAMA_MAX_QUEUE`, `OLLAMA_KEEP_ALIVE`, `OLLAMA_FLASH_ATTENTION`).

## Pulling a model

As the Open WebUI admin (`admin@localhost`):

1. Click the icon for the current (admin) user
2. Click **Settings** in the popup
3. Click **Models** in the left menu (under the AI section)
4. Open the **Actions** drop-down and choose **Manage**
5. Enter a model tag from [Ollama's library](https://ollama.com/library) in the field pre-filled with *Enter model tag*
6. Click the ⬇️ **Pull Model** button to the right of the field

The download starts immediately. When it finishes, the model should appear alongside the others; if it does not, log out and log in again.

Within about `AGENTGATEWAY_CATALOG_SYNC_INTERVAL_SEC` (default 30s), catalog-sync adds the model to agentgateway and chat (and `GET /v1/models`) shows it as `ollama/<tag>`, for example `ollama/llama3.2:latest`. Those calls go to agentgateway with `AGENTGATEWAY_OPENWEBUI_KEY`. Bare Ollama ids are hidden from the chat picker so inference does not skip the proxy.

## Tool-calling mode for a model

Open WebUI's **Function Calling** setting controls how it asks a model to use tools. The right mode depends on the model's capabilities and can affect features that rely on Open WebUI-provided context, such as interpreting an uploaded PDF.

- **Default / Native:** Open WebUI sends tool definitions using the provider's structured tool-calling interface. This requires support from the model and its backend. If the model does not support tools, the request can fail before the model responds.
- **Legacy:** Open WebUI uses its legacy, prompt-based function-calling path instead of relying on native structured tool calls. This can work around incompatibility with models that do not advertise native tool support, but it does not add tool-calling capability to the model.

For example, `medgemma1.5:latest` lists `completion` and `vision`, but not `tools`, in `ollama show`. With the default/native mode, a request that includes tool definitions can fail with an Ollama error saying the model does not support tools. In this stack, switching the Function Calling setting to **Legacy** made PDF interpretation work.

To change the default for a model, sign in to Open WebUI as an admin and go to **Admin Panel → Settings → Models**. Open the model (for example, `ollama/medgemma1.5:latest`), then set **Advanced Params → Function Calling → Legacy** and save. This makes Legacy the model-level default, so users can leave the chat's Function Calling control set to **Default**.

To change only one conversation, open that chat's **Controls → Advanced Params → Function Calling** and select **Legacy**. A chat-level setting is useful for testing or for a one-off compatibility workaround; the model-level setting is useful when all chats using that model need the same mode.

Use Legacy when native tool calls are unsupported or fail in your model/backend path, and verify the feature you need afterward. Changing the mode is a compatibility setting—not a way to install tools or make the model natively tool-capable.

## Accounts

PoC credentials by service. Open WebUI signup is disabled.

| Service | Where | Login / key | Password / secret | Purpose |
|---------|-------|-------------|-------------------|---------|
| Open WebUI | `https://chat.$BASE_DOMAIN` | `admin@localhost` | `WEBUI_ADMIN_PASSWORD` (default `admin`) | Chat UI admin (users, model pull) |
| agentgateway UI | `https://llm.$BASE_DOMAIN/ui` | `AGENTGATEWAY_UI_USER` (default `admin`) | `AGENTGATEWAY_UI_PASSWORD` (default `admin`) | Management UI (create keys, analytics) |
| agentgateway | Open WebUI → gateway | Bearer `AGENTGATEWAY_OPENWEBUI_KEY` | — | Virtual key for Open WebUI chat |
| agentgateway | `https://llm.$BASE_DOMAIN` API | Bearer (your virtual key) | — | Direct OpenAI-compatible REST; create keys in the UI |
| Ollama | internal Docker network only | — | — | No public login. Model pull goes through Open WebUI admin; inference goes through agentgateway |

The Open WebUI admin account is created only when its user table is empty. Other users sign in with SSO (see [Optional Open WebUI SSO](#optional-open-webui-sso-external-keycloak)). An existing `postgres-data` volume keeps the previous `admin@$BASE_DOMAIN` accounts until that volume is recreated.

The Traefik dashboard is `https://traefik-dashboard.$BASE_DOMAIN` with Basic Auth `admin` / `admin`.

### Optional Open WebUI SSO (external Keycloak)

SSO is off until you set client credentials and the discovery URL in `openwebui.env`. Local password login stays available either way. Keycloak is not deployed in this stack.

Compose already sets SSO defaults on the Open WebUI service: `ENABLE_OAUTH_SIGNUP`, `ENABLE_OAUTH_ROLE_MANAGEMENT`, `OAUTH_ROLES_CLAIM=realm_access.roles`, `OAUTH_ALLOWED_ROLES=chat-user`, `OAUTH_ADMIN_ROLES=chat-admin`, `OAUTH_PROVIDER_NAME=Keycloak`, `OAUTH_MERGE_ACCOUNTS_BY_EMAIL`, and `OPENID_REDIRECT_URI` (`https://chat.$BASE_DOMAIN/oauth/oidc/callback`). Users whose claim matches neither allowlist are refused; local password accounts are unaffected. Uncomment and fill in [`openwebui.env.example`](openwebui.env.example):

- `OAUTH_CLIENT_ID` / `OAUTH_CLIENT_SECRET` / `OPENID_PROVIDER_URL`

#### Keycloak client and roles (Open WebUI)

1. Create a confidential OpenID Connect client (for example `llm-chat`).
2. Set the valid redirect URI to `https://chat.$BASE_DOMAIN/oauth/oidc/callback` (same as Compose `OPENID_REDIRECT_URI`).
3. Create realm roles that match the allowlists (for example `chat-user`, `chat-admin`) and assign them to users.
4. Open WebUI reads roles from the **ID token** and **userinfo**, not the access token. Keycloak often puts realm roles only on the access token by default. Add a **User Realm Role** protocol mapper on the client (or its dedicated client scope) with:
   - Token Claim Name: `realm_access.roles` (matches Compose `OAUTH_ROLES_CLAIM`)
   - Multivalued: On
   - Add to ID token: On
   - Add to userinfo: On
5. In the client **Client scopes → Evaluate** screen, pick a test user and confirm **Generated ID token** and **Generated user info** include `realm_access.roles` with the expected role names. Recreate the Open WebUI container after changing `openwebui.env`, then sign out and SSO again.

### Optional agentgateway UI SSO (external Keycloak)

SSO is off until you uncomment the `oidc` and `authorization` policies in [`agentgateway/config.yaml`](agentgateway/config.yaml) and set the client vars in `agentgateway.env`. Basic Auth stays available as a fallback. The LLM API continues to use virtual keys (`apiKey`); only the UI is covered.

Compose sets `AGENTGATEWAY_OIDC_REDIRECT_URI` to `https://llm.$BASE_DOMAIN/oauth/callback`. When enabling SSO:

1. Uncomment the `oidc` and `authorization` blocks under `ui.policies` in [`agentgateway/config.yaml`](agentgateway/config.yaml).
2. Set `basicAuth.mode` to `optional` in that file (SSO sessions have no Basic Auth header).
3. Uncomment and fill in [`agentgateway.env.example`](agentgateway.env.example):
   - `OIDC_COOKIE_SECRET` — `openssl rand -hex 32` (exactly 64 hex characters). Required whenever an `oidc` policy is present; rotating it invalidates existing UI SSO sessions.
   - `AGENTGATEWAY_OIDC_ISSUER` — realm URL **without** `/.well-known/openid-configuration` (for example `https://auth.example.org/realms/llm`)
   - `AGENTGATEWAY_OIDC_CLIENT_ID` / `AGENTGATEWAY_OIDC_CLIENT_SECRET`
4. Recreate the `agentgateway` container so it picks up env and config.

The authorization rule allows SSO users with realm role `llm-admin`, or anyone who authenticates with Basic Auth. SSO users without `llm-admin` are refused.

#### Keycloak client and roles (agentgateway UI)

1. Create a separate confidential OpenID Connect client (for example `llm-agentgateway`); the redirect URI differs from Open WebUI’s.
2. Set the valid redirect URI to `https://llm.$BASE_DOMAIN/oauth/callback` (same as Compose `AGENTGATEWAY_OIDC_REDIRECT_URI`).
3. Create realm role `llm-admin` and assign it to users who may access the agentgateway UI (separate from Open WebUI’s `chat-user` / `chat-admin`).
4. Agentgateway reads roles from the OIDC session JWT (ID token claims). Add the same **User Realm Role** mapper as for Open WebUI so `realm_access.roles` appears on the ID token (and userinfo).
5. Confirm with **Client scopes → Evaluate**, then recreate agentgateway and sign in at `https://llm.$BASE_DOMAIN/ui`.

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

- **Postgres.** Change `POSTGRES_PASSWORD` in Compose (or set it in the project `.env`). App `DATABASE_URL`s pick up the new value automatically. The init SQL does not contain the password. Changing the variable does not alter a database that already exists. On a live volume, `ALTER USER postgres WITH PASSWORD '…'` inside the container, then recreate the app containers. To start over, remove the `postgres-data` volume (that deletes chat history).
- **Open WebUI.** Change the admin password in the admin UI. `WEBUI_ADMIN_PASSWORD` in `.env` applies only on first boot (empty user table). Rotate `WEBUI_SECRET_KEY` in `openwebui.env`; existing sessions stop working.
- **agentgateway Open WebUI key.** Set a new `AGENTGATEWAY_OPENWEBUI_KEY` in `.env` and recreate the `agentgateway` and `openwebui` containers so both pick up the value.
- **agentgateway UI Basic Auth.** Set `AGENTGATEWAY_UI_USER` / `AGENTGATEWAY_UI_PASSWORD` in `.env`, then recreate `agentgateway-init` and `agentgateway` so init rewrites `/data/htpasswd`. Agentgateway watches that file and reloads Basic Auth without needing a config.yaml edit.
- **agentgateway UI OIDC cookie secret.** Rotate `OIDC_COOKIE_SECRET` in `agentgateway.env` and recreate `agentgateway`; existing SSO sessions stop working.
- **Extra API keys.** Create, revoke, or rotate them in `https://llm.$BASE_DOMAIN/ui` (stored in the SQLite volume under hybrid storage).
- **Traefik dashboard.** Generate a new apr1 hash (`openssl passwd --apr1`) and replace the `dashboard-auth` label. In the Compose file write each `$` as `$$`.

## Not in this iteration

- No Keycloak in this stack. Open WebUI and the agentgateway UI can use an external Keycloak via commented vars in [`openwebui.env.example`](openwebui.env.example) / [`agentgateway.env.example`](agentgateway.env.example) and the commented `oidc` block in [`agentgateway/config.yaml`](agentgateway/config.yaml). The Postgres init script has a commented `keycloak` database.
- No vLLM. [`agentgateway/config.yaml`](agentgateway/config.yaml) has a commented `vllm/*` model block for a later service.
- No usage guardrails beyond agentgateway’s per-key auth. Budgets and rate limits are left unset; tighten them later in the UI or in config.
- Catalog sync is eventual (default every 30s after a model pull), not an on-request probe of Ollama.
- No firewall rules for SSH or other host ports.
