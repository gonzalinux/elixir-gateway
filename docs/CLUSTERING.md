# Clustering Guide

ElixirGateway can run as a multi-node cluster using distributed Erlang. All clustering features are opt-in and disabled by default (`CLUSTER_ENABLED=false`).

## Two Clustering Modes

- **Native Erlang clustering (`CLUSTER_ENABLED=true`) — recommended**: Uses Erlang distribution over TLS 1.2 with Pre-Shared Key (PSK-DHE) authentication and a single TCP port (`StaticEpmd`, default `9100`). Works across NAT/home+cloud networks and unlocks cert sync, DDNS failover, load distribution, and service health failover.
- **DNS clustering (`DNS_CLUSTER_QUERY`) — Kubernetes/Swarm only**: Plain `dns_cluster` discovery for nodes on the same private network. No encryption, no cert sync, no DDNS failover.

Don't enable both at the same time. The rest of this guide covers native Erlang clustering.

## Basic Setup (Asymmetric Home + Cloud)

The most common setup is a **home server (primary, dynamic IP)** paired with one or more **cloud servers (secondary, static IP)**:

```
DNS ──► Home (Primary, dynamic IP) ◄── TLS 1.2 PSK (port 9100) ──► Cloud (Secondary, static IP)
              │                                                           │
              ▼                                                           ▼
        Home Backends                                               Cloud Backends
```

Because the home server's IP can change, **the home node initiates connections** to the cloud nodes' static IPs. Once connected, Erlang distribution is bidirectional — the cloud never needs to know the home IP, and if the home IP changes, the home node reconnects automatically every 5 seconds.

### 1. Generate a shared secret

```bash
mix elixir_gateway.gen.cluster_secret
# or: openssl rand -hex 32
```

Use the exact same 64-character hex string on every node (`CLUSTER_SECRET`).

### 2. Configure the primary node (home)

```bash
CLUSTER_ENABLED=true
CLUSTER_SECRET=<64-char-hex>
NODE_NAME=gateway-home
CLUSTER_PORT=9100
CLUSTER_PEERS=gateway-cloud@203.0.113.10:9100
# NODE_IP left unset → auto-detected
```

### 3. Configure each secondary node (cloud)

```bash
CLUSTER_ENABLED=true
CLUSTER_SECRET=<same-64-char-hex>
NODE_NAME=gateway-cloud
CLUSTER_PORT=9100
NODE_IP=203.0.113.10
CLUSTER_PEERS=
IS_PRIMARY=false
```

Peer addresses in `CLUSTER_PEERS` must follow `node_name@host:port` (comma-separated for multiple peers). Make sure `CLUSTER_PORT` (`9100`) is open on the firewall between nodes.

## Primary vs Secondary Role

All cluster subsystems (cert renewal, cert sync, DNS failover, IP change detection) use `ElixirGateway.Cluster.Role.primary?/0`:

1. `IS_PRIMARY=true` → primary
2. `IS_PRIMARY=false` → secondary
3. `CLUSTER_PEERS` non-empty → primary
4. DNS failover enabled with domains configured → primary
5. Default → primary (single-node mode)

Set `IS_PRIMARY=false` explicitly on secondary nodes so there is no ambiguity.

## Automatic SSL Certificate Sync

Only the **primary** node runs Certbot (see [LETSENCRYPT_SETUP.md](LETSENCRYPT_SETUP.md)). When a cert is issued or renewed, `CertificateManager` pushes the files to all connected peers over encrypted Erlang RPC and triggers `CertStore.reload/0`. When a new secondary connects, the primary automatically syncs all existing HTTP-01 and DNS-01 certs to it.

## DNS Failover (DDNS)

When `DNS_FAILOVER_ENABLED=true`:
- On startup, the primary claims DNS by pointing configured domains to its own public IP.
- Every 5 seconds it checks peer health; if all peers go down and stay down past `DNS_FAILOVER_TIMEOUT` (default `5`s), failover triggers. If peers come back in time, it's cancelled.
- A Quantum job (`IPChangeDetector`) runs every 5 minutes to update DDNS if the node's dynamic public IP changes.

Supported providers: **Namecheap** and **Cloudflare** (you can mix both in the same cluster).

**Recommended — configure `ddns:` per service in `gateway.yaml`:**
```yaml
services:
  site_a:
    target: http://localhost:4000
    domains: [site-a.com]
    ddns:
      provider: namecheap
      record: "@"
      domain: site-a.com
      token: "${SITE_A_DDNS_TOKEN}"

  site_b:
    target: http://localhost:4001
    domains: [site-b.com]
    ddns:
      provider: cloudflare
      record: "@"
      domain: site-b.com
```

For Cloudflare DDNS, set `CLOUDFLARE_API_SECRET` (API token with `Zone / DNS / Edit` permission — zone IDs are auto-discovered).

Alternatively, you can pass domains via `DDNS_DOMAINS` (format `host:domain:token`, using literal `cloudflare` as the token for Cloudflare domains). See [ENVIRONMENT_VARIABLES.md](ENVIRONMENT_VARIABLES.md#dns-failover-ddns).

## Active-Active Load Distribution

When `LOAD_DISTRIBUTION_ENABLED=true`, the primary receives all DNS traffic and distributes requests across connected nodes proportionally to their declared `NODE_WEIGHT`.

```bash
# Primary (e.g. beefy home server)
LOAD_DISTRIBUTION_ENABLED=true
NODE_WEIGHT=70
MIN_REQ_THRESHOLD=20

# Secondary (e.g. smaller cloud VPS)
LOAD_DISTRIBUTION_ENABLED=true
NODE_WEIGHT=30
MIN_REQ_THRESHOLD=20
```

### How routing works

1. **Dynamic weights**: Each node declares its own `NODE_WEIGHT` and shares it over RPC on connect. Adding or removing a node recalculates weights automatically — no central list to maintain.
   - Example: Home (`70`) + Cloud1 (`30`) + Cloud2 (`15`) → `60.9%` / `26.1%` / `13.0%`.
2. **Traffic threshold**: Below `MIN_REQ_THRESHOLD` req/min (default `20`), everything stays local to avoid RPC overhead when traffic is low.
3. **Sticky sessions**: `ConnectionRegistry` keeps an ETS table of sessions (identified by IP + cookie / `X-Session-ID` / WS key, 30-minute inactivity TTL) so returning clients hit the same backend node.
4. **RPC forwarding**: Requests routed to a remote node are sent via Erlang RPC (`RequestForwarder`), and the remote node resolves the local backend URL from its own `gateway.yaml` (so each node can point to its own local ports/IPs).
5. **Failure handling**:
   - If a peer is already disconnected or its backend is unhealthy, health failover routes the request away *before* forwarding.
   - If a peer dies *mid-request*, the gateway returns `502` and **never retries locally** — the request might have already reached the remote backend, so re-running it could cause duplicate side effects.

## Service Health and Failover

`ElixirGateway.Cluster.ServiceHealth` monitors backend services and shares down states across the cluster.

### Enabling health checks

Health checks are **opt-in per service** via `health_path` in `gateway.yaml`. Services without `health_path` are never checked and never fail over.

```yaml
services:
  mysite:
    target: http://localhost:4000
    health_path: /health
    domains:
      - mysite.com
      - "*.mysite.com"
```

### How it works

- Pings `GET <target><health_path>` every **1.5s** with a **500ms** timeout, using a dedicated Finch pool (`ElixirGateway.HealthFinch`) so checks never queue behind user traffic.
- Checks run asynchronously in parallel (`ServiceHealth.TaskSupervisor`), at most one in flight per service.
- Sends a `Host` header derived from the service's shortest domain (`*.mysite.com` → `health.mysite.com`; omitted for `default`).
- **Only HTTP `200` is healthy** — anything else (`204`, `404`, `3xx`, `5xx`, timeout) counts as a failure.
- **Hysteresis**: marked down (`:ko`) after **4** consecutive failures; marked back up (`:ok`) after **3** consecutive successes.
- **Request-path signal**: any forwarding error in `RequestForwarder` casts `ServiceHealth.notify_unhealthy/1`, counting as one failure (never blocks the request).
- **Peer sharing**: down states are stored in ETS (`:elixirgateway_service_health`, only down rows are kept) and broadcast to peers via `GenServer.abcast`.

### Failover rules

Applied in `LoadDistributionRouter` (requires `LOAD_DISTRIBUTION_ENABLED=true`):
- Target node's copy is healthy → keep target.
- Local is down → route to the first connected peer that is healthy **and** configures that service key.
- Pinned peer is down or disconnected → route to local if healthy, else another healthy peer.
- Down everywhere → keep `:local`.
- Sessions are **not** re-pinned on failover, so traffic naturally returns once the original node recovers.

### Known limits

- All nodes must use the same domain/routing keys in `gateway.yaml` (`*.example.com` on one node won't match `api.example.com` on another).
- WebSockets upgrade in `WebSocketUpgradePlug` before `LoadDistributionRouter`, so WebSockets do not fail over.
- `notify_unhealthy` also fires on backend timeouts, so 4 slow/timed-out requests in a row can mark a service down temporarily.

## Monitoring & Admin

- **Admin UI**: `GET /admin/cluster` (protected by `METRICS_AUTH_TOKEN` or private-IP auth). Shows peer status and lets you trigger manual DNS failover (`POST /admin/cluster/failover`).
- **IEx helpers**:
  ```elixir
  ElixirGateway.Cluster.Manager.cluster_healthy?()
  ElixirGateway.Cluster.Manager.peer_health()
  ElixirGateway.Cluster.DNSFailover.status()
  ElixirGateway.Cluster.ServiceHealth.statuses()
  ```
- **Key Prometheus metrics** (`/metrics`):
  - `elixirgateway_cluster_peers_connected`, `elixirgateway_cluster_healthy`, `elixirgateway_cluster_peer_health{peer}`
  - `elixirgateway_dns_failover_state`, `elixirgateway_dns_failover_pending`
  - `elixirgateway_session_registry_active_sessions`
  - `elixirgateway_load_distribution_request_total{target_node}`, `elixirgateway_load_distribution_node_weight{node_name}`, `elixirgateway_load_distribution_total_weight`, `elixirgateway_rpc_forward_duration_milliseconds`
  - `elixirgateway_service_health_healthy{service, node_name}`, `elixirgateway_service_health_transition_total{service, to}`, `elixirgateway_service_health_failover_total{service_key, to}`

## Troubleshooting

- **Nodes won't connect**: Verify `CLUSTER_SECRET` matches on both sides, port `9100` (or your `CLUSTER_PORT`) is open, and `CLUSTER_PEERS` uses `node_name@host:port`.
- **Wrong IP in node name**: Set `NODE_IP` explicitly (especially on cloud VMs behind NAT or with private WireGuard IPs).
- **All traffic stays on primary**: Check `LOAD_DISTRIBUTION_ENABLED=true`, confirm peers are connected, and check `elixirgateway_load_distribution_below_threshold` (traffic might simply be below `MIN_REQ_THRESHOLD`).
- **DNS not updating**: Verify `DNS_FAILOVER_ENABLED=true`, check `CLOUDFLARE_API_SECRET` or Namecheap DDNS password, and confirm `Role.primary?()` is `true` on the node you expect.
