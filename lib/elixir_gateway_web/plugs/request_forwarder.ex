defmodule ElixirGatewayWeb.Plugs.RequestForwarder do
  @moduledoc """
  Forwards HTTP requests to target services using Finch for high performance.
  """
  use ElixirGateway.Cluster.RPC
  import Plug.Conn
  require Logger

  alias ElixirGateway.Cluster.Config

  @default_timeout_seconds 30
  @max_body_length 20_000_000
  @body_read_length 1_000_000
  @body_read_timeout 15_000
  # Latest conn returned by read_body/2. The adapter tracks how much of the
  # body has been read, and Bandit drains whatever it thinks is unread after
  # the response; replying with a stale conn makes it consume the next
  # keep-alive request instead.
  @body_conn_key {__MODULE__, :body_conn}
  @hex_chars ~c"0123456789abcdefABCDEF"

  def init(opts), do: opts

  def call(conn, opts) do
    # Bandit reuses the process for keep-alive requests; never leak a conn
    # from the previous request on this connection
    Process.delete(@body_conn_key)

    # Check target_node assignment from LoadDistributionRouter
    target_node = conn.assigns[:target_node]

    case target_node do
      :local ->
        process_locally(conn, opts)

      {:remote, node} ->
        # Forward to remote node via RPC
        Logger.info("Forwarding request to remote node: #{node}")
        forward_to_remote_node(conn, node)

      nil ->
        # No target_node assigned, fall back to legacy behavior
        # This happens when LoadDistributionRouter is not in the pipeline
        case ElixirGateway.Cluster.ConnectionRegistry.get_node(conn) do
          :local ->
            process_locally(conn, opts)

          {:remote, node} ->
            Logger.info("Request affinity points to remote node: #{node}")
            forward_to_remote_node(conn, node)

          :new_session ->
            # New session without load distribution routing - process locally
            process_locally(conn, opts)

          :not_clustered ->
            process_locally(conn, opts)
        end
    end
  end

  defp process_locally(conn, _opts) do
    # Record request for load distribution tracking
    if Config.load_distribution_enabled?() do
      ElixirGateway.Cluster.LoadDistributor.record_request(node())
    end

    target_url = conn.assigns[:target_url]

    if target_url do
      forward_request(conn, target_url)
    else
      conn
    end
  end

  defp forward_to_remote_node(conn, node) do
    start_time = System.monotonic_time()

    timeout_seconds = conn.assigns[:timeout] || @default_timeout_seconds
    timeout_ms = round(timeout_seconds * 1000)

    body = get_request_body(conn)
    conn = take_body_conn(conn)

    # Serialize request data for RPC call
    request_data = %{
      method: conn.method,
      path: conn.request_path,
      query: conn.query_string,
      headers: conn.req_headers,
      body: body,
      target_url: conn.assigns[:target_url],
      original_host: conn.assigns[:original_host],
      timeout_ms: timeout_ms
    }

    # Forward via RPC with a 5s buffer on top of the backend request timeout
    case rpc_call(node, {:execute_forwarded_request, request_data}, timeout_ms + 5_000) do
      {:ok, status, headers, body} ->
        # Record successful forwarded request
        if Config.load_distribution_enabled?() do
          ElixirGateway.Cluster.LoadDistributor.record_request(node)
        end

        duration = System.monotonic_time() - start_time
        duration_ms = System.convert_time_unit(duration, :native, :millisecond)
        emit_rpc_telemetry(node, :ok, duration)

        Logger.info(
          "Load distributor: RPC forwarding successful to #{node} - Status: #{status}, Duration: #{duration_ms}ms"
        )

        conn
        |> put_response_headers(headers)
        |> send_resp(status, body)
        |> halt()

      # Disconnected peers are already routed away by LoadDistributionRouter's
      # health failover, so this one went down after routing, possibly mid-call.
      # It may already have sent the request to its backend, so running it here
      # could execute it twice. Never fall back.
      {:error, :node_down} ->
        duration = System.monotonic_time() - start_time
        duration_ms = System.convert_time_unit(duration, :native, :millisecond)
        emit_rpc_telemetry(node, :nodedown, duration)

        Logger.error(
          "Load distributor: Remote node #{node} went down during the request (after #{duration_ms}ms), returning 502"
        )

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(502, Jason.encode!(%{error: "Service unavailable"}))
        |> halt()

      {:error, reason} ->
        duration = System.monotonic_time() - start_time
        emit_rpc_telemetry(node, :error, duration)

        Logger.error("RPC forwarding failed: #{inspect(reason)}")

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(502, Jason.encode!(%{error: "Service unavailable"}))
        |> halt()
    end
  end

  @impl true
  @doc """
  Executes a forwarded request on the remote node.

  This function is called via RPC from the primary node. It receives the
  serialized request data, makes the backend request using Finch, and
  returns the response.

  Returns:
  - `{:ok, status, headers, body}` on success
  - `{:error, reason}` on failure
  """
  def handle_rpc({:execute_forwarded_request, request_data}) do
    Logger.info("Executing RPC forwarded request: #{request_data.method} #{request_data.path}")

    try do
      # Re-resolve the target URL on this node using local service configuration.
      # This ensures each node uses its own service URLs rather than the primary's
      # pre-resolved URL (which may point to localhost ports that don't exist here).
      with {:ok, target_url} <- resolve_local_service(request_data.original_host) do
        full_url = build_target_url(target_url, request_data.path, request_data.query)

        finch_request =
          Finch.build(
            String.upcase(request_data.method),
            full_url,
            request_data.headers,
            request_data.body
          )

        timeout_ms = Map.get(request_data, :timeout_ms, @default_timeout_seconds * 1000)

        case Finch.request(finch_request, ElixirGateway.Finch,
               receive_timeout: timeout_ms,
               request_timeout: timeout_ms
             ) do
          {:ok, response} ->
            Logger.info("RPC forwarded request succeeded: #{response.status}")
            {:ok, response.status, response.headers, response.body}

          {:error, reason} ->
            Logger.error("RPC forwarded request failed: #{inspect(reason)}")
            {:error, reason}
        end
      end
    rescue
      error ->
        Logger.error("RPC forwarded request error: #{inspect(error)}")
        {:error, error}
    end
  end

  defp resolve_local_service(host) do
    case ElixirGatewayWeb.Plugs.DomainRouter.resolve_service(host) do
      nil ->
        Logger.error("Service not configured on this node for host: #{host}")
        {:error, :service_not_configured}

      url ->
        {:ok, url}
    end
  end

  defp forward_request(conn, target_url) do
    start_time = System.monotonic_time()

    try do
      # Build the target URL with path and query string
      full_url = build_target_url(target_url, conn.request_path, conn.query_string)

      Logger.info(
        "Forwarding #{conn.method} request to: #{full_url} (Originally #{conn.assigns.original_host}"
      )

      # Prepare headers (exclude hop-by-hop headers)
      headers = prepare_headers(conn)

      # Stream the request body instead of buffering it whole in memory.
      # Small bodies (single chunk) are still sent as a plain binary.
      body = request_body(conn)

      # Build Finch request
      method = String.upcase(conn.method)
      finch_request = Finch.build(method, full_url, headers, body)

      timeout_ms = round((conn.assigns[:timeout] || @default_timeout_seconds) * 1000)

      # Stream the backend response to the client chunk by chunk
      case stream_backend_request(finch_request, conn, timeout_ms) do
        {:ok, conn, status} ->
          duration = System.monotonic_time() - start_time
          log_request(conn, status, duration)
          halt(conn)

        {:closed, conn, status} ->
          duration = System.monotonic_time() - start_time
          log_request(conn, status || 499, duration)
          halt(conn)

        {:error, reason, conn} ->
          duration = System.monotonic_time() - start_time
          Logger.error("Request forwarding failed: #{inspect(reason)}")
          log_request(conn, 502, duration)

          ElixirGateway.Cluster.ServiceHealth.notify_unhealthy(conn.assigns[:service_key])

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(502, Jason.encode!(%{error: "Service unavailable"}))
          |> halt()
      end
    rescue
      error ->
        duration = System.monotonic_time() - start_time
        Logger.error("Request forwarding error: #{inspect(error)}")
        conn = take_body_conn(conn)
        log_request(conn, 500, duration)

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(500, Jason.encode!(%{error: "Internal server error"}))
        |> halt()
    end
  end

  defp build_target_url(base_url, path, query_string) do
    url = base_url <> encode_target(path)

    if query_string != "" do
      url <> "?" <> encode_target(query_string)
    else
      url
    end
  end

  # Clients may send raw bytes Mint refuses in a request target (`?tag=energético`,
  # spaces, backticks). Percent-encode them, keeping valid `%XX` escapes as they are
  # so already-encoded URLs are never double-encoded. Mirrors Mint's own check.
  defp encode_target(target), do: encode_target(target, [])

  defp encode_target(<<?%, a, b, rest::binary>>, acc)
       when a in @hex_chars and b in @hex_chars do
    encode_target(rest, [acc, ?%, a, b])
  end

  defp encode_target(<<char, rest::binary>>, acc) do
    if URI.char_unescaped?(char) do
      encode_target(rest, [acc, char])
    else
      encode_target(rest, [acc, ?%, Base.encode16(<<char>>)])
    end
  end

  defp encode_target(<<>>, acc), do: IO.iodata_to_binary(acc)

  defp prepare_headers(conn) do
    # Plug/Bandit already lowercases request header names
    filtered = Enum.reject(conn.req_headers, fn {name, _value} -> excluded_req_header?(name) end)

    original_host = conn.assigns[:original_host] || conn.host
    headers = [{"host", original_host} | filtered]

    case Logger.metadata()[:request_id] do
      nil -> headers
      request_id -> [{"x-request-id", request_id} | headers]
    end
  end

  defp excluded_req_header?(name)
       when name in [
              "connection",
              "keep-alive",
              "proxy-authenticate",
              "proxy-authorization",
              "te",
              "trailer",
              "transfer-encoding",
              "upgrade",
              "host"
            ],
       do: true

  defp excluded_req_header?(_), do: false

  defp put_response_headers(conn, headers) do
    Enum.reduce(headers, conn, fn {name, value}, acc_conn ->
      downcased = String.downcase(name)

      cond do
        excluded_resp_header?(downcased) ->
          acc_conn

        downcased == "set-cookie" ->
          prepend_resp_headers(acc_conn, [{"set-cookie", value}])

        true ->
          put_resp_header(acc_conn, downcased, value)
      end
    end)
  end

  defp excluded_resp_header?(name) when name in ["connection", "keep-alive", "transfer-encoding"],
    do: true

  defp excluded_resp_header?(_), do: false

  defp request_body(conn) do
    case read_body_chunk(conn) do
      {:ok, chunk, _conn} ->
        chunk

      {:more, chunk, conn} ->
        {:stream, Stream.concat([chunk], request_body_stream(conn))}

      {:error, reason} ->
        raise "failed to read request body: #{inspect(reason)}"
    end
  end

  defp request_body_stream(conn) do
    Stream.unfold(conn, fn
      :done ->
        nil

      conn ->
        case read_body_chunk(conn) do
          {:ok, "", _conn} ->
            nil

          {:ok, chunk, _conn} ->
            {chunk, :done}

          {:more, chunk, conn} ->
            {chunk, conn}

          {:error, reason} ->
            raise "failed to read request body: #{inspect(reason)}"
        end
    end)
  end

  defp read_body_chunk(conn) do
    case Plug.Conn.read_body(conn,
           length: @max_body_length,
           read_length: @body_read_length,
           read_timeout: @body_read_timeout
         ) do
      {:error, _reason} = error ->
        error

      {status, chunk, conn} ->
        Process.put(@body_conn_key, conn)
        {status, chunk, conn}
    end
  end

  # Returns the conn from the most recent body read (see @body_conn_key), or
  # `conn` if the body was never read
  defp take_body_conn(conn) do
    Process.delete(@body_conn_key) || conn
  end

  defp get_request_body(conn) do
    read_raw_body(conn, "")
  end

  defp read_raw_body(conn, acc_body) do
    case read_body_chunk(conn) do
      {:ok, body, _conn} -> acc_body <> body
      # For large binary files, read in chunks
      {:more, partial_body, conn} -> read_raw_body(conn, acc_body <> partial_body)
      {:error, _reason} -> acc_body
    end
  end

  defp stream_backend_request(finch_request, conn, timeout_ms) do
    case Finch.stream_while(
           finch_request,
           ElixirGateway.Finch,
           default_acc(conn),
           &handle_backend_response/2,
           receive_timeout: timeout_ms,
           request_timeout: timeout_ms
         ) do
      {:ok, %{conn: conn, status: status, chunked: true, client_disconnected: true}} ->
        {:closed, conn, status}

      {:ok, %{conn: conn, status: status, chunked: true}} ->
        {:ok, conn, status}

      {:ok, %{conn: conn, status: status, headers: headers}} ->
        status = status || 200

        conn =
          conn
          |> put_response_headers(headers)
          |> send_resp(status, "")

        {:ok, conn, status}

      {:error, reason, %{chunked: true, conn: conn, status: status}} ->
        Logger.error("Backend stream interrupted mid-response: #{inspect(reason)}")
        {:closed, conn, status}

      {:error, reason, %{conn: conn}} ->
        {:error, reason, take_body_conn(conn)}
    end
  end

  # Finch has sent the whole request body before the status arrives, so the
  # body has been fully read by now; respond on the conn that knows it
  defp handle_backend_response({:status, status}, acc) do
    {:cont, %{acc | status: status, conn: take_body_conn(acc.conn)}}
  end

  defp handle_backend_response({:headers, headers}, acc) do
    {:cont, %{acc | headers: headers}}
  end

  defp handle_backend_response({:data, data}, acc) do
    acc = ensure_response_started(acc)

    case chunk(acc.conn, data) do
      {:ok, conn} -> {:cont, %{acc | conn: conn}}
      {:error, :closed} -> {:halt, %{acc | client_disconnected: true}}
    end
  end

  defp handle_backend_response(_event, acc), do: {:cont, acc}

  defp ensure_response_started(%{chunked: true} = acc), do: acc

  defp ensure_response_started(%{conn: conn, status: status, headers: headers} = acc) do
    conn =
      conn
      |> put_response_headers(headers)
      |> send_chunked(status)

    %{acc | conn: conn, chunked: true}
  end

  defp default_acc(conn) do
    %{conn: conn, status: nil, headers: [], chunked: false, client_disconnected: false}
  end

  defp log_request(conn, status, duration_native) do
    duration_ms = System.convert_time_unit(duration_native, :native, :millisecond)

    Logger.info([
      "method=",
      conn.method,
      " path=",
      conn.request_path,
      " status=",
      to_string(status),
      " duration=",
      to_string(duration_ms),
      "ms",
      " target=",
      conn.assigns[:target_url] || "unknown"
    ])

    # Emit telemetry event
    emit_telemetry(conn, status, duration_native)
  end

  defp emit_telemetry(conn, status, duration_native) do
    # Paths and unregistered hosts are unbounded (bot scans), so they are left to the
    # logs; metric labels only carry bounded values.
    host = conn.assigns[:original_host] || get_req_header(conn, "host") |> List.first()

    metadata = %{
      method: String.upcase(conn.method),
      status: to_string(status),
      target_service: conn.assigns[:target_url] || "unknown",
      host: ElixirGatewayWeb.Plugs.DomainRouter.metrics_host(host)
    }

    :telemetry.execute(
      [:elixirgateway, :request, :complete],
      %{duration: duration_native},
      metadata
    )
  end

  defp emit_rpc_telemetry(destination_node, status, duration_native) do
    duration_ms = System.convert_time_unit(duration_native, :native, :millisecond)

    :telemetry.execute(
      [:elixirgateway, :rpc, :forward],
      %{duration: duration_ms},
      %{
        destination_node: to_string(destination_node),
        status: to_string(status)
      }
    )
  end
end
