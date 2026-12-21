# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.FakeServer do
  @moduledoc """
  Another homeserver, as far as these tests need one: a name, an ed25519 key,
  the key document, events it signs, and calls it makes on us. Every
  request we send to its name goes to `handler` (default: 404) and is also
  sent to the test process as `{:fed_request, name, request}`.
  """
  import Plug.Test

  alias SukhiMatrix.Federation.{Transport.Loopback, XMatrix}
  alias SukhiMatrix.Pdu

  defstruct [:name, :key, :public, :key_id, :pid]

  def start(name, handler \\ fn _ -> {404, %{"errcode" => "M_UNRECOGNIZED"}} end) do
    {public, seed} = :crypto.generate_key(:eddsa, :ed25519)
    version = "k" <> Integer.to_string(System.unique_integer([:positive]))

    key =
      Polyjuice.Util.Ed25519.SigningKey.from_base64(Base.encode64(seed, padding: false), version)

    {:ok, agent} = Agent.start_link(fn -> %{handler: handler, key_hits: 0} end)

    server = %__MODULE__{
      name: name,
      key: key,
      public: Base.encode64(public, padding: false),
      key_id: "ed25519:" <> version,
      pid: agent
    }

    test = self()

    Loopback.register(name, fn request ->
      send(test, {:fed_request, name, request})

      case request.uri do
        "/_matrix/key/v2/server" ->
          Agent.update(agent, &%{&1 | key_hits: &1.key_hits + 1})
          {200, key_document(server)}

        _ ->
          Agent.get(agent, & &1.handler).(request)
      end
    end)

    server
  end

  def set_handler(%{pid: pid}, handler), do: Agent.update(pid, &%{&1 | handler: handler})
  def key_hits(%{pid: pid}), do: Agent.get(pid, & &1.key_hits)

  def key_document(server, opts \\ []) do
    until = Keyword.get(opts, :valid_until_ts, System.system_time(:millisecond) + 86_400_000)

    doc = %{
      "server_name" => server.name,
      "valid_until_ts" => until,
      "verify_keys" => %{server.key_id => %{"key" => server.public}},
      "old_verify_keys" => Keyword.get(opts, :old, %{})
    }

    {:ok, signed} = Polyjuice.Util.JSON.sign(doc, server.name, server.key)
    signed
  end

  @doc "Call us (`SukhiMatrix.Web`) as this server, signed. Returns the Plug conn."
  def call(server, method, path, body \\ :none, opts \\ []) do
    destination = Keyword.get(opts, :destination, "sukhi.social")
    signer = Keyword.get(opts, :key, server.key)
    origin = Keyword.get(opts, :origin, server.name)

    signed_uri = Keyword.get(opts, :signed_path, path)

    auth =
      Keyword.get_lazy(opts, :authorization, fn ->
        XMatrix.sign(method, signed_uri, origin, destination, body, signer)
      end)

    conn =
      case body do
        :none -> conn(String.to_atom(String.downcase(method)), path)
        body -> conn(String.to_atom(String.downcase(method)), path, JSON.encode!(body))
      end

    conn =
      conn
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("authorization", auth)

    SukhiMatrix.Web.call(conn, [])
  end

  def json(conn), do: JSON.decode!(conn.resp_body)

  @doc "An event this server made: sealed (hashes, signature, event ID)."
  def event(server, version, fields) do
    {:ok, pdu} = Pdu.seal(version, fields, server.name, server.key)
    pdu
  end
end
