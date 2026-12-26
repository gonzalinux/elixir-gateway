# Let's Encrypt SSL Setup

ElixirGateway manages Let's Encrypt certificates directly with `certbot`. Certificates are loaded into an ETS table (`ElixirGateway.CertStore`) and served dynamically per domain via Bandit's SNI callback — no server restarts needed when certs are issued or renewed.

## How It Works

1. At startup, `ConfigLoader` reads `gateway.yaml` and splits SSL-enabled domains into:
   - **HTTP-01 domains**: standard domains (`api.example.com`). Validated over HTTP via `/.well-known/acme-challenge/` (served by `AcmeChallengePlug`, which bypasses bot blocking and rate limiting).
   - **DNS-01 wildcard domains**: entries marked with `dns_challenge: true` (`*.example.com`). Validated via Cloudflare DNS-01 using `certbot-dns-cloudflare`. One cert covers both `example.com` and `*.example.com`.
2. `CertbotRunner` runs certbot commands sequentially in a queue (certbot uses a lock file, so only one can run at a time) inside a supervised task.
3. On success, `CertStore` reloads its ETS table non-destructively (upserts new entries, removes stale ones, never leaves the table empty during live traffic).
4. A daily Quantum job (`ElixirGateway.Cluster.Jobs.CertRenewal`, runs at `02:00` UTC and once at startup) checks each domain and queues renewal if the cert is missing or has fewer than **30 days** left.

## Prerequisites

- `LETSENCRYPT_EMAIL` set in your environment (required by certbot).
- `certbot` installed (already included in the Docker image, along with `certbot-dns-cloudflare`). For bare-metal installs, you can run `make install-certbot`.
- For **HTTP-01**: port `80` must reach the gateway's HTTP listener (e.g. port-forwarded to `HTTP_PORT`), and DNS A records must point to your server.
- For **DNS-01 wildcards**: Cloudflare DNS credentials in `dns_providers/cloudflare.ini`.

## Configuring SSL in `gateway.yaml`

### Standard domain (HTTP-01)

```yaml
services:
  myapi:
    target: http://192.168.1.10:8080
    domains:
      - api.example.com
    ssl: true
```

`ssl: true` issues the cert and redirects HTTP requests to HTTPS (`HttpsRedirectPlug`). If you want to serve both HTTP and HTTPS without redirecting:

```yaml
    ssl:
      enabled: true
      force_https: false
```

### Wildcard domain (DNS-01 via Cloudflare)

Wildcards cannot be issued over HTTP-01, so mark the domain with `dns_challenge: true`:

```yaml
services:
  myapp:
    target: http://192.168.1.10:4000
    domains:
      - name: "*.example.com"
        dns_challenge: true
      - example.com
    ssl: true
```

Then set up your Cloudflare credentials on the host:

1. Copy the template:
   ```bash
   cp dns_providers/cloudflare.example.ini dns_providers/cloudflare.ini
   ```
2. Put a Cloudflare API token with **Zone / DNS / Edit** permission into `dns_providers/cloudflare.ini`:
   ```ini
   dns_cloudflare_api_token = YOUR_CLOUDFLARE_API_TOKEN_HERE
   ```
3. `cloudflare.ini` is gitignored. `docker-compose.yml` mounts `./dns_providers` read-only into `/app/certbot/dns_providers/` inside the container.

Note: If you previously had an HTTP-01 cert for `example.com` and switch it to `dns_challenge: true`, `CertRenewal` detects that `*.example.com` is missing from the cert's SANs and automatically re-issues it via DNS-01.

## Storage Paths

Configured under `:cert_store` in `config/config.exs`:

| Key | Default Path |
|-----|--------------|
| `certbot_config_dir` | `/app/certbot/config` (persisted in Docker `certs` volume) |
| `certbot_work_dir` | `/app/certbot/work` |
| `certbot_logs_dir` | `/app/certbot/logs` |
| `acme_webroot` | `/app/certbot/webroot` |
| `cloudflare_credentials` | `/app/certbot/dns_providers/cloudflare.ini` |
| `dev_cert_dir` | `priv/certs` (fallback self-signed `cert.pem` / `key.pem` in dev/test) |

## Cluster Mode (Primary vs Secondary)

In a cluster, **only the primary node** runs certbot. This prevents multiple nodes from fighting over ACME challenges or burning Let's Encrypt rate limits.

- **Primary** (`Role.primary?() == true`): issues and renews all HTTP-01 and DNS-01 certs, then pushes them to connected peers via `CertificateManager` over encrypted Erlang RPC. Also syncs all existing certs automatically when a peer connects.
- **Secondary** (`IS_PRIMARY=false`): skips `CertRenewal`, receives cert files from the primary into its local certbot config dir, and reloads `CertStore`.

## Verification & Troubleshooting

Check the cert served for a domain:
```bash
openssl s_client -connect api.example.com:443 -servername api.example.com </dev/null 2>/dev/null | openssl x509 -noout -dates -subject
```

Trigger a manual renewal check from a running release/IEx shell:
```elixir
ElixirGateway.Cluster.Jobs.CertRenewal.run()
```

Common issues:
- **`LETSENCRYPT_EMAIL env var is required for certbot`**: Set `LETSENCRYPT_EMAIL` in `.env`.
- **HTTP-01 challenge fails**: Check that `http://<domain>/.well-known/acme-challenge/test` reaches the gateway on port 80 and that DNS points to this server.
- **DNS-01 challenge fails**: Check `dns_providers/cloudflare.ini` permissions and make sure the token has `Zone / DNS / Edit` for that zone.
- **Browser shows self-signed cert**: `CertStore` fell back to `priv/certs/{cert,key}.pem` because no matching cert was found in `/app/certbot/config/live/`. Check gateway logs for `CertbotRunner` errors.
