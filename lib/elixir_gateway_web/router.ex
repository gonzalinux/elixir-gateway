defmodule ElixirGatewayWeb.Router do
  use ElixirGatewayWeb, :router

  pipeline :gateway do
    # First, so its headers also reach responses halted by the plugs below
    plug(ElixirGatewayWeb.Plugs.SecurityHeadersPlug)
    # Plugs below read cookies, including on rate-limit bypass requests
    plug(:fetch_cookies)
    plug(ElixirGatewayWeb.Plugs.BotBlocker)
    plug(ElixirGatewayWeb.Plugs.RateLimiter)
    plug(ElixirGatewayWeb.Plugs.WebSocketUpgradePlug)
    plug(ElixirGatewayWeb.Plugs.DomainRouter)
    plug(ElixirGatewayWeb.Plugs.HttpsRedirectPlug)
    plug(ElixirGatewayWeb.Plugs.LoadDistributionRouter)
    plug(ElixirGatewayWeb.Plugs.RequestForwarder)
  end

  pipeline :metrics_auth do
    plug(ElixirGatewayWeb.Plugs.MetricsAuthPlug)
  end

  pipeline :admin_auth do
    plug(:accepts, ["html", "json"])
    plug(ElixirGatewayWeb.Plugs.MetricsAuthPlug)
  end

  # ACME HTTP-01 challenge responses — no pipeline, bypasses BotBlocker/RateLimiter/DomainRouter
  scope "/.well-known" do
    forward("/acme-challenge", ElixirGatewayWeb.Plugs.AcmeChallengePlug)
  end

  # Health check endpoints (must come before rate limiting)
  scope "/health", ElixirGatewayWeb do
    get("/", HealthController, :check)
    get("/ready", HealthController, :ready)
    get("/live", HealthController, :live)
  end

  # PromEx metrics endpoint (must come before catch-all)
  scope "/" do
    pipe_through(:metrics_auth)
    forward("/metrics", PromEx.Plug, prom_ex_module: ElixirGateway.PromEx)
  end

  # Cluster admin UI (private network only)
  scope "/admin", ElixirGatewayWeb do
    pipe_through(:admin_auth)
    get("/cluster", AdminController, :index)
    get("/cluster/status", AdminController, :status)
    post("/cluster/failover", AdminController, :trigger_failover)
  end

  # Gateway routes - catch all remaining requests
  scope "/", ElixirGatewayWeb do
    pipe_through(:gateway)

    # Match all paths and methods that weren't caught above
    match(:*, "/*path", GatewayController, :proxy)
  end
end
