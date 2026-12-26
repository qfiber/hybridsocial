defmodule Hybridsocial.Instance do
  @moduledoc "Instance info — compatible with Mastodon and Fediverse client APIs."
  import Ecto.Query
  alias Hybridsocial.Repo
  alias Hybridsocial.Config
  alias Hybridsocial.Cache
  alias Hybridsocial.Social.EveryoneMention

  @doc """
  The release version (CalVer `YYYY.MM.N`), read from mix.exs via the
  compiled app spec, so it's a single source of truth.
  """
  def version, do: to_string(Application.spec(:hybridsocial, :vsn) || ~c"0.0.0")

  @doc """
  User-Agent for every outbound request: software, version and the
  instance URL, as fediverse servers expect, so a remote admin can tell
  who is calling. `component` names a specific client (e.g. "MediaProxy").
  """
  def user_agent(component \\ nil) do
    name = if component, do: "HybridSocial #{component}", else: "HybridSocial"
    "#{name}/#{version()} (+#{HybridsocialWeb.Endpoint.url()})"
  end

  @doc """
  Short git SHA the running release was built from ('dev' when built
  without it, e.g. locally). Injected at Docker build time as HS_GIT_SHA
  (see backend/Dockerfile) so you can tell exactly which commit is deployed.
  """
  def build_sha, do: System.get_env("HS_GIT_SHA") || "dev"

  @doc "UTC build timestamp of the running release (ISO 8601), or '' locally."
  def build_date, do: System.get_env("HS_BUILD_DATE") || ""

  @doc "Version plus build metadata, e.g. `0.2.0+abc1234`."
  def full_version do
    case build_sha() do
      s when s in [nil, "", "dev"] -> version()
      sha -> "#{version()}+#{sha}"
    end
  end

  @features [
    "mastodon_api",
    "mastodon_api_streaming",
    "pleroma_api",
    "pleroma_emoji_reactions",
    "pleroma_custom_emoji_reactions",
    "pleroma_chat_messages",
    "pleroma_explicit_addressing",
    "shareable_emoji_packs",
    "polls",
    "quote_posting",
    "editing",
    "relay",
    "safe_dm_mentions",
    "multifetch",
    "v2_suggestions",
    "profile_directory",
    "exposable_reactions",
    "events"
  ]

  def info do
    base_url = HybridsocialWeb.Endpoint.url()
    host = URI.parse(base_url).host || "localhost"
    upload_limit = Config.get("max_upload_payload_bytes", 100_000_000)
    max_chars = Config.get("max_post_length_free", 5000)
    max_media = Config.get("max_media_per_post", 4)
    image_limit = Config.get("max_image_size_mb", 10) * 1_048_576
    video_limit = Config.get("max_video_size_mb", 100) * 1_048_576
    reg_mode = Config.get("registration_mode", "open")
    push_enabled = Hybridsocial.Push.Delivery.enabled?()

    %{
      # === Standard instance fields (Fediverse-compatible) ===
      uri: host,
      title: Config.get("instance_name", "HybridSocial"),
      short_description:
        Config.get("instance_short_description", Config.get("instance_description", "")),
      description: Config.get("instance_description", ""),
      email: Config.get("contact_email", ""),
      version: "2.7.2 (compatible; Pleroma 2.6.50; HybridSocial #{version()})",
      urls: %{
        streaming_api: String.replace(base_url, "http", "ws") <> "/socket"
      },
      stats: stats(),
      thumbnail: Config.get("instance_thumbnail", nil),
      # Social-card image (admin uploads it as instance_og_image). Exposed
      # here so the frontend can render <meta property="og:image"> at SSR,
      # with the real stored dimensions (nil until (re)uploaded, so the
      # frontend omits the width/height tags rather than assume a size).
      og_image_url: Config.get("instance_og_image"),
      og_image_width: Config.get("instance_og_image_width"),
      og_image_height: Config.get("instance_og_image_height"),
      languages: languages(),
      registrations: reg_mode != "closed",
      approval_required: reg_mode == "approval",
      invites_enabled: reg_mode != "closed",
      configuration: %{
        statuses: %{
          max_characters: max_chars,
          max_media_attachments: max_media,
          characters_reserved_per_url: Config.get("characters_reserved_per_url", 23)
        },
        media_attachments: %{
          supported_mime_types: supported_mime_types(),
          image_size_limit: image_limit,
          video_size_limit: video_limit,
          video_frame_rate_limit: Config.get("video_frame_rate_limit", 120),
          video_matrix_limit: Config.get("video_matrix_limit", 8_294_400),
          image_matrix_limit: Config.get("image_matrix_limit", 33_177_600)
        },
        feeds: %{
          collapse_author_runs_after: Config.get("feed_collapse_author_runs_after", 2),
          community: Hybridsocial.Feeds.Community.enabled?()
        },
        polls: %{
          max_options: Config.get("max_poll_options", 4),
          max_characters_per_option: Config.get("max_poll_option_chars", 200),
          min_expiration: Config.get("min_poll_expiration", 300),
          max_expiration: Config.get("max_poll_expiration", 2_629_746)
        },
        accounts: %{
          max_featured_tags: Config.get("max_featured_tags", 10)
        },
        # Tells clients that posts and messages can safely be sent again with
        # the same Idempotency-Key, for this many seconds.
        idempotency_keys: %{max_age: Hybridsocial.Idempotency.max_age_seconds()},
        # Whether `@everyone` / `@الكل` notifies the author's followers.
        everyone_mention: %{
          enabled: EveryoneMention.enabled?(),
          max_per_day: EveryoneMention.per_day()
        },
        # All three take the same Web Push subscription. APNs needs the
        # address of a relay (push-relay/) as its endpoint.
        push: %{
          enabled: push_enabled,
          services: if(push_enabled, do: ~w(unifiedpush fcm apns), else: [])
        }
      },
      contact_account: contact_account(),
      rules: rules(),

      # === Mastodon-specific ===
      # (Mastodon clients look for these)

      # === Extended fields (Fediverse client compatibility) ===
      max_toot_chars: max_chars,
      max_media_attachments: max_media,
      description_limit: max_chars,
      upload_limit: upload_limit,
      avatar_upload_limit: Config.get("max_avatar_size", 2_000_000),
      background_upload_limit: Config.get("max_background_size", 4_000_000),
      banner_upload_limit: Config.get("max_banner_size", 4_000_000),
      background_image: Config.get("instance_background_image", nil),
      poll_limits: %{
        max_options: Config.get("max_poll_options", 4),
        max_option_chars: Config.get("max_poll_option_chars", 200),
        min_expiration: Config.get("min_poll_expiration", 300),
        max_expiration: Config.get("max_poll_expiration", 2_629_746)
      },
      # NOTE: The "pleroma" key and "pleroma_*" feature flags are required for
      # Fediverse client compatibility. Clients like Soapbox, Tusky, and Ice Cubes
      # check these fields to enable features. Do NOT remove or rename them.
      pleroma: %{
        metadata: %{
          account_activation_required: Config.get("require_email_confirmation", true),
          birthday_min_age: 0,
          birthday_required: false,
          features: @features,
          federation: %{
            enabled: Config.get("federation_enabled", true),
            exclusions: false,
            mrf_policies: ["SimplePolicy"],
            mrf_simple: federation_policies()
          },
          fields_limits: %{
            max_fields: Config.get("max_profile_fields", 5),
            max_remote_fields: 20,
            name_length: Config.get("max_field_name_length", 512),
            value_length: Config.get("max_field_value_length", 2048)
          },
          markup: %{
            allow_headings: true,
            allow_inline_images: true,
            allow_tables: false
          },
          post_formats: ["text/plain", "text/markdown"],
          privileged_staff: true,
          restrict_unauthenticated: restrict_unauthenticated_config()
        },
        stats: %{
          mau: active_users_count(30)
        },
        vapid_public_key: if(push_enabled, do: Hybridsocial.Push.Vapid.public_key())
      },
      apps: %{
        ios: Config.get("app_ios_url", ""),
        android: Config.get("app_android_url", ""),
        fdroid: Config.get("app_fdroid_url", ""),
        banner_enabled: Config.get("app_banner_enabled", false)
      },
      analytics: analytics_config(),
      theme: theme_config(),
      # PNG launcher/home-screen icons derived from the favicon at upload
      # (Media.AppIcons); nil keeps the frontend's built-in defaults.
      app_icons: Hybridsocial.Media.AppIcons.icons()
    }
  end

  # Public theme payload consumed by the frontend's applyTheme/0 on
  # boot. Only non-nil keys are emitted so the frontend keeps its
  # baked-in defaults for anything the operator hasn't set.
  defp theme_config do
    keys = ~w(
      mode
      color_primary color_primary_hover color_primary_soft color_primary_contrast
      color_secondary color_accent color_success color_warning color_danger color_info
      color_bg color_bg_wash color_surface color_border color_text color_text_secondary color_text_link
      gradient_start gradient_end gradient_direction
      border_radius density font_family logo_url favicon_url
      dark_color_primary dark_color_primary_hover dark_color_primary_soft dark_color_primary_contrast
      dark_color_secondary dark_color_accent dark_color_success dark_color_warning dark_color_danger dark_color_info
      dark_color_bg dark_color_bg_wash dark_color_surface dark_color_border dark_color_text dark_color_text_secondary dark_color_text_link
      dark_gradient_start dark_gradient_end dark_gradient_direction
      dark_logo_url
    )

    keys
    |> Enum.reduce(%{}, fn k, acc ->
      case Config.get("theme_#{k}") do
        v when is_binary(v) and v != "" -> Map.put(acc, k, v)
        _ -> acc
      end
    end)
  end

  def nodeinfo do
    %{
      version: "2.0",
      software: %{name: "hybridsocial", version: version()},
      protocols: ["activitypub"],
      usage: %{
        users: %{total: user_count(), activeMonth: active_users_count(30)},
        localPosts: post_count()
      },
      openRegistrations: Config.get("registration_mode", "open") != "closed"
    }
  end

  def stats do
    %{
      user_count: user_count(),
      status_count: post_count(),
      domain_count: domain_count()
    }
  end

  @doc "The rules as clients get them. `translations` has the shape Mastodon uses."
  def rules do
    stored_rules()
    |> Enum.with_index(1)
    |> Enum.map(fn {rule, id} -> Map.put(rule, "id", to_string(id)) end)
  end

  @doc "The rules as the admin saved them. The seeded ones are plain strings."
  def stored_rules do
    case Config.get("instance_rules", []) do
      rules when is_list(rules) -> Enum.map(rules, &stored_rule/1)
      _ -> []
    end
  end

  defp stored_rule(text) when is_binary(text), do: stored_rule(%{"text" => text})

  defp stored_rule(rule) do
    %{
      "text" => rule["text"] || "",
      "hint" => rule["hint"] || "",
      "translations" => rule["translations"] || %{}
    }
  end

  @doc """
  Applies an admin's changes to a rule. The rule itself is the English text;
  `translations` maps a bare language code ("ar", never "ar_EG") to its text and hint.
  """
  def change_rule(rule \\ %{}, params) do
    rule = rule |> Map.merge(Map.take(params, ~w(text hint translations))) |> stored_rule()

    if valid_rule_text?(rule) and is_map(rule["translations"]) and
         Enum.all?(rule["translations"], &valid_translation?/1) do
      {:ok, rule}
    else
      {:error, :invalid_rule}
    end
  end

  defp valid_translation?({code, translation}) do
    translation_code?(code) and valid_rule_text?(translation)
  end

  @doc "A bare language code other than \"en\", which is what translations are made from."
  def translation_code?(code), do: code != "en" and code =~ ~r/\A[a-z]{2,3}\z/

  defp valid_rule_text?(%{"text" => text, "hint" => hint})
       when is_binary(text) and is_binary(hint),
       do: String.trim(text) != ""

  defp valid_rule_text?(_), do: false

  defp analytics_config do
    provider = Config.get("analytics_provider", "none")

    if provider == "none" do
      nil
    else
      %{
        provider: provider,
        site_id: Config.get("analytics_site_id", ""),
        host: Config.get("analytics_host", "")
      }
    end
  end

  defp languages do
    case Config.get("instance_languages", nil) do
      nil -> ["en"]
      langs when is_list(langs) -> langs
      langs when is_binary(langs) -> String.split(langs, ",") |> Enum.map(&String.trim/1)
      _ -> ["en"]
    end
  end

  defp supported_mime_types do
    [
      "image/jpeg",
      "image/png",
      "image/gif",
      "image/webp",
      "image/avif",
      "video/mp4",
      "video/webm",
      "video/quicktime",
      "audio/mpeg",
      "audio/ogg",
      "audio/wav",
      "audio/flac",
      "audio/aac"
    ]
  end

  defp contact_account do
    case Config.get("contact_account_handle", nil) do
      nil ->
        nil

      handle ->
        case Repo.one(
               from(i in Hybridsocial.Accounts.Identity,
                 where: i.handle == ^handle and is_nil(i.deleted_at),
                 select: %{
                   id: i.id,
                   handle: i.handle,
                   display_name: i.display_name,
                   avatar_url: i.avatar_url,
                   header_url: i.header_url,
                   bio: i.bio,
                   is_locked: i.is_locked,
                   is_bot: i.is_bot,
                   inserted_at: i.inserted_at
                 }
               )
             ) do
          nil ->
            nil

          account ->
            base_url = HybridsocialWeb.Endpoint.url()

            %{
              id: account.id,
              username: account.handle,
              acct: account.handle,
              display_name: account.display_name || account.handle,
              locked: account.is_locked || false,
              bot: account.is_bot || false,
              created_at: account.inserted_at,
              note: account.bio || "",
              url: "#{base_url}/@#{account.handle}",
              uri: "#{base_url}/actors/#{account.id}",
              avatar: account.avatar_url || "",
              avatar_static: account.avatar_url || "",
              header: account.header_url || "",
              header_static: account.header_url || "",
              followers_count: 0,
              following_count: 0,
              statuses_count: 0,
              emojis: [],
              fields: []
            }
        end
    end
  end

  defp federation_policies do
    try do
      policies =
        from(p in "instance_policies",
          select: %{domain: p.domain, policy: p.policy}
        )
        |> Repo.all()

      reject = policies |> Enum.filter(&(&1.policy == "suspend")) |> Enum.map(& &1.domain)
      media_nsfw = policies |> Enum.filter(&(&1.policy == "force_nsfw")) |> Enum.map(& &1.domain)

      media_removal =
        policies |> Enum.filter(&(&1.policy == "block_media")) |> Enum.map(& &1.domain)

      federated_timeline_removal =
        policies |> Enum.filter(&(&1.policy == "silence")) |> Enum.map(& &1.domain)

      %{
        accept: [],
        reject: reject,
        media_nsfw: media_nsfw,
        media_removal: media_removal,
        federated_timeline_removal: federated_timeline_removal,
        followers_only: [],
        report_removal: [],
        reject_deletes: [],
        avatar_removal: [],
        banner_removal: []
      }
    rescue
      _ ->
        %{
          accept: [],
          reject: [],
          media_nsfw: [],
          media_removal: [],
          federated_timeline_removal: []
        }
    end
  end

  # Stats describe THIS server — the figures other servers, apps and
  # directories read from NodeInfo and /api/v1/instance. The identities and
  # posts tables also hold every remote account and post this server has
  # seen, so counting them unfiltered reported the federation cache as local
  # users/posts (tens of thousands of "users" with a few dozen active).
  # Counting scans `posts`, and every server-rendered page asks for these.
  @counts_ttl_seconds 300

  defp cached_count(key, count) do
    case Cache.get(key) do
      nil -> tap(count.(), &Cache.set(key, &1, @counts_ttl_seconds))
      cached -> cached
    end
  end

  defp user_count, do: cached_count("instance:user_count", &count_users/0)
  defp post_count, do: cached_count("instance:post_count", &count_posts/0)
  defp domain_count, do: cached_count("instance:domain_count", &count_domains/0)

  defp count_users do
    from(i in "identities",
      where: i.type == "user" and i.is_local == true and is_nil(i.deleted_at),
      select: count(i.id)
    )
    |> Repo.one() || 0
  end

  defp count_posts do
    from(p in "posts",
      join: i in "identities",
      on: i.id == p.identity_id,
      where: is_nil(p.deleted_at) and i.is_local == true,
      select: count(p.id)
    )
    |> Repo.one() || 0
  end

  # Peers known to this server: distinct hosts of the remote accounts it has
  # seen. (The legacy `remote_actors` table is no longer written, so it read 0.)
  defp count_domains do
    from(i in "identities",
      where: i.is_local == false and not is_nil(i.ap_actor_url),
      select:
        count(
          fragment("DISTINCT lower(split_part(split_part(?, '/', 3), ':', 1))", i.ap_actor_url)
        )
    )
    |> Repo.one() || 0
  end

  defp active_users_count(days) do
    cutoff = DateTime.add(DateTime.utc_now(), -days * 86400, :second)

    from(u in "users", where: u.last_login_at > ^cutoff, select: count(u.identity_id))
    |> Repo.one() || 0
  end

  defp restrict_unauthenticated_config do
    access = Config.get("public_timeline_access", "all")

    case access do
      "none" ->
        %{
          profiles: %{local: true, remote: true},
          activities: %{local: true, remote: true},
          timelines: %{local: true, federated: true}
        }

      "local" ->
        %{
          profiles: %{local: false, remote: true},
          activities: %{local: false, remote: true},
          timelines: %{local: false, federated: true}
        }

      _ ->
        %{
          profiles: %{local: false, remote: false},
          activities: %{local: false, remote: false},
          timelines: %{local: false, federated: false}
        }
    end
  end
end
