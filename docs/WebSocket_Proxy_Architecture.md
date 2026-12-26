# WebSocket Proxy Architecture

ElixirGateway proxies WebSocket connections (including Phoenix LiveView) transparently to backend services using the same `gateway.yaml` domain mapping as HTTP traffic.

## Pipeline Position

```elixir
pipeline :gateway do
  plug(ElixirGatewayWeb.Plugs.BotBlocker)
  plug(ElixirGatewayWeb.Plugs.RateLimiter)
  plug(ElixirGatewayWeb.Plugs.WebSocketUpgradePlug)
  plug(ElixirGatewayWeb.Plugs.DomainRouter)
  plug(ElixirGatewayWeb.Plugs.HttpsRedirectPlug)
  plug(ElixirGatewayWeb.Plugs.LoadDistributionRouter)
  plug(ElixirGatewayWeb.Plugs.RequestForwarder)
end
```

WebSocket upgrades pass through `BotBlocker` and `RateLimiter`, then get intercepted by `WebSocketUpgradePlug` and upgraded via `WebSockAdapter`. Because upgrade happens before `LoadDistributionRouter`, WebSocket connections are always handled locally and do **not** participate in load distribution or service health failover.

## Components

### 1. `WebSocketUpgradePlug`
`lib/elixir_gateway_web/plugs/websocket_upgrade_plug.ex`

- Detects WebSocket upgrade requests (`Connection: Upgrade` and `Upgrade: websocket`).
- Resolves the backend target from the configured services (exact domain, wildcard, or `default_any`). Returns `404` if no service matches.
- Converts `http://` → `ws://` and `https://` → `wss://`, keeping path and query string.
- Preserves `origin`, `cookie`, and `authorization` headers for session/CSRF validation (important for Phoenix LiveView) while updating `host` to match the backend.
- Upgrades the connection and hands it off to `EnhancedGunWebSocketHandler`.

### 2. `EnhancedGunWebSocketHandler`
`lib/elixir_gateway_web/handlers/enhanced_gun_websocket_handler.ex`

- Implements the `WebSock` behaviour.
- Opens **one dedicated Gun connection per client WebSocket**, owned by the handler process and closed on terminate (upgraded WebSocket connections cannot be reused, so they are not pooled).
- Forwards all frame types (`text`, `binary`, `ping`, `pong`, `close`) bidirectionally.
- Handles backend disconnects with exponential backoff reconnection and queues outgoing client frames in memory while reconnecting.

## Connection Flow

```
Client ◄── WebSock ──► EnhancedGunWebSocketHandler ◄── Gun WS ──► Backend Service
```

1. Client sends HTTP upgrade request → `WebSocketUpgradePlug` validates and upgrades it.
2. Handler opens a Gun TCP/TLS connection to the backend and sends the WebSocket upgrade.
3. Client frames arrive in `handle_in/2` and go to `:gun.ws_send/3`.
4. Backend frames arrive as `:gun_ws` messages in `handle_info/2` and are replied to the client.

## Configuration

No extra service config is needed — any service in `gateway.yaml` automatically supports WebSockets.

Tuning options live in `config/config.exs` under `:websocket`:

```elixir
config :elixirgateway, :websocket,
  upgrade_timeout: 30_000,
  reconnect: [
    max_attempts: 3,
    initial_backoff: 1000,
    max_backoff: 30_000,
    backoff_multiplier: 2
  ],
  message_queue: [
    max_size: 100,
    timeout: 30_000
  ]
```
