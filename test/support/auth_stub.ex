defmodule AshMqtt.Test.AuthStub do
  @moduledoc """
  A small HTTP or HTTPS server that stands in for the backend's broker
  authentication endpoint in the mTLS integration tests. It implements
  the contract described in `AshMqtt.BrokerConfig.EMQX.Auth`:

    * `POST <any path>` with a JSON body of `clientid`, `username`,
      `cert_common_name`, `cert_subject` and `peerhost`;
    * without the `authorization: Bearer <secret>` header: `401`;
    * no certificate fields: `{"result": "ignore"}`;
    * `cert_common_name == clientid`, the device is registered and
      `username` is its tenant: `{"result": "allow", "is_superuser": false}`;
    * anything else: `{"result": "deny"}`.

  `set_mode/2` replaces that decision with a fixed answer, to play a
  backend that is misconfigured.

  Every request is kept and can be read back with `requests/1`.
  """

  use GenServer

  @type mode :: :contract | :allow_all | {:status, pos_integer()}

  defstruct [:listen, :port, :secret, :acceptor, devices: %{}, requests: [], mode: :contract]

  @listen_opts [:binary, active: false, reuseaddr: true, packet: :raw, backlog: 64]

  @doc """
  Start the server on a free port of all interfaces (the broker reaches
  it from inside its container). Options: `:secret` (required) and
  `:tls`, a map with the `:certfile` and `:keyfile` to serve HTTPS
  with (see `AshMqtt.Test.Pki.issue_server!/3`); plain HTTP without.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "The TCP port the server listens on."
  @spec port(pid()) :: pos_integer()
  def port(stub), do: GenServer.call(stub, :port)

  @doc "Register a device the endpoint lets in."
  @spec register(pid(), String.t(), String.t()) :: :ok
  def register(stub, tenant_id, device_id),
    do: GenServer.call(stub, {:register, tenant_id, device_id})

  @doc "How the endpoint decides from now on."
  @spec set_mode(pid(), mode()) :: :ok
  def set_mode(stub, mode), do: GenServer.call(stub, {:set_mode, mode})

  @doc """
  The requests received so far, oldest first: maps with `:path`,
  `:headers` (lower-case names), `:body` (decoded JSON or `nil`) and
  `:answer`.
  """
  @spec requests(pid()) :: [map()]
  def requests(stub), do: GenServer.call(stub, :requests)

  @impl true
  def init(opts) do
    secret = Keyword.fetch!(opts, :secret)

    {listen, port} =
      case Keyword.get(opts, :tls) do
        nil ->
          {:ok, socket} = :gen_tcp.listen(0, @listen_opts)
          {:ok, port} = :inet.port(socket)
          {{:gen_tcp, socket}, port}

        %{certfile: certfile, keyfile: keyfile} ->
          {:ok, _} = Application.ensure_all_started(:ssl)

          {:ok, socket} =
            :ssl.listen(
              0,
              @listen_opts ++
                [certfile: String.to_charlist(certfile), keyfile: String.to_charlist(keyfile)]
            )

          {:ok, {_address, port}} = :ssl.sockname(socket)
          {{:ssl, socket}, port}
      end

    server = self()
    acceptor = spawn_link(fn -> accept_loop(listen, server) end)
    {:ok, %__MODULE__{listen: listen, port: port, secret: secret, acceptor: acceptor}}
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, state.port, state}
  def handle_call(:requests, _from, state), do: {:reply, Enum.reverse(state.requests), state}
  def handle_call({:set_mode, mode}, _from, state), do: {:reply, :ok, %{state | mode: mode}}

  def handle_call({:register, tenant_id, device_id}, _from, state) do
    {:reply, :ok, %{state | devices: Map.put(state.devices, device_id, tenant_id)}}
  end

  def handle_call({:request, request}, _from, state) do
    answer = decide(request, state)
    {:reply, answer, %{state | requests: [Map.put(request, :answer, answer) | state.requests]}}
  end

  defp decide(request, state) do
    authorized? = request.headers["authorization"] == "Bearer " <> state.secret

    case {authorized?, state.mode, request.body} do
      {false, _, _} -> {401, nil}
      {true, {:status, status}, _} -> {status, nil}
      {true, :allow_all, _} -> {200, %{result: "allow", is_superuser: false}}
      {true, :contract, %{} = body} -> {200, contract(body, state.devices)}
      {true, :contract, _} -> {400, nil}
    end
  end

  defp contract(%{"cert_common_name" => cn, "cert_subject" => subject}, _devices)
       when cn in ["", nil] and subject in ["", nil],
       do: %{result: "ignore"}

  defp contract(%{"cert_common_name" => cn, "clientid" => cn, "username" => username}, devices) do
    case devices do
      %{^cn => ^username} -> %{result: "allow", is_superuser: false}
      _ -> %{result: "deny"}
    end
  end

  defp contract(_body, _devices), do: %{result: "deny"}

  # ─── HTTP/1.1, just enough for EMQX's client ────────────────────────────

  defp accept_loop({:gen_tcp, listen}, server) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        pid = spawn(fn -> serve({:gen_tcp, socket}, server, "") end)
        _ = :gen_tcp.controlling_process(socket, pid)
        accept_loop({:gen_tcp, listen}, server)

      {:error, _} ->
        :ok
    end
  end

  defp accept_loop({:ssl, listen}, server) do
    case :ssl.transport_accept(listen) do
      {:ok, socket} ->
        pid = spawn(fn -> handshake(socket, server) end)
        _ = :ssl.controlling_process(socket, pid)
        accept_loop({:ssl, listen}, server)

      {:error, _} ->
        :ok
    end
  end

  # A client that does not trust the certificate ends the handshake;
  # no request is ever read from it.
  defp handshake(socket, server) do
    case :ssl.handshake(socket, 10_000) do
      {:ok, socket} -> serve({:ssl, socket}, server, "")
      {:error, _} -> :ok
    end
  end

  # Connections are kept alive and may carry pipelined requests.
  defp serve(socket, server, buffer) do
    case read_request(socket, buffer) do
      {:ok, request, rest} ->
        {status, body} = GenServer.call(server, {:request, request})
        :ok = send_data(socket, response(status, body))
        serve(socket, server, rest)

      :closed ->
        close(socket)
    end
  catch
    :exit, _ -> close(socket)
  end

  defp send_data({transport, socket}, data), do: transport.send(socket, data)
  defp close({transport, socket}), do: transport.close(socket)

  defp read_request(socket, buffer) do
    case String.split(buffer, "\r\n\r\n", parts: 2) do
      [head, rest] ->
        [request_line | header_lines] = String.split(head, "\r\n")
        [_method, path | _] = String.split(request_line, " ")

        headers =
          Map.new(header_lines, fn line ->
            [name, value] = String.split(line, ":", parts: 2)
            {String.downcase(name), String.trim(value)}
          end)

        length = String.to_integer(Map.get(headers, "content-length", "0"))

        with {:ok, body, rest} <- read_body(socket, rest, length) do
          {:ok, %{path: path, headers: headers, body: decode(body)}, rest}
        end

      [_incomplete] ->
        with {:ok, more} <- recv(socket), do: read_request(socket, buffer <> more)
    end
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, map} -> map
      _ -> nil
    end
  end

  defp read_body(_socket, buffer, length) when byte_size(buffer) >= length do
    <<body::binary-size(^length), rest::binary>> = buffer
    {:ok, body, rest}
  end

  defp read_body(socket, buffer, length) do
    with {:ok, more} <- recv(socket), do: read_body(socket, buffer <> more, length)
  end

  defp recv({transport, socket}) do
    case transport.recv(socket, 0, 60_000) do
      {:ok, data} -> {:ok, data}
      {:error, _} -> :closed
    end
  end

  defp response(status, nil) do
    "HTTP/1.1 #{status} #{reason(status)}\r\ncontent-length: 0\r\n\r\n"
  end

  defp response(status, body) do
    json = Jason.encode!(body)

    "HTTP/1.1 #{status} #{reason(status)}\r\ncontent-type: application/json\r\n" <>
      "content-length: #{byte_size(json)}\r\n\r\n" <> json
  end

  defp reason(200), do: "OK"
  defp reason(401), do: "Unauthorized"
  defp reason(_), do: "Status"
end
