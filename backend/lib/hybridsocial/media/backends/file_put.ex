defmodule Hybridsocial.Media.Backends.FilePut do
  @moduledoc """
  Sends a file to S3-compatible storage straight from disk. ExAws' own
  `put_object` needs the whole file in memory to sign it, so this signs the
  address instead and streams the body.
  """

  # sobelow_skip ["Traversal.FileModule"]
  def put(source_path, bucket, object, headers, overrides) do
    # S3 only accepts an x-amz-* header that is part of the signature
    signed = Enum.filter(headers, fn {name, _} -> String.starts_with?(name, "x-amz-") end)

    config = ExAws.Config.new(:s3, overrides)
    # Signing wants "https://", while the overrides say "https"
    config = %{config | scheme: String.trim_trailing(config.scheme, "://") <> "://"}

    with {:ok, %{size: size}} <- File.stat(source_path),
         {:ok, url} <-
           ExAws.S3.presigned_url(config, :put, bucket, object,
             expires_in: 900,
             headers: signed
           ),
         {:ok, %{status: status}} when status in 200..299 <-
           Req.put(url,
             body: File.stream!(source_path, 64 * 1024),
             headers: [{"content-length", to_string(size)} | headers],
             redirect: false,
             retry: :transient
           ) do
      :ok
    else
      {:ok, %{status: status, body: body}} -> {:error, {:http_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end
end
