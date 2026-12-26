# Setup Guide

This guide covers configuring and running ElixirGateway locally and in production.

## Configuring Services (`gateway.yaml`)

All routing, SSL, timeouts, health checks, and DDNS settings live in one YAML file. By default the gateway reads `priv/gateway.yaml`, or you can set `GATEWAY_CONFIG_FILE=/path/to/gateway.yaml`.

Start from `priv/gateway.yaml.example`:

```yaml
# Default backend request timeout in seconds (applies if a service doesn't set one)
timeout: 30

services:
  myapp:
    target: http://192.168.1.10:4000
    timeout: 10
    health_path: /health
    domains:
      - myapp.com
      - name: "*.myapp.com"
        dns_challenge: true
    ssl: true
    ddns:
      provider: namecheap      # "namecheap" (default) or "cloudflare"
      record: "@"
      domain: myapp.com
      token: "${MYAPP_DDNS_TOKEN}"
    paths:
      "^/uploads":
        POST:
          timeout: 60

  # Catch-all for unmatched hosts
  default:
    target: http://localhost:8000
    domains:
      - default
    ssl: false
```

### Key rules in `gateway.yaml`

- **Secrets**: Any string value can use `${ENV_VAR_NAME}`. If the variable is missing, the gateway refuses to start instead of failing silently later.
- **Domains**: Exact hostnames (`api.example.com`), wildcards (`*.example.com`), and `default` (catch-all, stored internally as `default_any`).
- **SSL**:
  - `ssl: true` enables certificates and redirects HTTP to HTTPS.
  - To allow plain HTTP alongside HTTPS, use:
    ```yaml
    ssl:
      enabled: true
      force_https: false
    ```
  - For wildcard certs, mark the domain entry with `dns_challenge: true` (uses Certbot + Cloudflare DNS-01). See [LETSENCRYPT_SETUP.md](LETSENCRYPT_SETUP.md).
- **Timeouts**: Top-level `timeout` (default `30`s) can be overridden per service, and per path regex + HTTP method under `paths:`.
- **Health checks** (opt-in): Set `health_path` (e.g. `/health`) on a service to ping `GET <target><health_path>` every 1.5s. Only HTTP `200` counts as healthy. Services without `health_path` are never checked and never fail over. See [CLUSTERING.md](CLUSTERING.md#service-health-and-failover).
- **Missing file behavior**: If `gateway.yaml` does not exist on disk, the gateway logs an error and falls back to the compile-time defaults in `config/*.exs` (this is mainly so `mix test` can boot without a real file).

## Running Locally (Development)

```bash
make setup
make run
```

`make run` loads `.env` if present and starts Phoenix via `script/run_server.sh`. Default dev ports are:
- HTTP: `4004`
- HTTPS: `4003` (uses self-signed fallback certs in `priv/certs/`)

You can override ports with `HTTP_PORT` and `HTTPS_PORT`.

Test a proxied request:
```bash
curl -H "Host: myapp.com" http://localhost:4004/some-path
```

## Running in Production

The recommended way is Docker Compose (see [DOCKER.md](DOCKER.md)). At minimum, production requires:

```bash
SECRET_KEY_BASE=$(mix phx.gen.secret)
LETSENCRYPT_EMAIL="you@yourdomain.com"   # required if any service has ssl: true
```

Common optional settings:
```bash
PHX_HOST="0.0.0.0"
HTTP_PORT="4000"
HTTPS_PORT="4001"
METRICS_AUTH_TOKEN="$(mix phx.gen.secret)"
```

See [ENVIRONMENT_VARIABLES.md](ENVIRONMENT_VARIABLES.md) for the full list.

## Proxying Behavior

### Streaming & Large Uploads

- Request bodies up to **20MB** are supported and streamed to the backend in **1MB** chunks (15s timeout per chunk). Small bodies that fit in one chunk are sent as a single binary.
- Backend responses are streamed back to the client chunk by chunk (empty responses like `204` are sent directly without chunked encoding).
- Requests are **never retried** on failure (even `GET`s), so the gateway won't accidentally duplicate side effects. The client decides whether to retry.
- Raw non-ASCII bytes or spaces in URL paths/queries are percent-encoded safely without double-encoding existing `%XX` sequences.

### Headers & CORS

- Hop-by-hop headers are stripped; `X-Forwarded-For` and `X-Forwarded-Proto` are forwarded cleanly.
- CORS headers from backend services are passed straight through. Configure CORS in each backend service rather than in the gateway.

### WebSockets

WebSocket upgrades are detected automatically on any configured domain — no extra config is needed. See [WebSocket_Proxy_Architecture.md](WebSocket_Proxy_Architecture.md).

## Security

### Rate Limiting

Every request passes through a dual rate limiter backed by Hammer (ETS):
1. **Per-user limit** (`RATE_LIMIT_USER`, default `100` req/min). User identity is picked in order: `X-User-ID` header → hashed `Authorization` header → client IP.
2. **Per-IP limit** (`RATE_LIMIT_IP`, default `500` req/min). Catches abuse when many users or tokens come from one IP.

Exceeding either limit returns HTTP `429`.

For load testing, you can set `RATE_LIMIT_BYPASS_TOKEN`. Requests sending that exact value in the `x-ratelimit-bypass-token` header skip rate limiting (the bypass is logged). Leave this unset in production unless you are actively running a load test.

### Bot Blocker

Enabled by default (`BOT_BLOCKER_ENABLED=true`). Immediately blocks IPs for `BOT_BLOCK_DURATION` seconds (default `3600`) with HTTP `403` when they probe common exploit paths (`.php`, `.asp`, `wp-admin`, `phpmyadmin`, `.env`, `.git`, etc.). Blocks live in ETS and reset on restart.

## Health Checks & Monitoring

### Gateway Health Endpoints

| Endpoint | Purpose |
|----------|---------|
| `GET /health` | Overall health (ETS tables, rate limiter, config loaded) |
| `GET /health/ready` | Readiness probe (`200` if config & services are loaded, else `503`) |
| `GET /health/live` | Liveness probe (always `200` while the BEAM is up) |

### Prometheus Metrics (`/metrics`)

Metrics are exposed by PromEx at `/metrics`:
- If `METRICS_AUTH_TOKEN` is set, requests must include `Authorization: Bearer <token>`.
- If unset, only private network IPs (`127.0.0.0/8`, `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`) are allowed.

Includes HTTP request counts/latencies (with bounded `host` labels so bot scans can't blow up cardinality), rate limit violations, cluster peer status, DNS failover state, session count, load distribution weights/RPC latency, and per-service health metrics.

Ready-to-import Grafana dashboards are in `grafana/`.

### Cluster Admin UI (`/admin/cluster`)

Uses the same authentication as `/metrics`. Shows connected peers, failover state, and lets you trigger a manual DNS failover (`POST /admin/cluster/failover`).

### Structured Logging

Stdout keeps plain text logs. To also write JSON lines for Grafana Alloy / VictoriaLogs, set `JSON_LOG_PATH`. See [structured-logging.md](structured-logging.md).

## Troubleshooting

- **Port already in use**: Change `HTTP_PORT` / `HTTPS_PORT`, or check what's listening with `ss -tulpn`.
- **Gateway boots with wrong routes**: Check startup logs for `ConfigLoader: loading config from ...`. If it says `no config file found`, verify `GATEWAY_CONFIG_FILE` or `priv/gateway.yaml`.
- **SSL cert not issued**: Make sure `LETSENCRYPT_EMAIL` is set, port 80 reaches the gateway for HTTP-01, or `dns_providers/cloudflare.ini` exists for DNS-01 wildcards. See [LETSENCRYPT_SETUP.md](LETSENCRYPT_SETUP.md).
- **WebSockets disconnecting**: Check `:websocket` settings in `config/config.exs` (`upgrade_timeout` defaults to 30s) and confirm your backend accepts the `Host` and `Origin` headers.
