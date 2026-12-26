# Known Issues and Risks

Open questions and potential problems identified during design. Revisit before
starting each implementation phase.

---

## ~~Custom ACME Client Complexity~~ ✅ RESOLVED

~~**Issue:** The `AcmeClient` module for custom domain cert issuance is estimated at~~
~~~150 lines but realistically closer to 400-500 once account registration, order~~
~~creation, authorization fetching, challenge polling, certificate download, key~~
~~generation, and error handling are all covered.~~

**Resolution:** No custom ACME client is built. Certbot handles all cert issuance —
both owned domains (via Quantum job) and custom user domains (via `CertbotRunner`
called from `CustomDomainRegistry`). Account key management, order lifecycle, and
error handling are all delegated to certbot.

---

## ~~ACME Account Key Not Specified~~ ✅ RESOLVED

~~**Issue:** The custom domain cert spec does not mention ACME account key management.~~
~~Let's Encrypt requires a keypair to be registered once as an account and reused~~
~~across all subsequent cert orders.~~

**Resolution:** Certbot manages the account key automatically under its own data
directory. No Elixir-side key management is needed.

---

## ~~Cert Reload Mechanism~~ ✅ RESOLVED

~~**Issue:** The spec proposed a `USR1` Unix signal to tell the gateway to reload~~
~~wildcard certs after acme.sh renews them.~~

**Resolution:** No Unix signals and no `acme.sh`. `CertbotRunner` handles both HTTP-01
and DNS-01 (Cloudflare plugin) certs and calls `CertStore.reload()` directly after
`System.cmd` returns.

---

## ~~Three Cert Management Systems~~ ✅ RESOLVED (One System)

**Resolution:** One tool (`certbot` + `certbot-dns-cloudflare`), invoked by Elixir via
`CertbotRunner`, writing to one directory tree (`/app/certbot/config/live/`):
- HTTP-01 (webroot) for regular domains (and future custom domains)
- DNS-01 (`--dns-cloudflare`) for wildcard certs (`dns_challenge: true` in `gateway.yaml`)

`SiteEncrypt` and `acme.sh` are both out of the picture.

---

## ~~CertRenewalScheduler Is Unnecessary as a Separate Process~~ ✅ RESOLVED

~~**Issue:** The spec introduces `CertRenewalScheduler` as its own GenServer.~~

**Resolution:** No separate `CertRenewalScheduler` process. The Quantum daily job
handles renewal for both owned domains (from `gateway.yaml`) and custom domains
(from `custom_domains.json`) in a single pass. `CustomDomainRegistry` handles
retry scheduling for pending certs internally.

---

## ~~YAML Parser Dependency~~ ✅ RESOLVED

~~**Issue:** `gateway.yaml` requires a YAML parsing library (`yaml_elixir`).~~

**Resolution:** `yaml_elixir` is already added and in use by `ConfigLoader`.

---

## Certbot Latency for Custom Domain Issuance

**Issue:** Certbot takes ~30–60 seconds per cert issuance. For owned domains (renewed
daily by a background job) this is invisible to users. For custom domain registration,
the user sees a "pending" state for up to 60 seconds before HTTPS becomes available.

**Current risk:** Acceptable. The registration flow is async and writeinone is expected
to poll `GET /custom-domains/:domain` and surface an appropriate UI state.

**Mitigation if needed:** Show a progress indicator in the writeinone UI. The 30–60s
window is comparable to other "DNS propagation" UX patterns users are familiar with.

---

## Certbot Docker Image Size

**Issue:** Adding certbot (Python + dependencies) to the Elixir Docker image adds
approximately 100MB.

**Current risk:** Accepted tradeoff. Certbot must be in the container because
`CertbotRunner` calls it via `System.cmd`. A sidecar container approach would avoid
the size increase but adds orchestration complexity that is not justified at current scale.

---

## ~~Webroot Plug Must Precede BotBlocker, RateLimiter, and DomainRouter~~ ✅ RESOLVED

**Resolution:** `AcmeChallengePlug` is mounted in `router.ex` under `scope "/.well-known"`
with no pipeline, before the catch-all `:gateway` scope — so it bypasses `BotBlocker`,
`RateLimiter`, `WebSocketUpgradePlug`, and `DomainRouter`.

---

## ~~CertStore Must Start Before Endpoint~~ ✅ RESOLVED

**Resolution:** `CertStore` starts before `Endpoint` in `ElixirGateway.Application`,
and `CertStore.populate/0` upserts new entries before deleting stale ones so live TLS
handshakes never see an empty ETS table.

---

## Cluster Sync at Scale

**Issue:** When a secondary node first joins the cluster, `CertificateManager` syncs
certs from the primary. For a small number of domains this is fine. If writeinone grows
to thousands of custom domains, syncing all cert files on node join could be slow.

**Current risk:** Not a problem now.

**Mitigation when needed:** Make sync incremental — secondary requests only certs it
does not already have by comparing a manifest of `{domain, issued_at}` pairs rather
than transferring all files blindly.

---

## ~~Certbot Concurrency & Non-Blocking `System.cmd`~~ ✅ RESOLVED

**Resolution:** `CertbotRunner` serializes all certbot invocations in a `:queue` and
runs each one inside `Task.Supervisor.async_nolink` (`CertbotRunner.TaskSupervisor`),
so the GenServer never blocks and concurrent certbot lock errors cannot happen.

---

## Wildcard Routing Patterns vs HTTP-01 Cert Coverage

**Issue:** `gateway.yaml` declares routing patterns like `*.seveneat.com` and
`*.en2fe.com`. Certbot HTTP-01 cannot issue wildcard certs, so no cert exists for
`sub.seveneat.com`. A TLS request to any subdomain of a Namecheap-managed domain will
fail the SNI lookup in `CertStore` and the TLS handshake will fail.

**Current risk:** Low — those wildcard routing patterns exist to catch subdomains for
routing purposes and nothing currently uses them over HTTPS. But it should be
explicitly acknowledged so it is not mistaken for a bug when encountered.

**Accepted limitation:** Wildcard HTTPS is only available for Cloudflare-managed domains
(DNS-01 via `certbot-dns-cloudflare`). Namecheap domains get a cert for the root domain
only. Subdomain HTTPS on Namecheap domains requires either moving to Cloudflare or
registering each subdomain explicitly.

---

## ~~Quantum vs Simple Timer for Renewal Job~~ ✅ RESOLVED

**Resolution:** Quantum was already a dependency (used by `IPChangeDetector`), so
`ElixirGateway.Cluster.Jobs.CertRenewal` was added as a daily Quantum job (`0 2 * * *`)
alongside it, plus an initial check on `CertbotRunner` startup.

---

## Let's Encrypt Rate Limits for Custom Domains

**Issue:** Let's Encrypt allows 300 new certificate orders per 3 hours per account.
If writeinone runs a promotion and many users add custom domains simultaneously, this
limit could be hit.

**Current risk:** Low. Only affects paid users with custom domains.

**Mitigation when needed:** Queue cert issuance with a rate-aware scheduler. Show
users a "your certificate is queued" state rather than failing.
