defmodule HybridsocialWeb.Api.V1.AccountController do
  use HybridsocialWeb, :controller

  alias Hybridsocial.Accounts
  alias Hybridsocial.Accounts.Identity
  alias Hybridsocial.Social
  alias HybridsocialWeb.Compat
  alias HybridsocialWeb.Helpers.TimelineAccess
  import HybridsocialWeb.Helpers.Pagination, only: [clamp_limit: 1]

  @doc """
  GET /api/v1/accounts/verify_credentials — the account behind this token.

  The first authenticated call every Mastodon client makes. Without it the
  request fell through to `show/2` with id="verify_credentials", which failed
  the UUID cast and answered 400.
  """
  def verify_credentials(conn, _params) do
    identity = conn.assigns.current_identity

    conn
    |> put_status(:ok)
    |> Compat.json(serialize_identity(identity, identity.id), :credential_account)
  end

  def show(conn, %{"id" => id}) do
    case Accounts.get_identity(id) do
      nil ->
        conn
        |> put_status(:not_found)
        |> json(%{error: "account.not_found"})

      identity ->
        viewer_id = viewer_identity_id(conn)

        # If either party has blocked the other, or the account is
        # suspended, the profile is invisible to the viewer — don't even
        # leak the row's existence. Behaves the same as a real 404.
        if profile_hidden?(identity, viewer_id) do
          conn |> put_status(:not_found) |> json(%{error: "account.not_found"})
        else
          conn
          |> put_status(:ok)
          |> Compat.json(serialize_identity(identity, viewer_id), :account)
        end
    end
  end

  def update(conn, params) do
    identity = conn.assigns.current_identity

    # Update user-level fields if provided
    user_updates =
      %{}
      |> then(fn m -> if params["locale"], do: Map.put(m, :locale, params["locale"]), else: m end)
      |> then(fn m ->
        if params["default_visibility"],
          do: Map.put(m, :default_visibility, params["default_visibility"]),
          else: m
      end)

    # Merge preferences map if provided
    user_updates =
      if is_map(params["preferences"]) do
        case Hybridsocial.Repo.get_by(Hybridsocial.Accounts.User, identity_id: identity.id) do
          nil ->
            user_updates

          user ->
            merged = Map.merge(user.preferences || %{}, params["preferences"])
            Map.put(user_updates, :preferences, merged)
        end
      else
        user_updates
      end

    if map_size(user_updates) > 0 do
      case Hybridsocial.Repo.get_by(Hybridsocial.Accounts.User, identity_id: identity.id) do
        nil ->
          :ok

        user ->
          user
          |> Ecto.Changeset.change(user_updates)
          |> Hybridsocial.Repo.update()
      end
    end

    # Mark onboarding complete (one-shot, sticky). Accepts truthy "onboarded".
    if params["onboarded"] in [true, "true", 1, "1"] and is_nil(identity.onboarded_at) do
      identity
      |> Ecto.Changeset.change(
        onboarded_at: DateTime.utc_now() |> DateTime.truncate(:microsecond)
      )
      |> Hybridsocial.Repo.update()
    end

    case Accounts.update_identity(identity, params,
           profile_fields: capped_profile_fields(params, identity)
         ) do
      {:ok, updated} ->
        # Re-fetch so onboarded_at change above is reflected
        updated = Hybridsocial.Repo.get!(Hybridsocial.Accounts.Identity, updated.id)

        conn
        |> put_status(:ok)
        |> json(serialize_identity(updated, updated.id))

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "validation.failed", details: format_errors(changeset)})
    end
  end

  def delete(conn, params) do
    identity = conn.assigns.current_identity

    with :ok <- Accounts.check_password(identity.id, params["password"]),
         {:ok, _} <- Accounts.soft_delete_identity(identity) do
      conn
      |> put_status(:ok)
      |> json(%{message: "account.deletion_scheduled"})
    else
      {:error, :invalid_password} ->
        conn |> put_status(:forbidden) |> json(%{error: "auth.invalid_password"})

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "validation.failed", details: format_errors(changeset)})
    end
  end

  def lookup(conn, %{"handle" => handle}) do
    identity =
      if String.contains?(handle, "@") do
        # Remote user: user@domain — look up by AP actor URL
        [username, domain] = String.split(handle, "@", parts: 2)

        import Ecto.Query

        Hybridsocial.Repo.one(
          from(i in Hybridsocial.Accounts.Identity,
            where:
              fragment("? LIKE ?", i.ap_actor_url, ^"%://#{domain}/%") and is_nil(i.deleted_at),
            where: fragment("split_part(?, '/', -1) = ?", i.ap_actor_url, ^username),
            limit: 1
          )
        ) || Accounts.get_identity_by_handle(handle)
      else
        Accounts.get_identity_by_handle(handle)
      end

    case identity do
      nil ->
        conn
        |> put_status(:not_found)
        |> json(%{error: "account.not_found"})

      identity ->
        viewer_id = viewer_identity_id(conn)

        if profile_hidden?(identity, viewer_id) do
          conn |> put_status(:not_found) |> json(%{error: "account.not_found"})
        else
          conn
          |> put_status(:ok)
          |> Compat.json(serialize_identity(identity, viewer_id), :account)
        end
    end
  end

  def statuses(conn, %{"id" => id} = params) do
    case Accounts.get_identity(id) do
      nil ->
        conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

      identity ->
        viewer_id = viewer_identity_id(conn)

        # If either direction has a block, or the account is suspended,
        # the profile feed is invisible to the viewer — same gate as the
        # show endpoint above. Empty list, not 404, so the UI can render
        # its own "no posts" state if the profile loaded via a different
        # path. (The /accounts/:id show endpoint already 404s.)
        if profile_hidden?(identity, viewer_id) do
          conn |> put_status(:ok) |> json([])
        else
          do_statuses(conn, id, viewer_id, params)
        end
    end
  end

  defp do_statuses(conn, id, viewer_id, params) do
    only_direct = params["only_direct"] == "true"

    # Direct posts are recipient-scoped — never let another user
    # pull someone else's direct inbox by forging this query
    # param. The UI only surfaces this filter on own-profile
    # anyway, so this is a defense-in-depth check against API
    # abuse.
    cond do
      only_direct and viewer_id != id ->
        conn |> put_status(:forbidden) |> json(%{error: "direct_tab.forbidden"})

      params["only_boosts"] == "true" ->
        boosts_tab(conn, id, viewer_id, params)

      true ->
        posts_tab(conn, id, viewer_id, params)
    end
  end

  # The profile's Boosts tab: boost entries, the same shape Home sends.
  defp boosts_tab(conn, id, viewer_id, params) do
    opts = [
      limit: clamp_limit(params["limit"]),
      max_id: params["max_id"],
      viewer_id: viewer_id,
      include_suspended: staff?(viewer_id)
    ]

    serialized =
      id
      |> Hybridsocial.Social.Posts.boosts_by_identity(opts)
      |> Enum.map(&%{type: :boost, data: &1})
      |> HybridsocialWeb.Serializers.PostSerializer.serialize_entries(
        current_identity_id: viewer_id
      )

    conn
    |> put_status(:ok)
    |> Compat.json(serialized, :statuses)
  end

  defp posts_tab(conn, id, viewer_id, params) do
    opts = [
      limit: clamp_limit(params["limit"]),
      exclude_replies: params["exclude_replies"] == "true",
      only_replies: params["only_replies"] == "true",
      only_media: params["only_media"] == "true",
      only_direct: params["only_direct"] == "true",
      pinned: params["pinned"] == "true",
      max_id: params["max_id"],
      viewer_id: viewer_id,
      # Reaching this point means the viewer may see the account, so only
      # staff reviewing a suspended one need its posts left in.
      include_suspended: staff?(viewer_id)
    ]

    serialized =
      if with_boosts?(conn, params) do
        id
        |> Hybridsocial.Social.Posts.posts_and_boosts_by_identity(opts)
        |> HybridsocialWeb.Serializers.PostSerializer.serialize_entries(
          current_identity_id: viewer_id
        )
      else
        id
        |> Hybridsocial.Social.Posts.posts_by_identity(opts)
        |> HybridsocialWeb.Serializers.PostSerializer.serialize_many(
          current_identity_id: viewer_id
        )
      end

    conn
    |> put_status(:ok)
    |> Compat.json(serialized, :statuses)
  end

  # Mastodon clients get boosts unless they ask not to, as Mastodon does. Our own
  # clients ask for them, since a boost entry isn't shaped like a post.
  defp with_boosts?(conn, params) do
    posts_only? =
      Enum.any?(~w(only_replies only_media only_direct pinned), &(params[&1] == "true"))

    wanted? =
      if Compat.mastodon?(conn),
        do: params["exclude_reblogs"] not in ["true", "1"],
        else: params["include_boosts"] == "true"

    wanted? and not posts_only?
  end

  # --- Social actions ---

  def follow(conn, %{"id" => target_id}) do
    identity = conn.assigns.current_identity
    limits = Hybridsocial.Premium.TierLimits.limits_for(identity)
    follows_limit = limits[:follows_limit] || 0

    # Enforce follows limit (0 = unlimited)
    if follows_limit > 0 do
      current_count = Hybridsocial.Social.following_count(identity.id)

      if current_count >= follows_limit do
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "limits.max_follows", max: follows_limit})
      else
        do_follow(conn, identity, target_id)
      end
    else
      do_follow(conn, identity, target_id)
    end
  end

  defp do_follow(conn, identity, target_id) do
    case Hybridsocial.Social.follow(identity.id, target_id) do
      {:ok, follow} ->
        relationship_response(
          conn,
          identity.id,
          target_id,
          serialize_relationship(identity.id, target_id, follow)
        )

      {:error, :cannot_follow_self} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "social.cannot_follow_self"})

      {:error, :blocked} ->
        conn |> put_status(:forbidden) |> json(%{error: "social.blocked"})

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "validation.failed", details: format_errors(changeset)})
    end
  end

  def unfollow(conn, %{"id" => target_id}) do
    identity = conn.assigns.current_identity
    :ok = Social.unfollow(identity.id, target_id)
    relationship_response(conn, identity.id, target_id, %{id: target_id, following: false})
  end

  def block(conn, %{"id" => target_id}) do
    identity = conn.assigns.current_identity

    case Social.block(identity.id, target_id) do
      {:ok, _block} ->
        relationship_response(conn, identity.id, target_id, %{id: target_id, blocking: true})

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "validation.failed", details: format_errors(changeset)})
    end
  end

  def unblock(conn, %{"id" => target_id}) do
    identity = conn.assigns.current_identity
    :ok = Social.unblock(identity.id, target_id)
    relationship_response(conn, identity.id, target_id, %{id: target_id, blocking: false})
  end

  def mute(conn, %{"id" => target_id} = params) do
    identity = conn.assigns.current_identity

    opts =
      []
      |> then(fn o ->
        case params["mute_notifications"] do
          nil -> o
          val -> Keyword.put(o, :mute_notifications, val)
        end
      end)
      |> then(fn o ->
        case params["expires_at"] do
          nil ->
            o

          val when is_binary(val) ->
            case DateTime.from_iso8601(val) do
              {:ok, dt, _} -> Keyword.put(o, :expires_at, dt)
              _ -> o
            end

          _ ->
            o
        end
      end)

    case Social.mute(identity.id, target_id, opts) do
      {:ok, _mute} ->
        conn |> put_status(:ok) |> json(%{id: target_id, muting: true})

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "validation.failed", details: format_errors(changeset)})
    end
  end

  def unmute(conn, %{"id" => target_id}) do
    identity = conn.assigns.current_identity
    :ok = Social.unmute(identity.id, target_id)
    relationship_response(conn, identity.id, target_id, %{id: target_id, muting: false})
  end

  def followers(conn, %{"id" => id}) do
    identities =
      if account_visible?(id, conn),
        do: Social.followers(id, conn_pagination_opts(conn)) |> without_locked_if_anonymous(conn),
        else: []

    conn
    |> put_status(:ok)
    |> Compat.json(serialize_identities(identities), :accounts)
  end

  def following(conn, %{"id" => id}) do
    identities =
      if account_visible?(id, conn),
        do: Social.following(id, conn_pagination_opts(conn)) |> without_locked_if_anonymous(conn),
        else: []

    conn
    |> put_status(:ok)
    |> Compat.json(serialize_identities(identities), :accounts)
  end

  # --- Actor Migration ---

  def migrate(conn, %{"target_account" => target_account} = params) do
    identity = conn.assigns.current_identity

    with :ok <- Accounts.check_password(identity.id, params["password"]),
         {:ok, updated_identity} <-
           Hybridsocial.Federation.Migration.initiate_migration(identity.id, target_account) do
      conn
      |> put_status(:ok)
      |> json(%{message: "migration.initiated", moved_to: updated_identity.moved_to})
    else
      {:error, :invalid_password} ->
        conn |> put_status(:forbidden) |> json(%{error: "auth.invalid_password"})

      {:error, :identity_not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

      {:error, :invalid_target_url} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "migration.invalid_target"})

      {:error, :target_not_linked} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "migration.target_not_linked"})

      {:error, _reason} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "migration.failed"})
    end
  end

  def migrate(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{error: "migration.target_required"})
  end

  def also_known_as(conn, %{"uri" => uri}) do
    identity = conn.assigns.current_identity

    case Hybridsocial.Federation.Migration.add_also_known_as(identity.id, uri) do
      {:ok, updated_identity} ->
        conn
        |> put_status(:ok)
        |> json(%{also_known_as: updated_identity.also_known_as})

      {:error, :identity_not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

      {:error, _reason} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "also_known_as.failed"})
    end
  end

  def also_known_as(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{error: "also_known_as.uri_required"})
  end

  def relationships(conn, params) do
    identity = conn.assigns.current_identity
    ids = params["ids"] || params["id"] || []

    ids =
      cond do
        is_list(ids) -> ids
        # Clients send `ids=a,b,c` as a comma-joined string; split it so we
        # query real UUIDs instead of one malformed "a,b,c" id (which casts
        # to an Ecto error → 400).
        is_binary(ids) -> String.split(ids, ",", trim: true)
        true -> [ids]
      end

    rels = Social.relationships(identity.id, ids)
    conn |> put_status(:ok) |> Compat.json(rels, :relationships)
  end

  defp conn_pagination_opts(conn) do
    limit = clamp_limit(conn.params["limit"])
    offset = conn.params["offset"] |> to_integer(0)
    [limit: limit, offset: offset]
  end

  defp to_integer(nil, default), do: default

  defp to_integer(val, default) when is_binary(val) do
    case Integer.parse(val) do
      {n, _} -> n
      :error -> default
    end
  end

  defp to_integer(val, _default) when is_integer(val), do: val

  # Mastodon answers every social action with the full Relationship object,
  # and its fields are non-null — a partial `%{id, following}` is a
  # deserialization crash in the client, not a partial update. Our own
  # frontend only reads the field it just changed, so it keeps the cheap
  # payload and we pay for the extra queries only when a client needs them.
  defp relationship_response(conn, identity_id, target_id, native_payload) do
    if Compat.mastodon?(conn) do
      rel =
        identity_id
        |> Social.relationships([target_id])
        |> List.first()

      conn |> put_status(:ok) |> Compat.json(rel, :relationship)
    else
      conn |> put_status(:ok) |> json(native_payload)
    end
  end

  defp serialize_relationship(identity_id, target_id, follow) do
    %{
      id: target_id,
      following: follow.status == :accepted,
      requested: follow.status == :pending,
      followed_by: Social.following?(target_id, identity_id),
      blocking: Social.blocked?(identity_id, target_id),
      muting: Social.muted?(identity_id, target_id)
    }
  end

  defp serialize_identity(identity, viewer_id),
    do: [identity] |> serialize_identities(viewer_id) |> hd()

  defp serialize_identities(identities, viewer_id \\ nil) do
    counts = identities |> Enum.map(& &1.id) |> Social.follow_counts()
    badges = Hybridsocial.Badges.instance_badges_many(identities)
    Enum.map(identities, &serialize_identity(&1, viewer_id, counts[&1.id], badges[&1.id]))
  end

  defp serialize_identity(identity, viewer_id, counts, badges) do
    tier = identity.verification_tier
    own_view = viewer_id != nil and viewer_id == identity.id
    expose_counts = own_view or not Map.get(identity, :hide_follow_counts, false)

    {followers_count, following_count} = if expose_counts, do: counts, else: {nil, nil}

    %{
      id: identity.id,
      type: HybridsocialWeb.Helpers.Account.api_type(identity.type),
      handle: identity.handle,
      acct: HybridsocialWeb.Helpers.Account.build_acct(identity),
      display_name: identity.display_name,
      bio: identity.bio,
      bio_html: Hybridsocial.Accounts.bio_html(identity),
      avatar_url: HybridsocialWeb.Helpers.Account.remote_image(identity.avatar_url),
      header_url: HybridsocialWeb.Helpers.Account.remote_image(identity.header_url),
      # Custom emojis (from the remote actor's tag) for the name/bio, and the
      # remote origin + link for "view on original instance".
      emojis: HybridsocialWeb.Helpers.Account.remote_emojis(identity.emojis || []),
      domain: HybridsocialWeb.Helpers.Account.remote_domain(identity),
      url: HybridsocialWeb.Helpers.Account.profile_url(identity),
      is_local: identity.is_local,
      is_locked: identity.is_locked,
      is_bot: identity.is_bot,
      is_admin: identity.is_admin,
      show_badge: identity.show_badge,
      discoverable: identity.discoverable,
      allow_unfurl: identity.allow_unfurl,
      hide_follow_counts: identity.hide_follow_counts,
      followers_count: followers_count,
      following_count: following_count,
      badges: badges,
      verification_tier: tier,
      is_verified: Identity.verified?(identity),
      birthday: identity.birthday,
      location: identity.location,
      profile_fields:
        Enum.map(Identity.profile_fields(identity), &%{name: &1["name"], value: &1["value"]}),
      onboarded_at: identity.onboarded_at,
      created_at: identity.inserted_at
    }
    |> maybe_put_own_settings(identity, own_view)
    |> maybe_put_suspension(identity, viewer_id)
  end

  # Settings only the account itself should see.
  defp maybe_put_own_settings(payload, identity, true),
    do: Map.put(payload, :auto_delete_after_months, identity.auto_delete_after_months)

  defp maybe_put_own_settings(payload, _identity, _own_view), do: payload

  # Staff-only, for the banner on a suspended profile. The account itself can
  # still load its profile, but doesn't get this.
  defp maybe_put_suspension(payload, _identity, nil), do: payload

  defp maybe_put_suspension(payload, identity, viewer_id) do
    case Accounts.suspension_source(identity) do
      nil ->
        payload

      source ->
        if staff?(viewer_id) do
          Map.put(payload, :suspension, %{source: source, suspended_at: identity.suspended_at})
        else
          payload
        end
    end
  end

  defp profile_hidden?(identity, viewer_id) do
    Accounts.hidden_from_viewer?(identity, viewer_id) or
      (not is_nil(viewer_id) and either_blocked?(viewer_id, identity.id))
  end

  # Someone else's follow list mustn't name a locked account to an anonymous viewer.
  defp without_locked_if_anonymous(identities, conn) do
    if is_nil(viewer_identity_id(conn)),
      do: Enum.reject(identities, & &1.is_locked),
      else: identities
  end

  # Missing accounts stay visible here so the follow lists keep returning an
  # empty page for them, as they always have.
  defp account_visible?(id, conn) do
    case Accounts.get_identity(id) do
      nil -> true
      identity -> not Accounts.hidden_from_viewer?(identity, viewer_identity_id(conn))
    end
  end

  defp staff?(nil), do: false
  defp staff?(viewer_id), do: Hybridsocial.Auth.RBAC.staff?(viewer_id)

  defp viewer_identity_id(conn) do
    case conn.assigns[:current_identity] do
      %{id: id} -> id
      _ -> nil
    end
  end

  # Either-direction block check, used to gate profile visibility.
  # `Social.blocked?(a, b)` returns true if `a` has blocked `b`, so we
  # ask both ways: a viewer can't see anyone they blocked OR anyone
  # who blocked them.
  defp either_blocked?(viewer_id, target_id) do
    Social.blocked?(viewer_id, target_id) or Social.blocked?(target_id, viewer_id)
  end

  # Free-form name + value pairs, capped per tier in TierLimits.profile_fields.
  # Only entries that are actually a name and a value count towards the cap.
  # Identity owns where they're stored and how they're cleaned.
  defp capped_profile_fields(%{"profile_fields" => fields}, identity) when is_list(fields) do
    cap = Hybridsocial.Premium.TierLimits.limit(identity, :profile_fields) || 0

    fields
    |> Enum.filter(
      &match?(%{"name" => name, "value" => value} when is_binary(name) and is_binary(value), &1)
    )
    |> Enum.reject(&(String.trim(&1["name"]) == "" and String.trim(&1["value"]) == ""))
    |> Enum.take(cap)
  end

  defp capped_profile_fields(_params, _identity), do: nil

  # --- Follow Requests ---

  def follow_requests(conn, _params) do
    identity = conn.assigns.current_identity

    requests =
      identity.id |> Social.pending_follow_requests() |> Hybridsocial.Repo.preload(:follower)

    accounts = requests |> Enum.map(& &1.follower) |> serialize_identities()

    if Compat.mastodon?(conn) do
      # Mastodon's list is bare accounts, and its authorize/reject calls
      # address the requester by account id (handled below).
      Compat.json(conn, accounts, :accounts)
    else
      json(
        conn,
        Enum.zip_with(requests, accounts, fn f, account ->
          %{id: f.id, account: account, created_at: f.inserted_at}
        end)
      )
    end
  end

  # `:id` is the follow row for our client and the requester's account for a
  # Mastodon one; the context resolves either. Passing the current identity is
  # what scopes the decision to the person it was addressed to — without it,
  # any authenticated user could accept a request meant for someone else.
  def authorize_follow(conn, %{"id" => follow_id}) do
    identity = conn.assigns.current_identity

    case Social.accept_follow(follow_id, identity.id) do
      {:ok, follow} -> follow_decision_response(conn, identity.id, follow)
      {:error, _} -> conn |> put_status(:not_found) |> json(%{error: "follow_request.not_found"})
    end
  end

  def reject_follow(conn, %{"id" => follow_id}) do
    identity = conn.assigns.current_identity

    case Social.reject_follow(follow_id, identity.id) do
      {:ok, follow} -> follow_decision_response(conn, identity.id, follow)
      {:error, _} -> conn |> put_status(:not_found) |> json(%{error: "follow_request.not_found"})
    end
  end

  # Mastodon answers both with the relationship to the requester.
  defp follow_decision_response(conn, identity_id, follow) do
    if Compat.mastodon?(conn) do
      rel =
        identity_id
        |> Social.relationships([follow.follower_id])
        |> List.first()

      Compat.json(conn, rel, :relationship)
    else
      json(conn, %{status: "ok"})
    end
  end

  # --- Domain Blocks (user-level) ---

  def domain_blocks(conn, _params) do
    identity = conn.assigns.current_identity
    blocks = Social.list_domain_blocks(identity.id)
    json(conn, Enum.map(blocks, fn b -> %{id: b.id, domain: b.domain} end))
  end

  def block_domain(conn, %{"domain" => domain}) do
    identity = conn.assigns.current_identity

    case Social.block_domain(identity.id, domain) do
      {:ok, block} ->
        conn |> put_status(:created) |> json(%{id: block.id, domain: block.domain})

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "domain_block.failed", details: format_errors(changeset)})
    end
  end

  def unblock_domain(conn, %{"domain" => domain}) do
    identity = conn.assigns.current_identity
    Social.unblock_domain(identity.id, domain)
    json(conn, %{status: "ok"})
  end

  # --- Drive ---

  def drive_folders(conn, params) do
    identity = conn.assigns.current_identity
    folders = Hybridsocial.Media.Drive.list_folders(identity.id, params["parent_id"])

    json(
      conn,
      Enum.map(folders, fn f ->
        %{id: f.id, name: f.name, parent_id: f.parent_id, created_at: f.inserted_at}
      end)
    )
  end

  def create_drive_folder(conn, params) do
    identity = conn.assigns.current_identity

    case Hybridsocial.Media.Drive.create_folder(identity.id, params) do
      {:ok, f} ->
        conn |> put_status(:created) |> json(%{id: f.id, name: f.name, parent_id: f.parent_id})

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "folder.failed", details: format_errors(changeset)})
    end
  end

  def rename_drive_folder(conn, %{"id" => id, "name" => name}) do
    identity = conn.assigns.current_identity

    case Hybridsocial.Media.Drive.rename_folder(id, identity.id, name) do
      {:ok, f} -> json(conn, %{id: f.id, name: f.name})
      {:error, :not_found} -> conn |> put_status(:not_found) |> json(%{error: "folder.not_found"})
    end
  end

  def delete_drive_folder(conn, %{"id" => id}) do
    identity = conn.assigns.current_identity

    case Hybridsocial.Media.Drive.delete_folder(id, identity.id) do
      {:ok, _} -> json(conn, %{status: "ok"})
      {:error, :not_found} -> conn |> put_status(:not_found) |> json(%{error: "folder.not_found"})
    end
  end

  def drive_files(conn, params) do
    identity = conn.assigns.current_identity

    files =
      Hybridsocial.Media.Drive.list_files(identity.id,
        folder_id: params["folder_id"],
        max_id: params["max_id"]
      )

    json(
      conn,
      Enum.map(files, fn f ->
        %{
          id: f.id,
          content_type: f.content_type,
          file_size: f.file_size,
          storage_path: f.storage_path,
          folder_id: f.folder_id,
          content_hash: f.content_hash,
          alt_text: f.alt_text,
          created_at: f.inserted_at
        }
      end)
    )
  end

  def move_drive_files(conn, %{"file_ids" => file_ids, "folder_id" => folder_id}) do
    identity = conn.assigns.current_identity
    Hybridsocial.Media.Drive.move_files(identity.id, file_ids, folder_id)
    json(conn, %{status: "ok"})
  end

  def delete_drive_files(conn, %{"file_ids" => file_ids}) do
    identity = conn.assigns.current_identity
    {:ok, count} = Hybridsocial.Media.Drive.delete_files(identity.id, file_ids)
    json(conn, %{deleted: count})
  end

  def find_by_hash(conn, %{"hash" => hash}) do
    identity = conn.assigns.current_identity
    files = Hybridsocial.Media.Drive.find_by_hash(identity.id, hash)

    json(
      conn,
      Enum.map(files, fn f ->
        %{id: f.id, storage_path: f.storage_path, content_type: f.content_type}
      end)
    )
  end

  def drive_usage(conn, _params) do
    identity = conn.assigns.current_identity
    usage = Hybridsocial.Media.Drive.storage_usage(identity.id)
    json(conn, usage)
  end

  # --- Excerpts ---

  def list_excerpts(conn, _params) do
    identity = conn.assigns.current_identity
    excerpts = Hybridsocial.Social.Excerpts.list_excerpts(identity.id)
    json(conn, Enum.map(excerpts, &serialize_excerpt/1))
  end

  def create_excerpt(conn, params) do
    identity = conn.assigns.current_identity

    case Hybridsocial.Social.Excerpts.create_excerpt(identity.id, params) do
      {:ok, e} ->
        conn |> put_status(:created) |> json(serialize_excerpt(e))

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "excerpt.failed", details: format_errors(changeset)})
    end
  end

  def show_excerpt(conn, %{"id" => id}) do
    identity = conn.assigns.current_identity

    case Hybridsocial.Social.Excerpts.get_excerpt(id, identity.id) do
      nil -> conn |> put_status(:not_found) |> json(%{error: "excerpt.not_found"})
      e -> json(conn, serialize_excerpt(e))
    end
  end

  def excerpt_feed(conn, %{"id" => id} = params) do
    identity = conn.assigns.current_identity

    case Hybridsocial.Social.Excerpts.get_excerpt(id, identity.id) do
      nil ->
        conn |> put_status(:not_found) |> json(%{error: "excerpt.not_found"})

      excerpt ->
        posts = Hybridsocial.Social.Excerpts.excerpt_feed(excerpt, max_id: params["max_id"])

        serialized =
          HybridsocialWeb.Serializers.PostSerializer.serialize_many(posts,
            current_identity_id: identity.id
          )

        json(conn, serialized)
    end
  end

  def update_excerpt(conn, %{"id" => id} = params) do
    identity = conn.assigns.current_identity

    case Hybridsocial.Social.Excerpts.update_excerpt(id, identity.id, params) do
      {:ok, e} ->
        json(conn, serialize_excerpt(e))

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "excerpt.not_found"})

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "excerpt.failed", details: format_errors(changeset)})
    end
  end

  def delete_excerpt(conn, %{"id" => id}) do
    identity = conn.assigns.current_identity

    case Hybridsocial.Social.Excerpts.delete_excerpt(id, identity.id) do
      {:ok, _} ->
        json(conn, %{status: "ok"})

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "excerpt.not_found"})
    end
  end

  defp serialize_excerpt(e) do
    %{
      id: e.id,
      name: e.name,
      keywords: e.keywords,
      exclude_keywords: e.exclude_keywords,
      sources: e.sources,
      with_media_only: e.with_media_only,
      notify: e.notify,
      created_at: e.inserted_at
    }
  end

  # --- Boost Muting ---

  def mute_boosts(conn, %{"id" => target_id}) do
    identity = conn.assigns.current_identity
    Social.mute_boosts(identity.id, target_id)
    json(conn, %{id: target_id, muting_boosts: true})
  end

  def unmute_boosts(conn, %{"id" => target_id}) do
    identity = conn.assigns.current_identity
    Social.unmute_boosts(identity.id, target_id)
    json(conn, %{id: target_id, muting_boosts: false})
  end

  # --- Crypto Addresses ---

  def list_crypto_addresses(conn, _params) do
    identity = conn.assigns.current_identity
    addrs = Hybridsocial.Premium.list_own_crypto_addresses(identity.id)
    json(conn, Enum.map(addrs, &serialize_crypto/1))
  end

  def set_crypto_address(conn, params) do
    identity = conn.assigns.current_identity

    case Hybridsocial.Premium.set_crypto_address(identity.id, params) do
      {:ok, addr} ->
        conn |> put_status(:created) |> json(serialize_crypto(addr))

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "crypto.failed", details: format_errors(changeset)})
    end
  end

  def remove_crypto_address(conn, %{"coin" => coin}) do
    identity = conn.assigns.current_identity
    Hybridsocial.Premium.remove_crypto_address(identity.id, coin)
    json(conn, %{status: "ok"})
  end

  def public_crypto_addresses(conn, %{"id" => id}) do
    addrs = Hybridsocial.Premium.list_crypto_addresses(id)
    json(conn, Enum.map(addrs, &serialize_crypto/1))
  end

  defp serialize_crypto(addr) do
    %{
      id: addr.id,
      coin: addr.coin,
      coin_name: Hybridsocial.Premium.CryptoAddress.coin_name(addr.coin),
      address: addr.address,
      label: addr.label,
      is_public: addr.is_public
    }
  end

  # --- Familiar Followers ---

  def familiar_followers(conn, %{"id" => target_id}) do
    case conn.assigns[:current_identity] do
      %{id: viewer_id} ->
        accounts = Social.familiar_followers(viewer_id, target_id)
        json(conn, serialize_identities(accounts))

      _ ->
        json(conn, [])
    end
  end

  # --- Favourited/Reacted Posts ---

  def favourited_posts(conn, params) do
    identity = conn.assigns.current_identity
    max_id = params["max_id"]

    posts = Hybridsocial.Social.Posts.reacted_posts(identity.id, max_id: max_id)

    serialized =
      HybridsocialWeb.Serializers.PostSerializer.serialize_many(posts,
        current_identity_id: identity.id
      )

    Compat.json(conn, serialized, :statuses)
  end

  # --- Recovery Code ---

  @doc """
  POST /api/v1/accounts/recovery_code
  Body: {password}

  Generates (or rotates) the caller's recovery code. Returns the
  plaintext ONCE; the server stores only a hash. Users who lose this
  value and their email have no recovery path — the response warns them.
  """
  def generate_recovery_code(conn, %{"password" => password}) do
    identity = conn.assigns.current_identity

    case Accounts.generate_recovery_code(identity.id, password) do
      {:ok, code, updated} ->
        json(conn, %{
          recovery_code: code,
          generated_at: updated.recovery_code_generated_at,
          warning:
            "Save this code somewhere safe. It will not be shown again. " <>
              "If you lose both your password and this code, your account " <>
              "cannot be recovered."
        })

      {:error, :two_factor_required} ->
        conn
        |> put_status(:forbidden)
        |> json(%{
          error: "recovery.two_factor_required",
          message:
            "Two-factor authentication must be enabled before generating a " <>
              "recovery code. Enable 2FA in security settings, then try again."
        })

      {:error, :invalid_password} ->
        conn |> put_status(:forbidden) |> json(%{error: "auth.invalid_password"})

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

      {:error, reason} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: inspect(reason)})
    end
  end

  def generate_recovery_code(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{error: "validation.failed", required: ["password"]})
  end

  @doc """
  DELETE /api/v1/accounts/recovery_code
  Body: {password}

  Clears the caller's recovery code. They can generate a new one at any
  time. Requires current password so session theft can't drop the code.
  """
  def delete_recovery_code(conn, %{"password" => password}) do
    identity = conn.assigns.current_identity

    case Accounts.clear_recovery_code(identity.id, password) do
      {:ok, _} ->
        json(conn, %{status: "ok", message: "recovery_code.cleared"})

      {:error, :invalid_password} ->
        conn |> put_status(:forbidden) |> json(%{error: "auth.invalid_password"})

      {:error, reason} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: inspect(reason)})
    end
  end

  def delete_recovery_code(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{error: "validation.failed", required: ["password"]})
  end

  @doc "GET /api/v1/accounts/recovery_code — has-a-code status (no plaintext)."
  def recovery_code_status(conn, _params) do
    identity = conn.assigns.current_identity

    json(conn, %{
      enabled: not is_nil(identity.recovery_code_hash),
      generated_at: identity.recovery_code_generated_at,
      last_used_at: identity.recovery_code_last_used_at
    })
  end

  # --- Change Email ---

  # Starts an email change; the address switches only once the emailed link
  # is followed (AuthController.confirm_email_change/2).
  def change_email(conn, %{"email" => new_email, "password" => password})
      when is_binary(new_email) and is_binary(password) do
    identity = conn.assigns.current_identity

    case Accounts.request_email_change(identity.id, new_email, password) do
      {:ok, user} ->
        json(conn, %{status: "pending", pending_email: user.pending_email})

      {:error, :invalid_password} ->
        conn |> put_status(:forbidden) |> json(%{error: "auth.invalid_password"})

      {:error, :email_taken} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "account.email_taken"})

      {:error, :same_email} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "account.email_unchanged"})

      {:error, %Ecto.Changeset{}} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "account.email_invalid"})

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "account.not_found"})
    end
  end

  def change_email(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{error: "account.email_and_password_required"})
  end

  def cancel_email_change(conn, _params) do
    case Accounts.cancel_email_change(conn.assigns.current_identity.id) do
      {:ok, _} -> json(conn, %{status: "ok"})
      {:error, _} -> conn |> put_status(:not_found) |> json(%{error: "account.not_found"})
    end
  end

  # --- Blocked & Muted lists ---

  def blocked_accounts(conn, _params) do
    identity = conn.assigns.current_identity
    accounts = Social.blocked_accounts(identity.id)
    Compat.json(conn, serialize_identities(accounts), :accounts)
  end

  def muted_accounts(conn, _params) do
    identity = conn.assigns.current_identity
    accounts = Social.muted_accounts(identity.id)
    Compat.json(conn, serialize_identities(accounts), :accounts)
  end

  # --- Suggested Users ---

  def suggestions(conn, _params) do
    identity = conn.assigns.current_identity
    suggestions = Accounts.suggested_users(identity.id)
    json(conn, serialize_identities(suggestions))
  end

  # GET /api/v1/trends/accounts — trending personal profiles (Explore). Public
  # (optional auth): the viewer's follow state is fetched separately via
  # /accounts/relationships, same as other account lists.
  def trending_accounts(conn, _params) do
    case TimelineAccess.check(conn, :local) do
      :denied ->
        TimelineAccess.deny(conn)

      :ok ->
        accounts =
          Accounts.list_trending_accounts(
            viewer_id: viewer_identity_id(conn),
            local_only: TimelineAccess.local_only?(conn)
          )

        json(conn, serialize_identities(accounts))
    end
  end

  # --- Content Filters ---

  def list_filters(conn, _params) do
    identity = conn.assigns.current_identity
    filters = Social.list_user_filters(identity.id)

    json(
      conn,
      Enum.map(filters, fn f ->
        %{
          id: f.id,
          phrase: f.phrase,
          context: f.context,
          action: f.action,
          whole_word: f.whole_word,
          expires_at: f.expires_at
        }
      end)
    )
  end

  def create_filter(conn, params) do
    identity = conn.assigns.current_identity

    case Social.create_user_filter(identity.id, params) do
      {:ok, f} ->
        conn
        |> put_status(:created)
        |> json(%{
          id: f.id,
          phrase: f.phrase,
          context: f.context,
          action: f.action,
          whole_word: f.whole_word,
          expires_at: f.expires_at
        })

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "filter.create_failed", details: format_errors(changeset)})
    end
  end

  def update_filter(conn, %{"id" => id} = params) do
    identity = conn.assigns.current_identity

    case Social.update_user_filter(id, identity.id, params) do
      {:ok, f} ->
        json(conn, %{
          id: f.id,
          phrase: f.phrase,
          context: f.context,
          action: f.action,
          whole_word: f.whole_word,
          expires_at: f.expires_at
        })

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "filter.not_found"})

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "filter.update_failed", details: format_errors(changeset)})
    end
  end

  def delete_filter(conn, %{"id" => id}) do
    identity = conn.assigns.current_identity

    case Social.delete_user_filter(id, identity.id) do
      {:ok, _} -> json(conn, %{status: "ok"})
      {:error, :not_found} -> conn |> put_status(:not_found) |> json(%{error: "filter.not_found"})
    end
  end

  # --- Followed Hashtags ---

  def followed_tags(conn, _params) do
    identity = conn.assigns.current_identity
    tags = Social.followed_tags(identity.id)
    json(conn, tags)
  end

  def follow_tag(conn, %{"name" => name}) do
    identity = conn.assigns.current_identity
    {:ok, _} = Social.follow_tag(identity.id, name)
    json(conn, %{name: String.downcase(name), following: true})
  end

  def unfollow_tag(conn, %{"name" => name}) do
    identity = conn.assigns.current_identity
    Social.unfollow_tag(identity.id, name)
    json(conn, %{name: String.downcase(name), following: false})
  end

  # ── Hashtag muting ──────────────────────────────────────────────
  # Sugar over the user-content-filter API: "mute #news" is just a
  # whole-word `#news` phrase filter with action=hide across home /
  # public / notifications contexts.

  def mute_tag(conn, %{"name" => name}) do
    identity = conn.assigns.current_identity

    case Social.mute_hashtag(identity.id, name) do
      {:ok, _} ->
        json(conn, %{name: String.downcase(name), muted: true})

      {:error, _} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "tag.mute_failed"})
    end
  end

  def unmute_tag(conn, %{"name" => name}) do
    identity = conn.assigns.current_identity
    Social.unmute_hashtag(identity.id, name)
    json(conn, %{name: String.downcase(name), muted: false})
  end

  def tag_status(conn, %{"name" => name}) do
    identity = conn.assigns.current_identity

    json(conn, %{
      name: String.downcase(name),
      following: Social.following_tag?(identity.id, name),
      muted: Social.hashtag_muted?(identity.id, name)
    })
  end

  # --- Account Aliases ---

  def remove_alias(conn, %{"alias" => alias_uri}) do
    identity = conn.assigns.current_identity

    case Accounts.remove_alias(identity, alias_uri) do
      {:ok, updated} ->
        json(conn, %{also_known_as: updated.also_known_as})

      {:error, reason} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: inspect(reason)})
    end
  end

  def remove_alias(conn, _),
    do: conn |> put_status(:bad_request) |> json(%{error: "missing_params"})

  defp format_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
