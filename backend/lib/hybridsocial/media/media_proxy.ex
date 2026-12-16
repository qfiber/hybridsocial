defmodule Hybridsocial.Media.MediaProxy do
  @moduledoc """
  Proxies remote media URLs through the local server.

  Generates HMAC-signed URLs that point to the local media proxy endpoint,
  and verifies those signatures on incoming requests.
  """

  alias Hybridsocial.Config

  @doc "Check if media proxying is enabled."
  def enabled? do
    Config.get("media_proxy_enabled", false)
  end

  @doc """
  Convert a remote URL to a proxied URL with HMAC signature.
  Returns the original URL if media proxy is disabled or the URL is local.
  """
  def url(nil), do: nil

  def url(remote_url) when is_binary(remote_url) do
    if enabled?() and not local_url?(remote_url) do
      base = proxy_host()
      encoded = Base.url_encode64(remote_url, padding: false)
      signature = sign(encoded)
      "#{base}/proxy/media/#{signature}/#{encoded}"
    else
      remote_url
    end
  end

  # Base host for proxied media URLs. The proxy endpoint is served by the
  # backend, so the host must be one that routes `/proxy/*` to us — the app
  # origin by default. We deliberately do NOT use `media_host` here: it may
  # point at a pure object store (e.g. an R2 custom domain like
  # media.example.com) that can't serve the proxy route. Deployments that
  # front the backend from an isolated media origin can opt in with the
  # `media_proxy_host` config.
  defp proxy_host do
    case Application.get_env(:hybridsocial, :media_proxy_host) do
      host when is_binary(host) and host != "" -> String.trim_trailing(host, "/")
      _ -> HybridsocialWeb.Endpoint.url()
    end
  end

  defp media_host do
    case Application.get_env(:hybridsocial, :media_host) do
      host when is_binary(host) and host != "" -> String.trim_trailing(host, "/")
      _ -> nil
    end
  end

  @doc """
  Verify HMAC signature on a proxied URL.
  Returns {:ok, remote_url} or {:error, :invalid_signature}.
  """
  def verify_url(signature, encoded_url) do
    expected_sig = sign(encoded_url)

    if Plug.Crypto.secure_compare(expected_sig, signature) do
      case Base.url_decode64(encoded_url, padding: false) do
        {:ok, remote_url} -> {:ok, remote_url}
        :error -> {:error, :invalid_url}
      end
    else
      {:error, :invalid_signature}
    end
  end

  defp sign(data) do
    :crypto.mac(:hmac, :sha256, secret_key(), "media_proxy:" <> data)
    |> Base.url_encode64(padding: false)
  end

  defp secret_key do
    # No fallback: with a known key anyone can make the server fetch any URL.
    HybridsocialWeb.Endpoint.config(:secret_key_base) || raise "secret_key_base is not set"
  end

  # Our own content — never proxy it. Covers both the app host and the
  # configured media host (e.g. media.example.com backed by S3/R2), so
  # media served from our own bucket is handed to the client directly
  # instead of being round-tripped through the proxy. This also keeps
  # actors/posts imported from a same-infra instance (whose media URLs
  # point at our media host) served straight from the bucket.
  defp local_url?(url) do
    remote_host = URI.parse(url).host
    local_host = URI.parse(HybridsocialWeb.Endpoint.url()).host

    media_hostname =
      case media_host() do
        h when is_binary(h) -> URI.parse(h).host
        _ -> nil
      end

    remote_host == local_host or (not is_nil(media_hostname) and remote_host == media_hostname)
  end
end
