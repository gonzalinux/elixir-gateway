defmodule ElixirGatewayWeb.RateLimitBypassCookieTest do
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn
  alias ElixirGateway.Cluster.{ConnectionRegistry, LoadDistributor}

  setup do
    b = Bypass.open()

    old =
      for k <- [:cluster, :gateway, :rate_limit_bypass_token],
          do: {k, Application.get_env(:elixirgateway, k)}

    Application.put_env(:elixirgateway, :cluster,
      enabled: true,
      secret: "s",
      node_name: "t",
      peers: [],
      load_distribution: [
        enabled: true,
        node_weight: 70,
        min_requests_threshold: 20,
        window_seconds: 60
      ]
    )

    Application.put_env(:elixirgateway, :gateway,
      services: %{"example.test" => "http://localhost:#{b.port}"},
      rate_limit: []
    )

    Application.put_env(:elixirgateway, :rate_limit_bypass_token, "dummy")
    start_supervised!(ConnectionRegistry)
    start_supervised!(LoadDistributor)

    on_exit(fn ->
      for {k, v} <- old,
          do:
            if(v,
              do: Application.put_env(:elixirgateway, k, v),
              else: Application.delete_env(:elixirgateway, k)
            )
    end)

    Bypass.stub(b, "GET", "/ping", fn c -> resp(c, 200, "pong") end)
    :ok
  end

  defp req(headers) do
    c = conn(:get, "https://example.test/ping") |> put_req_header("user-agent", "Mozilla/5.0")
    c = Enum.reduce(headers, c, fn {k, v}, c -> put_req_header(c, k, v) end)
    ElixirGatewayWeb.Endpoint.call(c, ElixirGatewayWeb.Endpoint.init([]))
  end

  test "without bypass header", do: assert(req([]).status == 200)
  test "wrong bypass token", do: assert(req([{"x-ratelimit-bypass-token", "no"}]).status == 200)
  test "with bypass token", do: assert(req([{"x-ratelimit-bypass-token", "dummy"}]).status == 200)

  test "bypass token + affinity cookie",
    do:
      assert(
        req([{"x-ratelimit-bypass-token", "dummy"}, {"cookie", "_elixirgateway_key=abc"}]).status ==
          200
      )
end
