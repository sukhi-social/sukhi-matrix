# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Media.Storage do
  @moduledoc """
  Where the bytes of files are (`config :sukhi_matrix, :media`): a bucket of
  an S3-compatible store (`{:s3, options}`), or a directory (`{:dir, path}`).
  The keys are `SukhiMatrix.Media`'s own, safe in a path as they are.
  """

  require Logger

  @spec put(String.t(), binary()) :: :ok | {:error, term()}
  def put(key, bytes), do: put(backend(), key, bytes)

  @spec get(String.t()) :: {:ok, binary()} | {:error, :not_found | term()}
  def get(key), do: get(backend(), key)

  # written aside and moved into place, so a file is there whole or not at all
  defp put({:dir, dir}, key, bytes) do
    path = Path.join(dir, key)
    part = path <> ".part"

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(part, bytes) do
      File.rename(part, path)
    end
  end

  defp put({:s3, s3}, key, bytes) do
    case request(s3, key, method: :put, body: bytes) do
      {:ok, %{status: status}} when status in 200..299 -> :ok
      other -> failed("put", key, other)
    end
  end

  defp get({:dir, dir}, key) do
    case File.read(Path.join(dir, key)) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, :enoent} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp get({:s3, s3}, key) do
    case request(s3, key, method: :get) do
      {:ok, %{status: 200, body: bytes}} -> {:ok, bytes}
      {:ok, %{status: 404}} -> {:error, :not_found}
      other -> failed("get", key, other)
    end
  end

  # path-style (`endpoint/bucket/key`), which every S3-compatible store takes;
  # `raw`: the bytes as they are, never unpacked or decoded
  defp request(s3, key, options) do
    url = String.trim_trailing(s3[:endpoint], "/") <> "/" <> s3[:bucket] <> "/" <> key

    sigv4 = [
      access_key_id: s3[:access_key_id],
      secret_access_key: s3[:secret_access_key],
      region: s3[:region],
      service: "s3"
    ]

    [
      url: url,
      aws_sigv4: sigv4,
      raw: true,
      retry: false,
      redirect: false,
      receive_timeout: 30_000
    ]
    |> Keyword.merge(options)
    |> Keyword.merge(s3[:req_options] || [])
    |> Req.request()
  end

  defp failed(what, key, result) do
    reason =
      case result do
        {:ok, %{status: status}} -> {:status, status}
        {:error, reason} -> reason
      end

    Logger.error("media storage: #{what} #{key} failed: #{inspect(reason)}")
    {:error, reason}
  end

  defp backend, do: Application.fetch_env!(:sukhi_matrix, :media)
end
