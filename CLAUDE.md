# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Commands

### Development
- `make setup` - Install dependencies and setup project
- `make run` - Start Phoenix server (development mode)
- `mix phx.server` - Alternative to start Phoenix server
- `mix deps.get` - Install dependencies only

### Testing
- `mix test` - Run all tests
- `mix test test/path/to/specific_test.exs` - Run a specific test file
- `mix test --only line:123` - Run test at specific line number

### SSL Certificate Management
- `make install-certbot` - Install certbot for Let's Encrypt SSL certificates

### Formatting and Code Quality
- `mix format` - Format Elixir code (standard Elixir formatter) 
- WE USE 2 SPACES tabulations

## Architecture Overview

ElixirGateway is a high-performance API Gateway built with Phoenix that serves as a reverse proxy with domain-based routing.

### Request Processing Pipeline
```
Internet → Bot Blocker → Rate Limiter → WebSocket Upgrade Check → Domain Router → Load Distribution Router → Request Forwarder
```

**Note**: LoadDistributionRouter's weight-based routing is only active when load distribution is enabled; when disabled it assigns `:local`. Health failover (see Service Health below) also only runs when load distribution is enabled.

### Core Components

#### Plugs (Request Processing)
- **`DomainRouter`** - Maps domains to target services based on configuration
  - Assigns `:target_url` and `:service_key`, the routing key that matched (`"api.example.com"`, `"*.example.com"` or `"default_any"`) via `resolve_service_entry/1`. Health is keyed by `:service_key`, never by the raw request host
- **`RateLimiter`** - Implements rate limiting (100 req/min default, uses Hammer)
- **`LoadDistributionRouter`** - Routes requests across cluster nodes based on weights (optional)
  - Weight-based distribution for active-active load balancing
  - Session affinity preservation
  - Traffic threshold detection (routes locally below 20 req/min)
  - Dynamic adjustment when nodes connect/disconnect
  - Health failover (`maybe_failover_with_health/2`) overrides `:target_node` when the chosen node's copy of the service is down
- **`RequestForwarder`** - Forwards HTTP requests using Finch client
  - Streams request bodies to the backend (1MB chunks, 15-second timeout per chunk) instead of buffering them whole; bodies that fit in a single chunk are still sent as a plain binary
  - Streams backend responses to the client chunk by chunk (`Finch.stream_while/5` + `send_chunked`/`chunk`); empty responses (e.g. 204) are sent in one shot without chunked encoding
  - Supports large file uploads up to 20MB
  - Multipart form data handling
  - Extended timeouts (40 seconds for large transfers)
  - RPC forwarding to remote nodes when load distribution is enabled (this path still buffers the full body, as it must be serialized over Erlang RPC)
  - Never retries a failed request (not even GETs, which may have side effects): the client decides whether to resend
  - Percent-encodes bytes Mint rejects in the path and query (raw UTF-8 like `?tag=energético`, spaces), keeping existing `%XX` escapes so nothing is double-encoded
- **`WebSocketUpgradePlug`** - Detects and handles WebSocket upgrade requests
- **`SecurityHeadersPlug`** - Adds `X-Content-Type-Options`, `X-Frame-Options`, `Referrer-Policy` and HSTS when the backend didn't set them
  - Runs first in the gateway pipeline (via `register_before_send`), so gateway-generated responses get them too
  - HSTS only on HTTPS responses of `force_https` services; max-age from `HSTS_MAX_AGE` (default 86400)
- **`MetricsAuthPlug`** - Protects `/metrics` endpoint with authentication

#### WebSocket Proxying
- **`EnhancedGunWebSocketHandler`** - Advanced WebSocket handler with automatic reconnection and message queuing
- Bidirectional message forwarding with session preservation
- Full Phoenix LiveView support
- One dedicated Gun connection per client WebSocket (upgraded connections cannot be reused, so they are not pooled)
- Automatic reconnection with exponential backoff
- Message queuing during connection interruptions

#### Sticky Sessions (Cluster Mode)
- **`ConnectionRegistry`** - Local ETS-based session affinity with TTL
- Ensures same client always hits same backend node (critical for eventual consistency)
- Session identification: IP + (WebSocket key | cookie | X-Session-ID | nil)
- TTL-based cleanup prevents memory leaks (default: 30min inactivity)
- Configurable via `:cluster` config with `session_ttl_minutes` and `cleanup_interval_minutes`
- Monitoring: `session_count/0` and Prometheus metric `elixirgateway_session_registry_active_sessions`

#### Active-Active Load Distribution (Optional)
- **`LoadDistributor`** - Weight-based load distribution across cluster nodes
- Intelligent traffic routing: Primary node receives all DNS traffic and distributes load proportionally
- **Dynamic weight discovery**: Each node declares its own weight; no centralized configuration needed
- Weight-based allocation example (if nodes declare these weights):
  - Home node: 70 points = 60.9% traffic (with 2 clouds)
  - Cloud1 node: 30 points = 26.1% traffic
  - Cloud2 node: 15 points = 13.0% traffic
- Traffic threshold: Routes all traffic locally when below 20 req/min (configurable)
- Dynamic adjustment: Automatically recalculates weights when nodes connect/disconnect
- Session affinity: Maintains sticky sessions across requests
- RPC forwarding: Transparent request forwarding to remote nodes via Erlang RPC
- Graceful degradation: sessions pinned to a disconnected peer are rerouted by health failover (see Service Health below); a peer that goes down mid-request returns 502 and is never re-run locally, since it may already have reached the backend
- Flexible scaling: Add/remove nodes without reconfiguration (they auto-share weights via RPC)

**Configuration**:
```bash
# Each node declares its own weight based on capacity
# Home server (high capacity, receives all DNS traffic)
export LOAD_DISTRIBUTION_ENABLED=true
export NODE_WEIGHT=70
export MIN_REQ_THRESHOLD=20

# Cloud server 1 (medium capacity)
export LOAD_DISTRIBUTION_ENABLED=true
export NODE_WEIGHT=30
export MIN_REQ_THRESHOLD=20

# Cloud server 2 (lower capacity)
export LOAD_DISTRIBUTION_ENABLED=true
export NODE_WEIGHT=15
export MIN_REQ_THRESHOLD=20
```

**How It Works**:
1. DNS points to primary (home) server
2. Primary receives all traffic and makes routing decisions:
   - Below threshold (<20 req/min): All traffic stays local
   - Above threshold: New sessions distributed based on weights via RPC
   - Existing sessions: Routed to assigned node (affinity preserved)
3. Secondary nodes process forwarded requests via RPC calls
4. If secondary is down: health failover reroutes its sessions before forwarding; requests already in flight to it get a 502 (never re-run locally)

**Monitoring**:
- `elixirgateway_load_distribution_request_total{target_node}` - Requests per node
- `elixirgateway_rpc_forward_duration_milliseconds` - RPC latency histogram
- `elixirgateway_load_distribution_node_weight{node_name}` - Current node weights
- `elixirgateway_load_distribution_total_weight` - Sum of active weights
- `elixirgateway_load_distribution_enabled` - Feature status (1=on, 0=off)
- `elixirgateway_load_distribution_below_threshold` - Traffic threshold status (1=below, 0=above)

#### Service Health & Failover
- **`ElixirGateway.Cluster.ServiceHealth`** - GenServer that health checks backends and shares the results with peers
  - Started in the application tree (not the cluster supervisor), after its own Finch pool `ElixirGateway.HealthFinch` (so checks never queue behind real traffic) and `ServiceHealth.TaskSupervisor`
  - Each check's HTTP request runs in a `Task.Supervisor.async_nolink` task; the GenServer only handles the result (`{ref, result}`, or `:DOWN` = failed check). Checks run in parallel and never block casts, peer messages or `statuses/0`. The next check is scheduled when the result arrives, so at most one check per service is in flight
- **Opt-in per service**: only services with a non-empty `health_path` in `gateway.yaml` are checked. No `health_path` = never marked down, never fails over
  ```yaml
  services:
    mysite:
      target: http://localhost:4000
      health_path: /health
      domains: [mysite.com, "*.mysite.com"]
  ```
- **Check**: `GET <target><health_path>` every 1.5s (`ping_interval_ms`), 500ms timeout (`timeout_ms`), both under `config :elixirgateway, :health`
  - Only status **200** is healthy; anything else (204, 404, redirects, errors, timeouts) is a failure and logs the status/reason
  - `Host` header = the service's `health_domain`: its shortest domain, with a leading `*` replaced by `health` (`*.mysite.com` → `health.mysite.com`); none for `default_any`
- **Hysteresis**: down after **4** consecutive failures, up after **3** consecutive successes (`update_health/2` guards). A single error may be a blip
- **Request path**: `RequestForwarder` calls `ServiceHealth.notify_unhealthy(service_key)` (a cast, never blocking the request) on any forwarding error. It counts as one failure, not an immediate down
- **ETS table `:elixirgateway_service_health`** stores **only down rows**: `{{node, service_key}, :ko}`, for this node and for peers. A missing row = healthy
  - Read with `ServiceHealth.healthy?(service_key, node \\ node())` directly from ETS (no GenServer call); `:protected`, only the GenServer writes
  - Keys are the routing keys (`"default"` is stored as `"default_any"`), matching `conn.assigns[:service_key]`
- **Peer sharing** uses `GenServer.cast({ServiceHealth, peer}, ...)` / `GenServer.abcast(Node.list(), ...)` from the GenServer itself (async, ordered between two processes), not `RPC`:
  - On a status flip: `{:peer_update, node, domains, :ko | :ok}` to all peers (`:ok` deletes rows)
  - On `:nodeup` and on `{:sync_request, node}` (broadcast from `init/1`, to recover after a restart): `{:peer_down_list, node, down_domains}`, which replaces everything known about that node
  - On `:nodedown`: that node's rows are deleted (`:net_kernel.monitor_nodes(true)`, plain 2-tuple messages)
  - Catch-all `handle_cast`/`handle_info` clauses, so messages from a peer on another version never crash it
- **Failover rules** (`LoadDistributionRouter.maybe_failover_with_health/2`), applied after normal routing, **only when load distribution is enabled** (it needs `LoadDistributor` for `node_has_service?/2`, which isn't started otherwise):
  - Target healthy → unchanged
  - Local down → first peer (`Node.list()`) that is healthy **and** has the service (`LoadDistributor.node_has_service?/2`) → `{:remote, peer}`
  - Pinned peer down **or disconnected** (not in `Node.list()`) → local if healthy, else another healthy peer. Disconnected must be checked explicitly: ServiceHealth drops a peer's rows on `:nodedown`, and a missing row means healthy
  - Down everywhere → `:local`
  - Sessions are **not** re-registered on failover, so traffic returns to the original node once it recovers
- **Known limits**:
  - Every node must use the same service keys (`*.example.com` on one node and `api.example.com` on another won't line up)
  - WebSocket upgrades are handled by `WebSocketUpgradePlug` before routing, so they don't fail over
  - `notify_unhealthy` fires on timeouts too: several slow requests in a row can mark a healthy service down
- **Metrics** (`prom_ex/plugins/gateway.ex`):
  - `elixirgateway_service_health_healthy{service, node_name}` - Gauge, 1=up 0=down, per service name, this node's services only (polled from `ServiceHealth.statuses/0`)
  - `elixirgateway_service_health_transition_total{service, to}` - Status flips (`to` = `ok` | `ko`)
  - `elixirgateway_service_health_failover_total{service_key, to}` - Requests rerouted by failover, by target node
  - Counters only appear after their first event
- Plan and remaining work: `spikes/service-health-plan.md`

#### Monitoring
- **PromEx integration** with custom gateway metrics
  - `elixirgateway_request_total` - Counter with labels: method, status, target_service, path, host
  - `elixirgateway_request_duration_milliseconds` - Histogram with labels: method, status, target_service, host
  - Path tracking sampled at 10% to manage cardinality
  - Cluster health metrics (peers connected, DNS failover state, session registry)
  - Load distribution metrics (node weights, request distribution, RPC latency)
  - Service health metrics (per-service up/down, status flips, failover reroutes; see Service Health & Failover)
- **`/metrics`** endpoint for Prometheus scraping
  - Token authentication (if `METRICS_AUTH_TOKEN` env var is set)
  - IP-based authentication (fallback, allows private networks only)
- **Structured JSON logging** via `ElixirGateway.JsonLogHandler` for Grafana Alloy ingestion
  - Runs as a second OTP logger handler — stdout console format is unchanged
  - Each line is a JSON object: `timestamp`, `level`, `message`, `node`, `metadata`
  - Enable by setting `JSON_LOG_PATH` to a path in the shared Docker volume
  - Alloy config in `alloy/config.alloy` tails the file and forwards to a Loki-compatible aggregator

### Configuration Structure

Gateway services can be configured in config files or via environment variables:

**Config file approach:**
```elixir
config :elixirgateway, :gateway,
  services: %{
    "api.yourdomain.com" => "http://192.168.1.10:8080",
    "app.yourdomain.com" => "https://192.168.1.11:4000",
    "default_any" => "http://localhost:8000"
  },
  rate_limit: [
    user_requests_per_minute: 100,
    ip_requests_per_minute: 500,
    cleanup_interval: :timer.minutes(1)
  ]
```

**Environment variable approach (recommended for production/containers):**
```bash
# Gateway service mappings
GATEWAY_SERVICES="api.example.com=>http://localhost:8080;app.example.com=>https://192.168.1.10:3000;default_any=>http://localhost:8000"

# Rate limiting
RATE_LIMIT_USER=1000
RATE_LIMIT_IP=5000

# Bot blocking
BOT_BLOCKER_ENABLED=true
BOT_BLOCK_DURATION=3600
```

**Format for GATEWAY_SERVICES:**
- Semicolon-separated mappings: `host=>target;host=>target`
- Use `default` or `default_any` as catch-all for unmatched hosts
- Whitespace around `=>` and `;` is automatically trimmed
- Overrides all config file services when set

### Key Dependencies
- **Phoenix 1.7.21** - Web framework
- **Bandit 1.5** - HTTP server
- **Finch 0.23** - HTTP client for request forwarding
- **Gun 2.0** - HTTP/WebSocket client for WebSocket proxying
- **Hammer 7.0** - Rate limiting
- **PromEx 1.9** - Prometheus metrics
- **YamlElixir 2.9** - YAML configuration (`gateway.yaml`)
- **Bypass 2.1** - HTTP client mocking for tests

### Testing Patterns

#### Test Setup Pattern
Tests use comprehensive setup/teardown for configuration:
```elixir
setup do
  original_config = Application.get_env(:elixirgateway, :gateway)
  Application.put_env(:elixirgateway, :gateway, test_config)
  on_exit(fn -> restore_or_delete_config end)
end
```

#### Testing Strategy
- **Unit tests** for each plug with edge cases
- **Mock-based testing** using Bypass for HTTP services
- **Non-async tests** for rate limiting (uses ETS)
- **Unique identifiers** in tests to avoid conflicts

### Rate Limiting Implementation
- User identification priority: `X-User-ID` header → Authorization header hash → IP address
- Returns proper HTTP 429 responses with rate limit headers
- Configurable limits with cleanup intervals
- **Bypass token** (optional, for load testing): set `RATE_LIMIT_BYPASS_TOKEN`; requests sending
  that value in the `x-ratelimit-bypass-token` header skip rate limiting entirely (compared with
  `Plug.Crypto.secure_compare/2`, usage logged). Unset by default — do not set it in production
  unless intentionally load testing against it.

### SSL/TLS Management
- **Certbot + CertStore** for automatic Let's Encrypt certificates (HTTP-01 webroot and Cloudflare DNS-01 wildcards)
- SNI-based dynamic certificate loading from ETS (`ElixirGateway.CertStore.sni_fun/1`), with `priv/certs/` fallback in dev/test

#### Role Detection
All subsystems (cert renewal, cert sync, DNS failover, IP change detection) share a single source of truth: **`ElixirGateway.Cluster.Role.primary?/0`**.

Resolution order:
1. `IS_PRIMARY=true` → primary (explicit override)
2. `IS_PRIMARY=false` → secondary (explicit override)
3. `CLUSTER_PEERS` non-empty → primary (auto-detect: manages cert distribution)
4. DNS failover configured and enabled → primary (auto-detect: manages DNS updates)
5. Default → primary (single-node mode, no clustering)

Never re-implement role detection inline — always call `ElixirGateway.Cluster.Role.primary?()`.

#### Certbot Management
- **`CertbotRunner`** — serial queue for certbot invocations (certbot uses a lock file, so only one can run at a time)
  - Runs each certbot invocation in a `Task.Supervisor.async_nolink` task so a certbot crash does not bring down the GenServer
  - Task supervisor: `ElixirGateway.CertbotRunner.TaskSupervisor` (started before `CertbotRunner` in the supervision tree)
  - On success: reloads `CertStore` and notifies `CertificateManager` to broadcast to peers
  - Supports HTTP-01 (`ensure_cert/1`) and DNS-01/Cloudflare wildcard (`ensure_wildcard_cert/1`) issuance
  - DNS provider credentials live in `dns_providers/` at the project root:
    - `cloudflare.example.ini` — committed template with instructions
    - `cloudflare.ini` — gitignored; copy from the example and set `dns_cloudflare_api_token`
    - `docker-compose.yml` mounts the entire `./dns_providers/` folder read-only to `/app/certbot/dns_providers/` inside the container — adding a new provider file on the host is picked up without changing the compose file
    - `config/config.exs` sets `cloudflare_credentials: "/app/certbot/dns_providers/cloudflare.ini"`; update this path if a different provider is used
- **`CertStore`** — ETS-backed SNI lookup table populated from the certbot live directory
  - `populate/0` is non-destructive: upserts new entries then removes stale ones, so the table is never empty during a reload (avoids SNI misses on live traffic)
  - Wildcard certs (`*.example.com`) are stored under the apex (`example.com`) — `sni_fun/1` does a second lookup stripping the first DNS label for wildcard matches
  - `cert_sans/1` gracefully rescues exceptions from `:public_key.pkix_decode_cert/2`, which raises on malformed DER rather than returning an error tuple

#### Distributed Cluster SSL Behavior
**IMPORTANT:** Certificate challenges are role-aware to prevent multiple nodes from attempting Let's Encrypt ACME challenges:

- **Primary nodes** (`Role.primary?() == true`):
  - Issue and renew Let's Encrypt certificates via `CertbotRunner` (startup + daily `CertRenewal` job)
  - Broadcast **all** certificates (both HTTP-01 and DNS-01 wildcard) to secondary nodes via Erlang RPC:
    - **Automatically** when new certificates are generated
    - **Automatically** when a secondary node connects to the cluster
  - Monitor node connections to ensure new peers receive all existing certificates

- **Secondary nodes** (`IS_PRIMARY=false`):
  - Skip `CertRenewal` / `CertbotRunner` (prevents ACME race conditions and rate limit issues)
  - Receive certificates from primary via `CertificateManager` cluster sync
  - Certificates written to local certbot config dir and reloaded into `CertStore` automatically

**Configuration:**
```bash
# Primary node (home server)
export CLUSTER_PEERS="cloud-a@ip:port,cloud-b@ip:port"
# IS_PRIMARY is implicitly true

# Secondary node (cloud server)
export IS_PRIMARY=false
export CLUSTER_PEERS=""  # Empty, accepts connections
```

**Why This Matters:** Without this protection, all nodes would independently attempt ACME challenges, causing:
- Race conditions for HTTP-01 challenges
- Let's Encrypt rate limit exhaustion (5 failed authorizations/hour)
- Certificate sync becoming ineffective
- Deployment failures in containerized environments with independent storage

**Domain lists used by cert management:**
- `:letsencrypt_domains` — HTTP-01 domains (set via `LETSENCRYPT_DOMAINS` env var or YAML config); wildcards (`*.example.com`) are excluded at config-load time
- `:letsencrypt_wildcard_domains` — DNS-01 apex domains (set via `LETSENCRYPT_WILDCARD_DOMAINS` or YAML `dns_challenge: true`); certbot stores certs under the apex, e.g. `example.com` for `*.example.com`
- On peer connect, `CertificateManager` syncs all domains from both lists

#### DDNS Multi-Provider Design

DNS failover domains are configured via `DDNS_DOMAINS` (env var) or the `ddns:` key in `gateway.yaml`. The format is `host:domain:token` for env var, or `record`/`domain`/`token` fields in YAML.

**Provider dispatch is per-domain, keyed on the token/password field:**
- Token is a literal string `"cloudflare"` → Cloudflare API v4 (`ElixirGateway.Cluster.DDNS.Cloudflare`)
- Any other value → treated as a Namecheap DDNS password (`ElixirGateway.Cluster.DDNS.Namecheap`)

This means mixed-provider setups are supported in a single `DDNS_DOMAINS` string.

**Cloudflare provider auth:**
- `CLOUDFLARE_API_SECRET` — API Token with Zone / DNS / Edit permission (Bearer auth)
- Zone IDs are auto-discovered per domain — no extra config needed

**Env var examples:**
```bash
# Namecheap only
DDNS_DOMAINS="@:example.com:namecheap-ddns-password"

# Cloudflare only
DDNS_DOMAINS="@:writeinone.com:cloudflare"
CLOUDFLARE_API_SECRET="your-api-token"

# Mixed
DDNS_DOMAINS="@:namecheap-domain.com:ddns-pass,@:cf-domain.com:cloudflare"
CLOUDFLARE_API_SECRET="your-api-token"
```

**YAML example:**
```yaml
services:
  mysite:
    ddns:
      provider: cloudflare   # or "namecheap"
      record: "@"
      domain: "example.com"
      # token field only needed for namecheap
```

The `config_loader.ex` `apply_ddns/1` function maps `provider: "cloudflare"` to `%{password: "cloudflare"}` (the sentinel). Never add provider-specific logic outside `ElixirGateway.Cluster.DDNS.*` modules — `DNSFailover` calls `update_all_domains/2` which splits by sentinel and dispatches accordingly.

### WebSocket Architecture
- Transparent proxying with session preservation
- Header transformation and forwarding
- Support for Phoenix LiveView applications
- Connection lifecycle management

### Security Considerations
- Authentication required for metrics endpoint in production
- Proper header filtering during proxying (removes hop-by-hop headers)
- No sensitive information in logs
- Environment-based secret management

## Try to use with statements instead of nested case statements
