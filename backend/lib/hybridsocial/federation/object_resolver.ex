defmodule Hybridsocial.Federation.ObjectResolver do
  @moduledoc """
  Resolves ActivityPub objects by fetching them from remote servers.
  Caches results in the database and respects instance policies.
  """

  alias Hybridsocial.Federation
  alias Hybridsocial.Federation.{ActivityMapper, Containment, SignedFetch}
  alias Hybridsocial.HTTP.Response
  alias Hybridsocial.Security.UrlValidator

  require Logger

  @doc """
  Fetches and caches a remote AP object by its ID (URL).
  Returns {:ok, object} or {:error, reason}.
  """
  def resolve(ap_id) when is_binary(ap_id) do
    with :ok <- check_instance_policy(ap_id) do
      fetch_object(ap_id)
    end
  end

  def resolve(_), do: {:error, :invalid_ap_id}

  @doc """
  Fetches and caches a remote actor by AP ID.
  First checks the database for a cached version via Federation context,
  then fetches remotely if needed.
  Returns {:ok, remote_actor} or {:error, reason}.
  """
  def resolve_actor(ap_id) when is_binary(ap_id) do
    with :ok <- check_instance_policy(ap_id) do
      Federation.get_or_fetch_remote_actor(ap_id)
    end
  end

  def resolve_actor(_), do: {:error, :invalid_ap_id}

  @doc """
  Checks whether the domain of the given AP ID is allowed by instance policy.
  """
  def check_instance_policy(ap_id) do
    domain = ActivityMapper.extract_domain(ap_id)

    if domain do
      if Federation.domain_allowed?(domain) do
        :ok
      else
        {:error, :domain_suspended}
      end
    else
      {:error, :invalid_domain}
    end
  end

  # Private

  @max_redirects 3

  # Follows redirects itself, to check each hop and to know which server the
  # object finally came from.
  defp fetch_object(url, redirects_left \\ @max_redirects) do
    with :ok <- UrlValidator.validate(url) do
      case SignedFetch.get(url, [recv_timeout: 15_000, timeout: 15_000] ++ req_test_options()) do
        {:ok, %Response{status_code: status} = response} when status in 200..299 ->
          decode_object(response, url)

        {:ok, %Response{status_code: status} = response}
        when status in [301, 302, 303, 307, 308] and redirects_left > 0 ->
          case header(response, "location") do
            nil ->
              {:error, {:http_error, status}}

            location ->
              url |> URI.merge(location) |> to_string() |> fetch_object(redirects_left - 1)
          end

        {:ok, %Response{status_code: 404}} ->
          {:error, :not_found}

        {:ok, %Response{status_code: 410}} ->
          {:error, :gone}

        {:ok, %Response{status_code: status}} ->
          Logger.warning("Failed to fetch AP object #{url}: HTTP #{status}")
          {:error, {:http_error, status}}

        {:error, %Hybridsocial.HTTP.Error{reason: reason}} ->
          Logger.warning("Failed to fetch AP object #{url}: #{inspect(reason)}")
          {:error, {:fetch_failed, reason}}
      end
    else
      {:error, reason} -> {:error, {:blocked_url, reason}}
    end
  end

  defp decode_object(response, url) do
    with :ok <- check_content_type(response),
         {:ok, object} <- Jason.decode(response.body),
         :ok <- check_origin(object, url) do
      {:ok, object}
    else
      {:error, %Jason.DecodeError{}} ->
        {:error, :invalid_json}

      {:error, reason} ->
        Logger.warning("Refused AP object from #{url}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # A JSON file someone uploaded to a server is not something the server says.
  defp check_content_type(response) do
    type = header(response, "content-type") || ""

    if type =~ ~r{^application/(activity|ld)\+json}i,
      do: :ok,
      else: {:error, :not_activitypub}
  end

  # A server may only speak for itself: the object and its author must live on
  # the host that served it, and that host can't be us. Otherwise anyone could
  # publish a post "by" somebody else and have us fetch it.
  defp check_origin(%{"id" => id} = object, url) when is_binary(id) do
    with :ok <- Containment.same_origin(id, url),
         :ok <- Containment.contain_local_fetch(id),
         :ok <- check_author(object, id) do
      :ok
    else
      :error -> {:error, :origin_mismatch}
    end
  end

  defp check_origin(_object, _url), do: {:error, :origin_mismatch}

  # Every name in `attributedTo`, since callers pick one out of a list. Actors
  # have no author.
  defp check_author(object, id) do
    [object["attributedTo"], object["actor"]]
    |> Enum.flat_map(&List.wrap/1)
    |> Enum.all?(fn
      %{"id" => author} when is_binary(author) -> Containment.same_origin(id, author) == :ok
      author when is_binary(author) -> Containment.same_origin(id, author) == :ok
      _ -> false
    end)
    |> if(do: :ok, else: :error)
  end

  defp header(response, name) do
    Enum.find_value(response.headers, fn {key, value} ->
      if String.downcase(key) == name, do: value |> List.wrap() |> List.first()
    end)
  end

  # Test seam: lets tests route the fetch to a `Req.Test` stub.
  defp req_test_options, do: Application.get_env(:hybridsocial, :object_resolver_req_options, [])
end
