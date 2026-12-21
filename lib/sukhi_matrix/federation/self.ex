# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.Self do
  @moduledoc """
  Who "we" are, for federation: the one place the federation code asks for
  its own server name and signing key.

  Everything else in `SukhiMatrix.Federation` takes the name (`me`) as an
  argument, and a job carries it in its args. Today there is one name; when a
  process answers to several (virtual servers), this module is what learns to
  pick by `Host`, and `names/0`, `hosts?/1`, `signer/1` are what change.
  """

  alias SukhiMatrix.ServerKeys

  @doc "The name used where the caller has no better one (a client's request)."
  @spec default() :: String.t()
  def default, do: SukhiMatrix.server_name()

  @doc "Every server name this process answers to."
  @spec names() :: [String.t()]
  def names, do: [default()]

  @doc "Does this process answer to `name`?"
  @spec hosts?(String.t()) :: boolean()
  def hosts?(name), do: name in names()

  @doc "The signer of `me`: a function, so the key never travels in a message."
  @spec signer(String.t()) :: SukhiMatrix.Room.Events.signer()
  def signer(me), do: fn -> {me, ServerKeys.signing_key()} end

  @doc "Is `user_id` a user of one of our names?"
  @spec local_user?(String.t()) :: boolean()
  def local_user?(user_id), do: SukhiMatrix.local_user?(user_id)

  @doc "The server name of a Matrix ID (`@a:b`, `!r:b`, `#a:b`, `$e:b`), or nil."
  @spec domain(String.t()) :: String.t() | nil
  def domain(<<c, rest::binary>>) when c in [?@, ?!, ?#, ?$] do
    case String.split(rest, ":", parts: 2) do
      [_, domain] when domain != "" -> domain
      _ -> nil
    end
  end

  def domain(_), do: nil
end
