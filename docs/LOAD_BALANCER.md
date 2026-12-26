# Load Distribution

Quick overview of active-active load distribution in ElixirGateway. For full architecture, failover rules, metrics, and troubleshooting, see [CLUSTERING.md](CLUSTERING.md#active-active-load-distribution).

## How it works

DNS points to the primary node, which distributes traffic to connected secondary nodes based on capacity weights:

- **Weight-based routing**: Each node declares its own `NODE_WEIGHT` and shares it via RPC on connect. Traffic is split proportionally (e.g. `70` + `30` = `70%` / `30%`).
- **Session affinity**: `ConnectionRegistry` keeps sticky sessions (ETS with 30-min TTL) so a client keeps hitting the same backend node.
- **Traffic threshold**: Below `MIN_REQ_THRESHOLD` req/min, all traffic stays local so idle nodes don't pay RPC latency.
- **Service health failover**: If a service has `health_path` configured in `gateway.yaml` and goes down on the target node, `LoadDistributionRouter` reroutes requests to a healthy peer. If a peer dies mid-request, the gateway returns `502` instead of retrying locally (to avoid duplicating side effects).
- **Dynamic membership**: Nodes can join or leave without editing other nodes' configs.

## Configuration

Requires `CLUSTER_ENABLED=true`:

```bash
LOAD_DISTRIBUTION_ENABLED=true
NODE_WEIGHT=70          # relative capacity of this node
MIN_REQ_THRESHOLD=20    # req/min below which all traffic stays local
```
