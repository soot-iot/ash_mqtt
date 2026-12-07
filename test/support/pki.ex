defmodule AshMqtt.Test.Pki do
  @moduledoc """
  Throwaway PKI for the mTLS integration tests, made with the `openssl`
  command line tool.

  `write!/1` creates a certificate authority and a server certificate
  in a directory (`docker/pki` for the compose stack, which mounts it
  into the brokers). It has to run before the brokers start:

      MIX_ENV=test mix run --no-start -e 'AshMqtt.Test.Pki.write!()'

  `issue_device!/3` issues a device certificate from that authority
  with the subject the deployment uses, `/O=<tenant_id>/CN=<device_id>`.

  Nothing here is fit for anything but tests: the CA key lies next to
  the certificates, readable by everyone.
  """

  @default_dir "docker/pki"

  @doc "Directory the compose stack mounts into the brokers."
  @spec default_dir() :: String.t()
  def default_dir, do: System.get_env("MQTT_PKI_DIR", @default_dir)

  @doc """
  Create `ca.pem`, `ca.key`, `server.pem` and `server.key` in `dir`.
  Keeps an existing set, so that running brokers and the tests agree.

  The server certificate is valid for `localhost`, `127.0.0.1` and the
  hosts in `:hosts`.
  """
  @spec write!(String.t(), keyword()) :: :ok
  def write!(dir \\ default_dir(), opts \\ []) do
    if File.exists?(Path.join(dir, "server.pem")) do
      :ok
    else
      File.mkdir_p!(dir)
      ca_key = Path.join(dir, "ca.key")
      ca_pem = Path.join(dir, "ca.pem")

      openssl!(
        ~w(req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650) ++
          ["-keyout", ca_key, "-out", ca_pem, "-subj", "/CN=ash_mqtt integration test CA"] ++
          ["-addext", "basicConstraints=critical,CA:TRUE"] ++
          ["-addext", "keyUsage=critical,keyCertSign,cRLSign"]
      )

      hosts = Enum.uniq(["localhost", "127.0.0.1" | Keyword.get(opts, :hosts, [])])
      san = Enum.map_join(hosts, ",", &san_entry/1)

      issue!(dir, dir, "server", "/CN=localhost", """
      subjectAltName=#{san}
      extendedKeyUsage=serverAuth
      """)

      # The brokers run as other users inside their containers.
      for file <- File.ls!(dir), do: File.chmod!(Path.join(dir, file), 0o644)
      :ok
    end
  end

  @doc """
  Issue a server certificate valid for `hosts` from the authority in
  `ca_dir`, into `out_dir`: what the backend's authentication endpoint
  serves HTTPS with. Returns the paths of the certificate and its key.
  """
  @spec issue_server!(String.t(), [String.t()], String.t()) ::
          %{certfile: String.t(), keyfile: String.t()}
  def issue_server!(out_dir, hosts, ca_dir \\ default_dir()) do
    File.mkdir_p!(out_dir)
    name = "server-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

    issue!(ca_dir, out_dir, name, "/CN=#{hd(hosts)}", """
    subjectAltName=#{Enum.map_join(hosts, ",", &san_entry/1)}
    extendedKeyUsage=serverAuth
    """)

    %{certfile: Path.join(out_dir, name <> ".pem"), keyfile: Path.join(out_dir, name <> ".key")}
  end

  @doc """
  A self-signed server certificate for `hosts` that the test authority
  did not issue.
  """
  @spec self_signed_server!(String.t(), [String.t()]) ::
          %{certfile: String.t(), keyfile: String.t()}
  def self_signed_server!(out_dir, hosts) do
    File.mkdir_p!(out_dir)
    name = "rogue-server-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    key = Path.join(out_dir, name <> ".key")
    pem = Path.join(out_dir, name <> ".pem")

    openssl!(
      ~w(req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30) ++
        ["-keyout", key, "-out", pem, "-subj", "/CN=#{hd(hosts)}"] ++
        ["-addext", "subjectAltName=" <> Enum.map_join(hosts, ",", &san_entry/1)]
    )

    %{certfile: pem, keyfile: key}
  end

  @doc """
  Issue a client certificate for a device, into `out_dir`. Returns the
  paths of the certificate and its key.
  """
  @spec issue_device!(String.t(), String.t(), String.t(), String.t()) ::
          %{certfile: String.t(), keyfile: String.t()}
  def issue_device!(out_dir, tenant_id, device_id, ca_dir \\ default_dir()) do
    File.mkdir_p!(out_dir)
    name = "device-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

    issue!(ca_dir, out_dir, name, "/O=#{tenant_id}/CN=#{device_id}", """
    extendedKeyUsage=clientAuth
    """)

    %{certfile: Path.join(out_dir, name <> ".pem"), keyfile: Path.join(out_dir, name <> ".key")}
  end

  @doc """
  A self-signed client certificate that the brokers' CA did not issue.
  """
  @spec self_signed_device!(String.t(), String.t(), String.t()) ::
          %{certfile: String.t(), keyfile: String.t()}
  def self_signed_device!(out_dir, tenant_id, device_id) do
    File.mkdir_p!(out_dir)
    name = "rogue-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    key = Path.join(out_dir, name <> ".key")
    pem = Path.join(out_dir, name <> ".pem")

    openssl!(
      ~w(req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30) ++
        ["-keyout", key, "-out", pem, "-subj", "/O=#{tenant_id}/CN=#{device_id}"]
    )

    %{certfile: pem, keyfile: key}
  end

  @doc "Path of the CA certificate clients verify the brokers with."
  @spec cacertfile(String.t()) :: String.t()
  def cacertfile(dir \\ default_dir()), do: Path.join(dir, "ca.pem")

  defp san_entry(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, _} -> "IP:" <> host
      _ -> "DNS:" <> host
    end
  end

  defp issue!(ca_dir, out_dir, name, subject, extensions) do
    key = Path.join(out_dir, name <> ".key")
    csr = Path.join(out_dir, name <> ".csr")
    ext = Path.join(out_dir, name <> ".ext")
    pem = Path.join(out_dir, name <> ".pem")

    openssl!(
      ~w(req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes) ++
        ["-keyout", key, "-out", csr, "-subj", subject]
    )

    File.write!(ext, extensions)
    serial = "0x" <> Base.encode16(:crypto.strong_rand_bytes(12))

    openssl!(
      ~w(x509 -req -days 3650) ++
        ["-in", csr, "-CA", Path.join(ca_dir, "ca.pem"), "-CAkey", Path.join(ca_dir, "ca.key")] ++
        ["-set_serial", serial, "-out", pem, "-extfile", ext]
    )

    File.rm!(csr)
    File.rm!(ext)
    :ok
  end

  defp openssl!(args) do
    case System.cmd("openssl", args, stderr_to_stdout: true) do
      {_, 0} -> :ok
      {output, status} -> raise "openssl #{Enum.join(args, " ")} failed (#{status}): #{output}"
    end
  end
end
