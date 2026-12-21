# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.AppService do
  @moduledoc """
  Application services (Application Service API): a program of ours or of a
  friend that has users of its own on this server, bridges to something
  else, and talks to us over https with two tokens.

    * `as_token`: the service calls us (`/_matrix/client/...`) with it, as
      `Authorization: Bearer` (`?access_token=` only with
      `MATRIX_APPSERVICE_QUERY_TOKEN=1`: a URL is logged), and `?user_id=` to act as
      one of its users. It is checked here and never goes to sukhi
      (`SukhiMatrix.Auth` asks `authenticate/1` first).
    * `hs_token`: we call the service (`SukhiMatrix.AppService.Client`) with it,
      to hand it events (`Outbox`, `Sender`), to ask whether a user or alias it
      owns exists, and to ping it.

  The registrations are read once, at start (`load!/0`), from the JSON files
  in `MATRIX_APPSERVICE_DIR` (`SukhiMatrix.AppService.Registration`); a
  bad one stops the start. The URL of a service is only ever that of a
  registration: nothing a user or a remote server says can add one.

  A name in an `exclusive` namespace is the service's: no sukhi account can sign
  in as it (`M_EXCLUSIVE`), and nobody else can make an alias in it.

  Not served: the ephemeral, to-device and device-list parts of a
  transaction, third-party lookups (`/thirdparty`), and `m.login.application_service`
  tokens with a device (`inhibit_login` is always on).
  """

  alias SukhiMatrix.{Accounts, Auth}
  alias SukhiMatrix.AppService.{Client, Registration, Users}
  alias SukhiMatrix.Federation.Self
  alias SukhiMatrix.Store.Directory, as: DirStore

  require Logger

  @key {__MODULE__, :registrations}

  # ── the registrations ───────────────────────────────────────────────────

  @doc """
  Read the registrations from `:appservice_dir` (none if it is not set) and
  keep them. Raises if one is wrong: a service that cannot be trusted is not
  to be half-started.
  """
  @spec load!() :: :ok
  def load! do
    case Application.get_env(:sukhi_matrix, :appservice_dir) do
      nil ->
        set([])

      dir ->
        case load_dir(dir) do
          {:ok, regs} -> set(regs)
          {:error, message} -> raise "appservice registration: " <> message
        end
    end
  end

  @doc "Read every `*.json` in `dir` (in name order): `{:ok, registrations}` or the first fault."
  @spec load_dir(String.t(), keyword()) :: {:ok, [Registration.t()]} | {:error, String.t()}
  def load_dir(dir, opts \\ []) do
    files = dir |> Path.join("*.json") |> Path.wildcard() |> Enum.sort()

    files
    |> Enum.reduce_while({:ok, []}, fn file, {:ok, acc} ->
      name = Path.basename(file)

      with {:read, {:ok, text}} <- {:read, File.read(file)},
           {:json, {:ok, map}} <- {:json, JSON.decode(text)},
           {:ok, reg} <- Registration.parse(map, [dir: dir] ++ opts) do
        {:cont, {:ok, acc ++ [reg]}}
      else
        {:read, _} -> {:halt, {:error, "#{name} cannot be read"}}
        {:json, _} -> {:halt, {:error, "#{name} is not JSON"}}
        {:error, message} -> {:halt, {:error, message}}
      end
    end)
    |> case do
      {:ok, regs} -> with :ok <- check(regs), do: {:ok, regs}
      error -> error
    end
  end

  @doc "Keep these as the registrations (checked as a set)."
  @spec set([Registration.t()]) :: :ok
  def set(regs) do
    case check(regs) do
      :ok -> :persistent_term.put(@key, regs)
      {:error, message} -> raise "appservice registration: " <> message
    end
  end

  @doc "Forget them all."
  @spec reset() :: :ok
  def reset do
    _ = :persistent_term.erase(@key)
    :ok
  end

  @spec all() :: [Registration.t()]
  def all, do: :persistent_term.get(@key, [])

  @spec get(String.t()) :: Registration.t() | nil
  def get(id), do: Enum.find(all(), &(&1.id == id))

  defp check(regs) do
    ids = Enum.map(regs, & &1.id)
    tokens = Enum.flat_map(regs, &[&1.as_token, &1.hs_token])

    cond do
      length(Enum.uniq(ids)) != length(ids) ->
        {:error, "two registrations have the same id"}

      length(Enum.uniq(tokens)) != length(tokens) ->
        {:error, "two tokens are the same"}

      bad = Enum.find(regs, &(not Self.hosts?(&1.server_name))) ->
        {:error, "#{bad.id}: this process does not answer to #{bad.server_name}"}

      true ->
        :ok
    end
  end

  # ── who is calling ──────────────────────────────────────────────────────

  @doc """
  If the request carries an application service's `as_token`: who it acts as.
  `:none` if it carries another token (or none), which `SukhiMatrix.Auth` then
  checks as sukhi's. The tokens are compared in constant time.
  """
  @spec authenticate(Plug.Conn.t()) :: :none | {:ok, Auth.t()} | Auth.error()
  def authenticate(%Plug.Conn{} = conn) do
    with token when is_binary(token) <- token(conn),
         %Registration{} = reg <- by_token(token) do
      masquerade(reg, Plug.Conn.fetch_query_params(conn).query_params["user_id"])
    else
      _ -> :none
    end
  end

  @doc "The service whose `as_token` this is."
  @spec by_token(String.t()) :: Registration.t() | nil
  def by_token(token) do
    # every one is compared, so the time does not say which was near
    all()
    |> Enum.map(&{&1, Plug.Crypto.secure_compare(&1.as_token, token)})
    |> Enum.find_value(fn {reg, same?} -> if same?, do: reg end)
  end

  defp token(conn) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      ["Bearer " <> t | _] when t != "" -> String.trim(t)
      # a URL ends up in logs; only a service that cannot send a header is let
      _ -> if query_token?(), do: Plug.Conn.fetch_query_params(conn).query_params["access_token"]
    end
  end

  defp query_token?, do: Application.get_env(:sukhi_matrix, :appservice_query_token, false)

  # `?user_id=` is one of the service's users; none is the service's own user
  defp masquerade(reg, param) when param in [nil, ""] do
    sender = Registration.sender(reg)
    :ok = Users.ensure(reg.id, sender)
    {:ok, as_user(reg, sender)}
  end

  defp masquerade(reg, user_id) when is_binary(user_id) do
    sender = Registration.sender(reg)

    cond do
      user_id == sender ->
        :ok = Users.ensure(reg.id, sender)
        {:ok, as_user(reg, sender)}

      not in_server?(reg, user_id) or not Registration.match?(reg, :users, user_id) ->
        denied("M_EXCLUSIVE", "This application service does not have that user in its namespace")

      Users.owner(user_id) != reg.id ->
        denied("M_FORBIDDEN", "This application service has not registered that user")

      true ->
        {:ok, as_user(reg, user_id)}
    end
  end

  defp denied(code, text), do: {:error, 403, %{"errcode" => code, "error" => text}}

  defp as_user(reg, user_id),
    do: %Auth{
      user_id: user_id,
      device_id: "appservice",
      sub: "appservice:" <> reg.id,
      appservice: reg.id
    }

  defp in_server?(reg, user_id), do: Self.domain(user_id) == reg.server_name

  # ── what is theirs ──────────────────────────────────────────────────────

  @doc "Is this user ID one an application service holds alone (or is its own user)?"
  @spec exclusive_user?(String.t()) :: boolean()
  def exclusive_user?(user_id) do
    Enum.any?(all(), fn reg ->
      in_server?(reg, user_id) and
        (user_id == Registration.sender(reg) or Registration.exclusive?(reg, :users, user_id))
    end)
  end

  @doc "May `who` make this alias? Not one an application service holds, unless it is that service."
  @spec alias_allowed?(Auth.t(), String.t()) :: boolean()
  def alias_allowed?(%Auth{appservice: id}, name) do
    case Enum.filter(all(), &Registration.exclusive?(&1, :aliases, name)) do
      [] -> true
      owners -> id != nil and Enum.any?(owners, &(&1.id == id))
    end
  end

  # ── making users: POST /register ────────────────────────────────────────

  @doc """
  `POST /register` with `type: m.login.application_service`: the service makes
  one of its users. Nobody else registers here: accounts are sukhi's.
  """
  @spec register(Plug.Conn.t(), map()) :: {pos_integer(), map()}
  def register(conn, body) do
    case token(conn) && by_token(token(conn)) do
      nil ->
        error(403, "M_FORBIDDEN", "Accounts are made in sukhi, not here")

      %Registration{} = reg ->
        register_user(reg, body)
    end
  end

  defp register_user(reg, %{"type" => "m.login.application_service", "username" => name})
       when is_binary(name) do
    user_id = "@" <> name <> ":" <> reg.server_name

    cond do
      not Regex.match?(~r"\A[a-z0-9._=\-/+]{1,255}\z", name) ->
        error(400, "M_INVALID_USERNAME", "That is not a good name")

      user_id != Registration.sender(reg) and not Registration.match?(reg, :users, user_id) ->
        error(400, "M_EXCLUSIVE", "That name is not in this application service's namespace")

      Accounts.localpart_taken?(name) ->
        error(400, "M_USER_IN_USE", "That name is a sukhi account's")

      true ->
        case Users.register(reg.id, user_id) do
          :ok -> {200, %{"user_id" => user_id}}
          {:error, :taken} -> error(400, "M_USER_IN_USE", "That name is taken")
        end
    end
  end

  defp register_user(_reg, %{"type" => "m.login.application_service"}),
    do: error(400, "M_INVALID_PARAM", "username is required")

  defp register_user(_reg, _), do: error(400, "M_FORBIDDEN", "Only m.login.application_service")

  # ── asking the service ──────────────────────────────────────────────────

  @doc """
  Is this user there? A user in a service's namespace that we do not know is
  asked of the service (`GET /users/{userId}`), which makes it before it answers
  200. `:registered` or `:unknown`.
  """
  @spec ensure_user(String.t()) :: :registered | :unknown
  def ensure_user(user_id) do
    case holder(:users, user_id) do
      nil ->
        :unknown

      reg ->
        if Users.owner(user_id),
          do: :registered,
          else: asked(reg, "/users/" <> enc(user_id), fn -> Users.owner(user_id) end)
    end
  end

  @doc "Is there a room with this alias? Asked of the service that has the alias in its namespace."
  @spec ensure_alias(String.t()) :: :registered | :unknown
  def ensure_alias(name) do
    case holder(:aliases, name) do
      nil ->
        :unknown

      reg ->
        if DirStore.find_alias(name),
          do: :registered,
          else: asked(reg, "/rooms/" <> enc(name), fn -> DirStore.find_alias(name) end)
    end
  end

  defp holder(kind, id) do
    Enum.find(
      all(),
      &(&1.url != nil and in_server?(&1, id) and Registration.match?(&1, kind, id))
    )
  end

  defp asked(reg, path, found?) do
    case Client.get(reg, path) do
      {:ok, 200, _} ->
        if found?.(), do: :registered, else: :unknown

      {:ok, _, _} ->
        :unknown

      {:error, reason} ->
        Logger.warning("appservice #{reg.id} could not be asked: #{inspect(reason)}")
        :unknown
    end
  end

  defp enc(s), do: URI.encode(s, &URI.char_unreserved?/1)

  @doc "`POST /appservice/{appserviceId}/ping`: does the service answer us?"
  @spec ping(Auth.t(), String.t(), map()) :: {pos_integer(), map()}
  def ping(%Auth{appservice: id}, id, body) when is_binary(id) do
    reg = get(id)

    cond do
      reg == nil or reg.url == nil ->
        error(400, "M_URL_NOT_SET", "This application service has no URL")

      true ->
        txn =
          if is_binary(body["transaction_id"]),
            do: %{"transaction_id" => body["transaction_id"]},
            else: %{}

        start = System.monotonic_time(:millisecond)

        case Client.post(reg, "/ping", txn) do
          {:ok, 200, _} ->
            {200, %{"duration_ms" => System.monotonic_time(:millisecond) - start}}

          {:ok, _status, _} ->
            error(502, "M_BAD_STATUS", "The application service did not answer 200")

          {:error, :timeout} ->
            error(504, "M_CONNECTION_TIMEOUT", "The application service did not answer in time")

          {:error, _} ->
            error(502, "M_CONNECTION_FAILED", "The application service could not be reached")
        end
    end
  end

  def ping(%Auth{}, _id, _body), do: error(403, "M_FORBIDDEN", "Not this application service")

  defp error(status, code, text), do: {status, %{"errcode" => code, "error" => text}}
end
