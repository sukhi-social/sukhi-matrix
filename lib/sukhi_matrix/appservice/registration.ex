# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.AppService.Registration do
  @moduledoc """
  One application service's registration (Application Service API,
  "Registration"): who it is, the two tokens, where it listens, and the
  names it owns.

  A registration comes from a JSON file (`SukhiMatrix.AppService.load!/0`),
  which may leave the tokens out and give them another way, so that a
  secret is not in a file that is kept in a repository:

    1. the environment variable `MATRIX_APPSERVICE_<ID>_AS_TOKEN` (and
       `_HS_TOKEN`), `<ID>` the `id` in capitals, anything but a letter or
       digit made `_` (a podman secret given as an environment variable);
    2. `as_token_file` / `hs_token_file`: a file (relative to the registration's
       directory), such as a podman secret mounted under `/run/secrets`;
    3. `as_token` / `hs_token` in the file.

  `server_name` is the name of the server it is registered on (default: ours),
  so that several servers in one process can each have their own.

  A namespace's `regex` is matched against the whole ID (`@loka_.*:sukhi.social`),
  from its first character to its last.

  The tokens are never in what `inspect/1` shows.
  """

  @derive {Inspect, except: [:as_token, :hs_token]}
  @enforce_keys [:id, :as_token, :hs_token, :sender_localpart, :server_name]
  defstruct [
    :id,
    :url,
    :as_token,
    :hs_token,
    :sender_localpart,
    :server_name,
    users: [],
    aliases: [],
    rooms: []
  ]

  @type namespace :: %{exclusive: boolean(), regex: Regex.t(), source: String.t()}
  @type t :: %__MODULE__{
          id: String.t(),
          url: String.t() | nil,
          as_token: String.t(),
          hs_token: String.t(),
          sender_localpart: String.t(),
          server_name: String.t(),
          users: [namespace()],
          aliases: [namespace()],
          rooms: [namespace()]
        }

  @min_token 32

  @doc """
  Read a registration from its JSON object. `opts`: `:dir` (where files named
  in it are), `:env` (a function from a variable's name to its value or nil;
  default `System.get_env/1`), `:server_name` (default ours).
  """
  @spec parse(map(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def parse(map, opts \\ [])

  def parse(%{} = map, opts) do
    with {:ok, id} <- id(map["id"]),
         {:ok, url} <- url(id, map["url"]),
         {:ok, as_token} <- token(id, map, "as_token", opts),
         {:ok, hs_token} <- token(id, map, "hs_token", opts),
         :ok <- different(id, as_token, hs_token),
         {:ok, sender} <- sender(id, map["sender_localpart"]),
         {:ok, users} <- namespace(id, map, "users"),
         {:ok, aliases} <- namespace(id, map, "aliases"),
         {:ok, rooms} <- namespace(id, map, "rooms"),
         {:ok, server_name} <- server_name(id, map["server_name"], opts) do
      {:ok,
       %__MODULE__{
         id: id,
         url: url,
         as_token: as_token,
         hs_token: hs_token,
         sender_localpart: sender,
         server_name: server_name,
         users: users,
         aliases: aliases,
         rooms: rooms
       }}
    end
  end

  def parse(_other, _opts), do: {:error, "a registration must be a JSON object"}

  @doc "The Matrix ID of the service's own user."
  @spec sender(t()) :: String.t()
  def sender(%__MODULE__{sender_localpart: part, server_name: server}),
    do: "@" <> part <> ":" <> server

  @doc "Is `id` (a user, alias or room ID) in one of its `kind` namespaces?"
  @spec match?(t(), :users | :aliases | :rooms, String.t()) :: boolean()
  def match?(%__MODULE__{} = reg, kind, id) when is_binary(id),
    do: Enum.any?(Map.fetch!(reg, kind), &Regex.match?(&1.regex, id))

  @doc "Is `id` in one of its `kind` namespaces that it holds alone?"
  @spec exclusive?(t(), :users | :aliases | :rooms, String.t()) :: boolean()
  def exclusive?(%__MODULE__{} = reg, kind, id) when is_binary(id),
    do: Enum.any?(Map.fetch!(reg, kind), &(&1.exclusive and Regex.match?(&1.regex, id)))

  # ── fields ──────────────────────────────────────────────────────────────

  defp id(id) when is_binary(id) do
    if Regex.match?(~r/\A[A-Za-z0-9._-]{1,64}\z/, id),
      do: {:ok, id},
      else: {:error, "id must be 1 to 64 letters, digits, '.', '_' or '-'"}
  end

  defp id(_), do: {:error, "id is required"}

  defp url(_id, nil), do: {:ok, nil}

  defp url(id, url) when is_binary(url) do
    uri = URI.parse(url)
    https? = uri.scheme == "https" and is_binary(uri.host) and uri.host != ""
    http? = uri.scheme == "http" and is_binary(uri.host) and uri.host != ""

    cond do
      https? ->
        {:ok, String.trim_trailing(url, "/")}

      http? and Application.get_env(:sukhi_matrix, :allow_http_appservice, false) ->
        {:ok, String.trim_trailing(url, "/")}

      true ->
        {:error, "#{id}: url must be https"}
    end
  end

  defp url(id, _), do: {:error, "#{id}: url must be a string or null"}

  defp token(id, map, field, opts) do
    env = Keyword.get(opts, :env, &System.get_env/1)

    var =
      "MATRIX_APPSERVICE_" <>
        String.upcase(String.replace(id, ~r/[^A-Za-z0-9]/, "_")) <> "_" <> String.upcase(field)

    value =
      cond do
        v = env.(var) -> {:ok, v}
        file = map[field <> "_file"] -> read(file, opts[:dir])
        true -> {:ok, map[field]}
      end

    case value do
      {:ok, t} when is_binary(t) ->
        t = String.trim(t)

        if byte_size(t) >= @min_token,
          do: {:ok, t},
          else: {:error, "#{id}: #{field} must be at least #{@min_token} characters"}

      {:ok, _} ->
        {:error, "#{id}: #{field} is required"}

      {:error, reason} ->
        {:error, "#{id}: #{field}_file #{reason}"}
    end
  end

  defp read(file, dir) when is_binary(file) do
    case File.read(Path.expand(file, dir || ".")) do
      {:ok, content} -> {:ok, content}
      {:error, reason} -> {:error, "cannot be read (#{reason})"}
    end
  end

  defp read(_, _), do: {:error, "must be a path"}

  defp different(id, t, t), do: {:error, "#{id}: as_token and hs_token must differ"}
  defp different(_, _, _), do: :ok

  defp sender(id, part) when is_binary(part) do
    if Regex.match?(~r{\A[a-z0-9._=\-/+]+\z}, part),
      do: {:ok, part},
      else: {:error, "#{id}: sender_localpart is not a Matrix localpart"}
  end

  defp sender(id, _), do: {:error, "#{id}: sender_localpart is required"}

  defp server_name(_id, nil, opts),
    do: {:ok, Keyword.get(opts, :server_name) || SukhiMatrix.server_name()}

  defp server_name(_id, name, _opts) when is_binary(name) and name != "", do: {:ok, name}
  defp server_name(id, _, _), do: {:error, "#{id}: server_name must be a string"}

  defp namespace(id, map, kind) do
    case get_in(map, ["namespaces", kind]) do
      nil -> {:ok, []}
      list when is_list(list) -> entries(id, kind, list)
      _ -> {:error, "#{id}: namespaces.#{kind} must be a list"}
    end
  end

  defp entries(id, kind, list) do
    Enum.reduce_while(list, {:ok, []}, fn entry, {:ok, acc} ->
      case entry(id, kind, entry) do
        {:ok, e} -> {:cont, {:ok, acc ++ [e]}}
        error -> {:halt, error}
      end
    end)
  end

  defp entry(id, kind, %{"regex" => source} = e) when is_binary(source) do
    exclusive = Map.get(e, "exclusive", false)

    with true <-
           is_boolean(exclusive) || {:error, "#{id}: #{kind} exclusive must be true or false"},
         {:ok, regex} <- compile(source) do
      {:ok, %{exclusive: exclusive, regex: regex, source: source}}
    else
      {:error, "" <> _ = reason} -> {:error, "#{id}: #{kind} #{reason}"}
      {:error, _} -> {:error, "#{id}: #{kind} regex does not compile"}
    end
  end

  defp entry(id, kind, _), do: {:error, "#{id}: each of namespaces.#{kind} needs a regex"}

  defp compile(source) do
    case Regex.compile("\\A(?:" <> source <> ")\\z", "u") do
      {:ok, r} -> {:ok, r}
      {:error, _} -> {:error, "regex does not compile"}
    end
  end
end
