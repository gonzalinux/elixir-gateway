# Structured Logging (Grafana Alloy → VictoriaLogs)

ElixirGateway supports dual-output logging: stdout keeps its normal human-readable console format, while structured JSON lines are written to a file for Grafana Alloy to tail and ship to VictoriaLogs (or any Loki-compatible endpoint).

## How It Works

```
ElixirGateway ─► stdout (plain text, unchanged)
              ─► /app/logs/app.json.log (JSON lines, via ElixirGateway.JsonLogHandler)
                    └─► Grafana Alloy (tails file, adds labels & structured metadata)
                          └─► VictoriaLogs
```

- `ElixirGateway.JsonLogHandler` (`lib/elixir_gateway/json_log_handler.ex`) attaches a second OTP logger handler using `:logger_std_h` (so there are no file-process linking issues).
- Each line is a flat JSON object with `timestamp`, `level`, `message`, `node`, and top-level metadata fields (`request_id`, `pid`, `line`, etc.).
- Disabled by default; enabled automatically when `JSON_LOG_PATH` is set.

## Configuration

In `docker-compose.yml`, the `gateway` container already sets `JSON_LOG_PATH=/app/logs/app.json.log` and shares the `logs` volume with the `alloy` sidecar (`grafana/alloy:v1.22.0`).

Add these two variables to your `.env`:

```bash
LOG_AGGREGATOR_URL=http://your-victorialogs:9428/insert/loki/api/v1/push
DEPLOY_ENV=home   # attached as the "deploy" label (e.g. home, cloud1)
```

The Alloy pipeline lives in `alloy/config.alloy`. It:
- Tails `/app/logs/app.json.log`
- Promotes `level` and `node` to stream labels, plus static labels `app` and `deploy`
- Attaches `request_id`, `line`, and `pid` as structured metadata
- Parses `timestamp` (`RFC3339`) and sets `message` as the log body

## Querying in VictoriaLogs

```logsql
# All gateway logs
{app="elixir-gateway"}

# Filter by deployment
{app="elixir-gateway", deploy="home"}

# Errors only
{app="elixir-gateway", level="error"}

# Trace a single request
{app="elixir-gateway"} | request_id:"abc123"
```

## Notes

- VictoriaLogs needs to be `>= v0.41.0` for structured metadata support (tested on `v1.48.0`).
- `request_id` is populated by `Plug.RequestId` in the Phoenix endpoint.
- The `/app/logs` directory is created and chowned to `gateway:gateway` in the `Dockerfile` so the mounted Docker volume has the right permissions on first boot.
