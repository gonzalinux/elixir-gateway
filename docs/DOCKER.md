# Docker Deployment

ElixirGateway runs as an Elixir release on Alpine with `network_mode: host` (needed for Erlang distribution and binding host ports directly). `docker-compose.yml` runs two services: `gateway` and an optional `alloy` sidecar for shipping JSON logs.

## Quick Commands

```bash
make prod       # git pull + docker compose up -d --build --remove-orphans
make logs       # follow container logs
make ps         # show container status
make stop       # stop containers
```

To apply `.env` changes without rebuilding the image:
```bash
docker compose up -d --force-recreate
```

## Setup Before First Deploy

1. **Create `priv/gateway.yaml`** (or set `GATEWAY_CONFIG_FILE` to another path). The Dockerfile copies `priv/gateway.yaml` into the image, so if you edit it on the host, either rebuild (`make prod`) or bind-mount it in `docker-compose.yml`.
2. **Create `.env`** at the project root:
   ```bash
   SECRET_KEY_BASE=        # mix phx.gen.secret
   LETSENCRYPT_EMAIL=      # required if any service has ssl: true
   METRICS_AUTH_TOKEN=     # optional, protects /metrics and /admin/cluster

   HTTP_PORT=4000
   HTTPS_PORT=4001
   RATE_LIMIT_USER=100
   RATE_LIMIT_IP=500
   BOT_BLOCKER_ENABLED=true

   # Optional: Alloy log forwarding
   LOG_AGGREGATOR_URL=http://your-victorialogs:9428/insert/loki/api/v1/push
   DEPLOY_ENV=home
   ```
3. **If using Cloudflare wildcard certs**: copy `dns_providers/cloudflare.example.ini` to `dns_providers/cloudflare.ini` and add your token. `docker-compose.yml` mounts `./dns_providers` read-only into `/app/certbot/dns_providers/`.

See [ENVIRONMENT_VARIABLES.md](ENVIRONMENT_VARIABLES.md) for all available env vars.

## Clustering in Docker

Add these to `.env` when running multiple nodes:

```bash
# Both nodes
CLUSTER_ENABLED=true
CLUSTER_SECRET=              # mix elixir_gateway.gen.cluster_secret
CLUSTER_PORT=9100
NODE_NAME=gateway-home       # unique per node

# Primary only (comma-separated node_name@host:port)
CLUSTER_PEERS="gateway-cloud@1.2.3.4:9100"

# Secondary only
# IS_PRIMARY=false
# CLUSTER_PEERS=""

# Optional override — auto-detected via ipify.org / ifconfig.me if unset
NODE_IP=
```

### What `script/docker_entrypoint.sh` does

Before starting `./bin/elixirgateway start`, when `CLUSTER_ENABLED=true` the entrypoint:
1. Auto-detects `NODE_IP` via `api.ipify.org` (fallback `ifconfig.me`) if not set.
2. Copies `Elixir.StaticEpmd.beam` into the release's `ebin/` directory so the Erlang kernel can load it at boot in embedded mode.
3. Exports `RELEASE_DISTRIBUTION=name`, `RELEASE_NODE="${NODE_NAME}_${CLUSTER_PORT}@${NODE_IP}"`, and `ERL_FLAGS` with TLS PSK distribution (`-proto_dist inet_tls`, `-epmd_module Elixir.StaticEpmd`, `-ssl_dist_optfile .../priv/ssl_dist.conf`).

## Volumes & Persistence

`docker-compose.yml` defines two named volumes and one bind mount:
- `certs:/app/certbot/config` — keeps Let's Encrypt certs across container rebuilds
- `logs:/app/logs` — shared with the `alloy` sidecar for JSON log tailing (`JSON_LOG_PATH=/app/logs/app.json.log`)
- `./dns_providers:/app/certbot/dns_providers:ro` — Cloudflare credentials for DNS-01 certbot challenges

## Building with `MIX_ENV`

```bash
# Default: prod release
make prod

# Dev release (includes dev deps)
MIX_ENV=dev docker compose up -d --build
```

## Image Details

- **Builder**: `hexpm/elixir:1.20.4-erlang-29.1.2-alpine-3.24.3`
- **Runtime**: `alpine:3.24.3` with bundled ERTS, `certbot`, and `certbot-dns-cloudflare`
- **User**: non-root `gateway` (UID 1000)
- **Network**: `host` mode
- **Health check**: `GET http://localhost:${HTTP_PORT:-4000}/health` every 30s (40s start period)
- **Alloy sidecar**: `grafana/alloy:v1.22.0`
