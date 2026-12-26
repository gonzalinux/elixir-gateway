# ElixirGateway

[![Elixir CI](https://github.com/gonzalinux/elixir-gateway/actions/workflows/elixir.yml/badge.svg)](https://github.com/gonzalinux/elixir-gateway/actions/workflows/elixir.yml)

A reverse proxy and API gateway built with Elixir, Phoenix, Bandit, and Finch. It sits in front of your internal services and handles domain routing, SSL certificates, rate limiting, bot blocking, WebSockets, and multi-node clustering with failover.

## What it does

- **Domain routing**: Maps domains (including wildcards like `*.example.com` and a `default` catch-all) to internal backends via `gateway.yaml`.
- **Streaming HTTP proxy**: Uses Finch with connection pooling. Request bodies (up to 20MB) and responses are streamed in chunks instead of buffered in memory. Configurable timeouts per service and per path/method.
- **WebSocket proxying**: Transparent proxying over Gun (one connection per client socket), with automatic reconnection, message queuing, and Phoenix LiveView support.
- **Automatic SSL**: Issues and renews Let's Encrypt certificates via Certbot (HTTP-01 for standard domains, DNS-01 via Cloudflare for wildcards) and serves them dynamically via SNI.
- **Rate limiting & bot blocking**: Dual per-user and per-IP rate limiting (Hammer) plus automatic IP blocking for common vulnerability scanners (`.php`, `wp-admin`, `.env`, etc.).
- **Clustering & failover** (optional): Encrypted distributed Erlang (TLS 1.2 PSK) with certificate sync, DDNS failover (Namecheap and Cloudflare), active-active weighted load distribution with sticky sessions, and per-service health checks.
- **Observability**: Prometheus metrics at `/metrics` (PromEx), health endpoints (`/health`, `/health/ready`, `/health/live`), a small cluster admin page at `/admin/cluster`, and optional JSON logs for Grafana Alloy / VictoriaLogs.

## Quick Start

1. **Install dependencies**:
   ```bash
   make setup
   ```

2. **Create `priv/gateway.yaml`** (copy from `priv/gateway.yaml.example`):
   ```yaml
   timeout: 30
   services:
     myapi:
       target: http://192.168.1.10:8080
       domains:
         - api.yourdomain.com
       ssl: true

     default:
       target: http://localhost:8000
       domains:
         - default
       ssl: false
   ```
   You can also point `GATEWAY_CONFIG_FILE` to a file outside `priv/`.

3. **Run it locally**:
   ```bash
   make run
   ```
   In development, HTTP listens on port `4004` and HTTPS on `4003` (using the self-signed fallback certs in `priv/certs/`).

   For production with Docker Compose:
   ```bash
   make prod
   ```

## Request Pipeline

```
Client
  └─► BotBlocker
        └─► RateLimiter
              └─► WebSocketUpgradePlug (upgrades & proxies WS via Gun)
                    └─► DomainRouter (matches host → target + timeout)
                          └─► HttpsRedirectPlug (if ssl force_https is on)
                                └─► LoadDistributionRouter (local or peer, with health failover)
                                      └─► RequestForwarder (Finch stream or cluster RPC)
```

Routes handled before the gateway pipeline:
- `/.well-known/acme-challenge/*` — ACME HTTP-01 challenge responses
- `/health`, `/health/ready`, `/health/live` — health probes
- `/metrics` — Prometheus metrics (protected by `METRICS_AUTH_TOKEN` or private-IP check)
- `/admin/cluster` — cluster status UI and manual failover (same auth as `/metrics`)

## Performance

Benchmarked with `k6` against a static JSON backend, with the proxy container capped at **2 CPUs and 3GB RAM**, running the full pipeline (domain routing, 20-pattern bot blocker, dual per-user + per-IP rate limiting, PromEx metrics, and `error` log level):

| Load (15s) | Throughput | Failed | Median / p99 / Max | Memory |
|---|---|---|---|---|
| 500 VUs | ~10,200–11,100 req/s | 0% | 45–47ms / 110–122ms / 136ms | ~450 MiB |
| 3,000 VUs | ~10,000–11,000 req/s | 0% | 89–95ms / 172–188ms / 214ms | ~350 MiB |

For comparison, `nginx` under the same 2-CPU cap and equivalent rules hits ~40,000–55,000 req/s on ~17 MiB RAM, with higher max latency spikes under 3,000 VUs (~6s max vs ~214ms on BEAM). If you only need raw single-box throughput, use nginx; if you want ~10k req/s with predictable tail latency plus built-in Certbot SSL, DDNS failover, and clustering in one Elixir app, this holds up well even on modest hardware.

## Documentation

- [Setup Guide](docs/SETUP.md) — `gateway.yaml` reference, timeouts, rate limits, health checks, and monitoring
- [Environment Variables](docs/ENVIRONMENT_VARIABLES.md) — full list of env vars and defaults
- [Docker Deployment](docs/DOCKER.md) — building, running, and updating with Docker Compose
- [Let's Encrypt Setup](docs/LETSENCRYPT_SETUP.md) — Certbot HTTP-01, Cloudflare DNS-01 wildcards, and renewal
- [Clustering Guide](docs/CLUSTERING.md) — distributed Erlang, DDNS failover, load distribution, and service health failover
- [Load Distribution Summary](docs/LOAD_BALANCER.md) — quick overview of active-active routing
- [WebSocket Proxy Architecture](docs/WebSocket_Proxy_Architecture.md) — how WebSocket proxying works
- [Structured Logging](docs/structured-logging.md) — shipping JSON logs with Grafana Alloy to VictoriaLogs

Built with Elixir (`~> 1.16`), Phoenix `1.7`, Bandit, and Finch.
