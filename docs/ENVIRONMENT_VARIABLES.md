# Environment Variables Reference

All runtime environment variables read by ElixirGateway. Variables are loaded in `config/runtime.exs`, `lib/elixir_gateway/config_loader.ex`, and `script/docker_entrypoint.sh`.

## Core & HTTP

| Variable | Default | Required | Notes |
|----------|---------|----------|-------|
| `SECRET_KEY_BASE` | — | Yes (`prod`) | 64+ char secret (`mix phx.gen.secret`). Signs cookies/sessions. |
| `PHX_HOST` | `0.0.0.0` | No | Public host used in Phoenix URL generation (`prod` only). |
| `HTTP_PORT` | `4004` (dev), `4000` (prod) | No | HTTP listener port (also serves ACME HTTP-01 challenges). |
| `HTTPS_PORT` | `4003` (dev), `4001` (prod) | No | HTTPS listener port. |
| `GATEWAY_CONFIG_FILE` | `priv/gateway.yaml` | No | Path to the YAML config defining services, SSL, timeouts, health checks, and DDNS. |
| `MIX_ENV` | `prod` (Docker) | No | Build/runtime environment (`prod`, `dev`, `test`). |

**Note on `gateway.yaml` secrets:** Any value in `gateway.yaml` can reference `${MY_VAR}`. Startup fails with an explicit error if a referenced variable is missing.

## SSL / Certbot

| Variable | Default | Required | Notes |
|----------|---------|----------|-------|
| `LETSENCRYPT_EMAIL` | — | Yes (if SSL used) | Email passed to `certbot` for Let's Encrypt registration. |

SSL domains (both HTTP-01 and DNS-01 wildcards) are configured per service in `gateway.yaml`. For Cloudflare DNS-01 wildcard certs, credentials go in `dns_providers/cloudflare.ini` (see [LETSENCRYPT_SETUP.md](LETSENCRYPT_SETUP.md)).

## Security & Rate Limiting

| Variable | Default | Required | Notes |
|----------|---------|----------|-------|
| `RATE_LIMIT_USER` | `100` | No | Max requests per minute per user (`X-User-ID`, hashed `Authorization`, or IP). |
| `RATE_LIMIT_IP` | `500` | No | Max requests per minute per IP address. |
| `RATE_LIMIT_BYPASS_TOKEN` | Unset | No | If set, requests with header `x-ratelimit-bypass-token: <value>` skip rate limiting (for load testing; usage is logged). Leave unset in prod unless load testing. |
| `BOT_BLOCKER_ENABLED` | `true` | No | Set to `false` to disable automatic blocking of exploit/scanner paths. |
| `BOT_BLOCK_DURATION` | `3600` | No | Seconds to block offending IPs with HTTP `403`. |
| `HSTS_MAX_AGE` | `86400` | No | `Strict-Transport-Security` max-age in seconds, sent on HTTPS responses of `force_https` services. `0` tells browsers to forget the host. |
| `METRICS_AUTH_TOKEN` | Unset | No | Protects `/metrics` and `/admin/cluster` with `Authorization: Bearer <token>`. When unset, only private network IPs are allowed. |

## Logging (Grafana Alloy / VictoriaLogs)

| Variable | Default | Required | Notes |
|----------|---------|----------|-------|
| `JSON_LOG_PATH` | Unset (disabled) | No | File path for JSON-line logs (stdout console format stays unchanged). Set to `/app/logs/app.json.log` in `docker-compose.yml`. |
| `LOG_AGGREGATOR_URL` | — | For Alloy | Loki-compatible push URL used by the `alloy` sidecar in `docker-compose.yml`. |
| `DEPLOY_ENV` | `local` | No | `deploy` label attached by Alloy (e.g. `home`, `cloud1`). |

## Clustering (Distributed Erlang)

All clustering features are opt-in and disabled unless `CLUSTER_ENABLED=true`. See [CLUSTERING.md](CLUSTERING.md) for full architecture and examples.

| Variable | Default | Required | Notes |
|----------|---------|----------|-------|
| `CLUSTER_ENABLED` | `false` | No | Enables TLS 1.2 PSK Erlang distribution, cert sync, and optional failover/load distribution. |
| `CLUSTER_SECRET` | — | Yes (if clustered) | Shared 64-char hex secret (`mix elixir_gateway.gen.cluster_secret` or `openssl rand -hex 32`). Must match on all nodes. |
| `NODE_NAME` | — | Yes (if clustered) | Unique node name (e.g. `gateway-home`, `gateway-cloud1`). |
| `NODE_IP` | Auto-detected | No | Node IP used in Erlang node name. Auto-detected via `api.ipify.org` / `ifconfig.me` if omitted. Set explicitly on servers with a static IP. |
| `CLUSTER_PORT` | `9100` | No | TCP port for Erlang distribution. Must be open between nodes. |
| `CLUSTER_PEERS` | Empty | No | Comma-separated peers in `node_name@host:port` format (e.g. `gateway-cloud@1.2.3.4:9100`). Leave empty on passive secondary nodes. |
| `IS_PRIMARY` | Auto-detected | No | Explicit `"true"` or `"false"` override for primary/secondary role. See role resolution below. |
| `DNS_CLUSTER_QUERY` | Unset | No | Optional `dns_cluster` query for Kubernetes/Swarm discovery (`prod` only). Don't combine with `CLUSTER_ENABLED=true`. |

**Role auto-detection (`ElixirGateway.Cluster.Role.primary?/0`):**
1. `IS_PRIMARY=true` → primary
2. `IS_PRIMARY=false` → secondary
3. `CLUSTER_PEERS` non-empty → primary
4. DNS failover enabled with domains configured → primary
5. Otherwise → primary (single-node mode)

## DNS Failover (DDNS)

| Variable | Default | Required | Notes |
|----------|---------|----------|-------|
| `DNS_FAILOVER_ENABLED` | `false` | No | Enables automatic DDNS updates when peers go down, plus a 5-minute IP change detector job. Requires `CLUSTER_ENABLED=true`. |
| `DNS_FAILOVER_TIMEOUT` | `5` | No | Seconds to wait after peers become unhealthy before updating DNS. Cancelled if peers recover in time. |
| `PUBLIC_IP_STATIC` | Auto-detect | No | Fixed IP to publish in DDNS updates. Leave unset on dynamic-IP home servers (auto-detects via ipify). |
| `DDNS_DOMAINS` | Empty | No | Optional env-var alternative to `ddns:` in `gateway.yaml`. Format: `host:domain:token`, comma-separated. Use literal `cloudflare` as the token for Cloudflare domains, or the Namecheap DDNS password for Namecheap. |
| `CLOUDFLARE_API_SECRET` | — | Yes (for Cloudflare DDNS) | Cloudflare API Token with `Zone / DNS / Edit` permission. Zone IDs are auto-discovered. |

Example mixed `DDNS_DOMAINS` (though configuring `ddns:` inside `gateway.yaml` is usually cleaner):
```bash
DDNS_DOMAINS="@:namecheap-site.com:my-ddns-pass,@:cf-site.com:cloudflare"
CLOUDFLARE_API_SECRET="your-cf-api-token"
```

## Active-Active Load Distribution

| Variable | Default | Required | Notes |
|----------|---------|----------|-------|
| `LOAD_DISTRIBUTION_ENABLED` | `false` | No | Enables weight-based routing across cluster nodes and per-service health failover. Requires `CLUSTER_ENABLED=true`. |
| `NODE_WEIGHT` | `70` | No | Relative capacity weight for this node. Nodes exchange weights automatically on connect. |
| `MIN_REQ_THRESHOLD` | `20` | No | Requests/minute below which all traffic stays local (avoids RPC overhead on idle nodes). |

## Minimal Production `.env` Example

```bash
SECRET_KEY_BASE=replace-with-mix-phx-gen-secret
LETSENCRYPT_EMAIL=you@yourdomain.com
METRICS_AUTH_TOKEN=replace-with-random-token

HTTP_PORT=4000
HTTPS_PORT=4001
RATE_LIMIT_USER=100
RATE_LIMIT_IP=500
BOT_BLOCKER_ENABLED=true
```
