defmodule Hybridsocial.Accounts do
  @moduledoc """
  The Accounts context. Manages identities, users, and organizations.
  """
  import Ecto.Query
  require Logger
  alias Hybridsocial.Repo
  alias Hybridsocial.Accounts.{Bot, Identity, Invite, User}

  @doc """
  Returns the bio rendered as safe HTML for display.

  Remote actors federate `summary` as HTML — we used to drop that
  HTML straight into the `bio` column and the frontend rendered it
  with text interpolation, so users saw literal `<br/>` / `<a>` /
  `&#39;` markup. Run remote bios through the basic scrubber so
  links and line breaks survive but scripts/iframes don't.

  Local bios are stored as plaintext (no markdown / HTML editor
  yet) — escape special chars and convert newlines to `<br>` so
  the same `{@html}` render path works for both.
  """
  def bio_html(%Identity{} = identity) do
    bio = identity.bio || ""

    cond do
      bio == "" ->
        ""

      remote_actor?(identity) or String.contains?(bio, "<") ->
        # Remote bios arrive as HTML; sanitize and ship.
        # Local bios with `<` shouldn't happen but defensively pass
        # them through the same scrubber so we never emit raw markup
        # we didn't approve.
        bio
        |> HtmlSanitizeEx.basic_html()
        |> harden_links()
        |> proxy_images()

      true ->
        bio
        |> escape_html()
        |> String.replace("\n", "<br>")
    end
  end

  def bio_html(_), do: ""

  defp escape_html(s) do
    s
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&#39;")
  end

  # `HtmlSanitizeEx.basic_html` strips dangerous attributes and tags,
  # but it doesn't add the rel/target hardening every fediverse client
  # ships on user-content links: noopener (blocks reverse-tabnab via
  # window.opener), noreferrer (no Referer leak to the link target),
  # nofollow (PageRank hygiene for spam), ugc (Google's
  # user-generated-content marker), plus target=_blank so a malicious
  # bio link can't navigate the user away from the profile page.
  defp harden_links(html) do
    Regex.replace(~r/<a\b([^>]*)>/i, html, fn _full, attrs ->
      attrs = String.trim(attrs)
      attrs = Regex.replace(~r/\s+(target|rel)\s*=\s*"[^"]*"/i, attrs, "")
      attrs = if attrs == "", do: "", else: " " <> attrs
      "<a#{attrs} rel=\"nofollow noopener noreferrer ugc\" target=\"_blank\">"
    end)
  end

  # Route every external <img src> through our media proxy so a remote
  # bio can't drop a tracking pixel onto every viewer's browser. The
  # proxy fetches and caches the asset server-side, so the user's IP
  # never reaches the source host. `MediaProxy.url/1` is a no-op for
  # URLs already on our domain.
  defp proxy_images(html) do
    Regex.replace(~r/<img\b([^>]*?)\bsrc\s*=\s*"([^"]+)"([^>]*)>/i, html, fn _full,
                                                                             before_attrs,
                                                                             src,
                                                                             after_attrs ->
      proxied = Hybridsocial.Media.MediaProxy.url(src)
      "<img#{before_attrs} src=\"#{proxied}\"#{after_attrs}>"
    end)
  end

  # Authoritative via `is_local` — an imported legacy actor has a
  # foreign-shaped URL but is local, so the `/actors/` URL heuristic
  # would wrongly flag it remote.
  defp remote_actor?(%Identity{} = identity) do
    not Hybridsocial.Federation.LocalUrl.local_identity?(identity)
  end

  defp remote_actor?(_), do: false

  # --- Identity queries ---

  def get_identity(id) do
    Identity
    |> where([i], is_nil(i.deleted_at))
    |> Repo.get(id)
  end

  def get_identity!(id) do
    Identity
    |> where([i], is_nil(i.deleted_at))
    |> Repo.get!(id)
  end

  @doc """
  Fetches an identity including soft-deleted ones. Used where a deleted
  account must still resolve to a struct (e.g. rendering "Deleted User"
  for a former DM participant).
  """
  def get_identity_including_deleted(id), do: Repo.get(Identity, id)

  def get_identity_by_handle(handle) do
    Identity
    |> where([i], i.handle == ^handle and is_nil(i.deleted_at))
    |> Repo.one()
  end

  @doc """
  Why an identity is suspended: `:account` for a suspension of that account,
  `:domain` for a remote account on a domain under a `suspend` instance policy,
  or `nil` when it isn't suspended.
  """
  def suspension_source(%Identity{is_suspended: true}), do: :account

  def suspension_source(%Identity{is_local: false, ap_actor_url: url}) when is_binary(url) do
    case Hybridsocial.Federation.ActivityMapper.extract_domain(url) do
      nil -> nil
      domain -> if Hybridsocial.Federation.domain_allowed?(domain), do: nil, else: :domain
    end
  end

  def suspension_source(%Identity{}), do: nil

  @doc """
  Whether an identity's profile and posts are off limits to this viewer.

  A locked account is hidden from anyone not logged in, whatever its posts'
  visibility, because someone who locked their account expects it to be private.
  A suspended one is hidden from everyone but staff, who need to review it, and
  the account itself.
  """
  def hidden_from_viewer?(%Identity{} = identity, viewer_id) do
    cond do
      is_nil(viewer_id) and identity.is_locked -> true
      is_nil(suspension_source(identity)) -> false
      is_nil(viewer_id) -> true
      viewer_id == identity.id -> false
      true -> not Hybridsocial.Auth.RBAC.staff?(viewer_id)
    end
  end

  @doc """
  The batch form of `hidden_from_viewer?/2`: of these identity ids, the ones whose
  content this viewer can't see. Staff are only looked up when there's something
  to hide from them.
  """
  def hidden_identity_ids(identity_ids, viewer_id) do
    suspended =
      identity_ids
      |> Enum.uniq()
      |> Hybridsocial.Feeds.Visibility.suspended_among()
      |> MapSet.delete(viewer_id)

    cond do
      MapSet.size(suspended) == 0 -> suspended
      is_nil(viewer_id) -> suspended
      Hybridsocial.Auth.RBAC.staff?(viewer_id) -> MapSet.new()
      true -> suspended
    end
  end

  def get_identity_with_user(id) do
    Identity
    |> where([i], is_nil(i.deleted_at))
    |> Repo.get(id)
    |> Repo.preload(:user)
  end

  # --- User registration ---

  def register_user(attrs) do
    with :ok <- check_registration_open(),
         :ok <- check_pow(attrs),
         :ok <- check_captcha(attrs),
         :ok <- check_email_domain(attrs),
         :ok <- check_handle_available(attrs),
         :ok <- check_invite_code(attrs) do
      do_register_user(attrs)
    end
  end

  # Taken in the same transaction as the account, so that people signing up at
  # the same moment can't share the last use of an invite.
  defp take_invite(%{"invite_code" => code}) when is_binary(code) do
    with {:error, reason} <- use_invite(code) do
      if Hybridsocial.Config.get("registration_mode", "open") == "invite_only",
        do: {:error, reason},
        else: {:ok, nil}
    end
  end

  defp take_invite(_attrs), do: {:ok, nil}

  defp do_register_user(attrs) do
    Ecto.Multi.new()
    |> Ecto.Multi.run(:invite, fn _repo, _ -> take_invite(attrs) end)
    |> Ecto.Multi.insert(:identity, fn _ ->
      %Identity{}
      |> Identity.create_changeset(Map.merge(attrs, %{"type" => "user"}))
    end)
    |> Ecto.Multi.insert(:user, fn %{identity: identity} ->
      %User{
        identity_id: identity.id,
        approval_required: Hybridsocial.Config.get("registration_mode", "open") == "approval"
      }
      |> User.registration_changeset(attrs)
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{identity: identity, user: user}} ->
        # Send confirmation email with plaintext token for the link. Attach
        # the identity so the email renders @handle (handle lives on Identity,
        # not User — otherwise the welcome line reads "@!").
        email_user = %{
          user
          | confirmation_token: user.confirmation_token_plaintext,
            identity: identity
        }

        try do
          email_user
          |> Hybridsocial.Emails.confirmation_email()
          |> Hybridsocial.Mailer.deliver()
        rescue
          _ -> :ok
        end

        # In approval mode the new account sits pending until an admin
        # acts; let opted-in admins know there's something to review.
        # Fire-and-forget — the user's registration shouldn't fail if
        # SMTP is down.
        if Hybridsocial.Config.get("registration_mode", "open") == "approval" do
          Task.Supervisor.start_child(Hybridsocial.TaskSupervisor, fn ->
            Hybridsocial.Notifications.StaffEmail.dispatch(
              "admin_pending_account",
              "users.edit",
              fn to, staff_identity ->
                Hybridsocial.Emails.admin_pending_account_email(
                  to,
                  staff_identity,
                  identity,
                  user
                )
              end
            )
          end)
        end

        identity = %{identity | user: user}
        Phoenix.PubSub.broadcast(Hybridsocial.PubSub, "identities", {:identity_created, identity})
        {:ok, identity}

      {:error, :user, changeset, %{identity: identity}} ->
        if hide_taken_email?(changeset) do
          notify_email_owner(attrs["email"])
          {:error, {:email_taken, identity}}
        else
          {:error, changeset}
        end

      {:error, _step, reason, _} ->
        {:error, reason}
    end
  end

  # Without email confirmation the new account works at once, so its absence
  # would show anyway: then the form may as well say why.
  defp hide_taken_email?(%Ecto.Changeset{errors: [email: {_, opts}]}),
    do: opts[:constraint] == :unique and Hybridsocial.Config.require_email_confirmation?()

  defp hide_taken_email?(_), do: false

  # Never a confirmation link, even if the account still lacks one: whoever
  # signed up first with this address may not be its owner, and the owner would
  # be confirming an account that someone else has the password of.
  defp notify_email_owner(email) do
    email
    |> get_user_by_email()
    |> Hybridsocial.Emails.email_already_registered_email()
    |> Hybridsocial.Mailer.deliver()
  rescue
    _ -> :ok
  end

  @doc """
  Admin-driven account creation. Bypasses turnstile / PoW / invite-code /
  email-domain checks because the caller is trusted staff, not a public
  signup. No confirmation email is sent; pass `"auto_confirm" => true`
  in `attrs` to mark the new account's email confirmed immediately.

  Requires the standard registration changeset fields:
  `handle`, `email`, `password`, `password_confirmation`.
  Optional: `display_name`, `bio`, `auto_confirm`.
  """
  def admin_create_user(attrs) do
    auto_confirm = attrs["auto_confirm"] == true or attrs["auto_confirm"] == "true"

    Ecto.Multi.new()
    |> Ecto.Multi.insert(:identity, fn _ ->
      %Identity{}
      |> Identity.create_changeset(Map.merge(attrs, %{"type" => "user"}))
    end)
    |> Ecto.Multi.insert(:user, fn %{identity: identity} ->
      %User{identity_id: identity.id}
      |> User.registration_changeset(attrs)
      |> maybe_mark_confirmed(auto_confirm)
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{identity: identity, user: user}} ->
        identity = %{identity | user: user}
        Phoenix.PubSub.broadcast(Hybridsocial.PubSub, "identities", {:identity_created, identity})
        {:ok, identity}

      {:error, :identity, changeset, _} ->
        {:error, changeset}

      {:error, :user, changeset, _} ->
        {:error, changeset}
    end
  end

  defp maybe_mark_confirmed(changeset, false), do: changeset

  defp maybe_mark_confirmed(changeset, true) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    changeset
    |> Ecto.Changeset.put_change(:confirmed_at, now)
    |> Ecto.Changeset.put_change(:confirmation_token, nil)
  end

  @doc """
  Runs the PoW + captcha gates against a request's params, in that order.
  Shared by the public auth entry points (login, registration, recovery,
  password reset) so bot protection is enforced consistently. Returns `:ok`
  when both pass (or are disabled), else `{:error, :pow_required}` or a
  captcha error (`:captcha_failed` / `:missing_token` / …).
  """
  def check_bot_gates(attrs) do
    with :ok <- check_pow(attrs) do
      check_captcha(attrs)
    end
  end

  defp check_pow(attrs) do
    if Hybridsocial.Auth.PoW.enabled?() do
      prefix = attrs["pow_prefix"]
      nonce = attrs["pow_nonce"]

      if prefix && nonce && Hybridsocial.Auth.PoW.verify(prefix, nonce) do
        :ok
      else
        {:error, :pow_required}
      end
    else
      :ok
    end
  end

  defp check_captcha(attrs) do
    if Hybridsocial.Auth.Captcha.enabled?() do
      # `captcha_token` is the provider-agnostic field; `cf_turnstile_token`
      # is kept for back-compat with clients built before the provider
      # selector existed.
      token = attrs["captcha_token"] || attrs["cf_turnstile_token"]

      case Hybridsocial.Auth.Captcha.verify(token) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      :ok
    end
  end

  defp check_email_domain(attrs) do
    case attrs["email"] do
      nil ->
        :ok

      email ->
        domain = email |> String.split("@") |> List.last()

        try do
          # Check the dedicated email_domain_bans table
          if Hybridsocial.Moderation.email_domain_banned?(domain) do
            {:error, :email_domain_banned}
          else
            # Also check the legacy banned_domains table with type "email"
            if function_exported?(Hybridsocial.Moderation, :domain_banned?, 2) and
                 Hybridsocial.Moderation.domain_banned?(domain, "email") do
              {:error, :email_domain_banned}
            else
              :ok
            end
          end
        rescue
          _ -> :ok
        end
    end
  end

  defp check_handle_available(attrs) do
    case attrs["handle"] do
      nil ->
        :ok

      handle ->
        if handle_reserved?(handle) do
          {:error, :handle_reserved}
        else
          :ok
        end
    end
  end

  # Backend-authoritative registration gate. "closed" rejects all signups
  # (the frontend also hides the form, but that isn't enforcement).
  defp check_registration_open do
    case Hybridsocial.Config.get("registration_mode", "open") do
      "closed" -> {:error, :registration_closed}
      _ -> :ok
    end
  end

  defp check_invite_code(attrs) do
    reg_mode = Hybridsocial.Config.get("registration_mode", "open")

    if reg_mode == "invite_only" do
      case attrs["invite_code"] do
        nil ->
          {:error, :invite_required}

        code ->
          case validate_invite_code(code) do
            {:ok, _invite} -> :ok
            {:error, reason} -> {:error, reason}
          end
      end
    else
      :ok
    end
  end

  # --- Invite Codes ---

  @doc "Create a new invite code."
  def create_invite(attrs) do
    %Invite{}
    |> Invite.create_changeset(attrs)
    |> Repo.insert()
  end

  @doc "List all invites."
  def list_invites do
    Invite
    |> order_by([i], desc: i.inserted_at)
    |> Repo.all()
    |> Repo.preload(:creator)
  end

  @doc "Disable an invite."
  def disable_invite(id) do
    case Repo.get(Invite, id) do
      nil -> {:error, :not_found}
      invite -> invite |> Ecto.Changeset.change(disabled: true) |> Repo.update()
    end
  end

  @doc "Delete an invite."
  def delete_invite(id) do
    case Repo.get(Invite, id) do
      nil -> {:error, :not_found}
      invite -> Repo.delete(invite)
    end
  end

  @doc "Validate and increment usage of an invite code."
  def use_invite(code) when is_binary(code) do
    case validate_invite_code(code) do
      {:ok, invite} ->
        Invite
        |> where([i], i.id == ^invite.id and (is_nil(i.max_uses) or i.uses < i.max_uses))
        |> Repo.update_all(inc: [uses: 1])
        |> case do
          {1, _} -> {:ok, %{invite | uses: invite.uses + 1}}
          {0, _} -> {:error, :invite_max_uses_reached}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Validate an invite code — checks existence, disabled, expiry, max uses."
  def validate_invite_code(code) when is_binary(code) do
    case Repo.one(from(i in Invite, where: i.code == ^code)) do
      nil ->
        {:error, :invalid_invite_code}

      %Invite{disabled: true} ->
        {:error, :invite_disabled}

      %Invite{expires_at: expires_at} = invite when not is_nil(expires_at) ->
        if DateTime.compare(DateTime.utc_now(), expires_at) == :gt do
          {:error, :invite_expired}
        else
          check_invite_uses(invite)
        end

      invite ->
        check_invite_uses(invite)
    end
  end

  defp check_invite_uses(%Invite{max_uses: nil} = invite), do: {:ok, invite}

  defp check_invite_uses(%Invite{uses: uses, max_uses: max_uses} = invite) do
    if uses >= max_uses do
      {:error, :invite_max_uses_reached}
    else
      {:ok, invite}
    end
  end

  # --- Authentication ---

  def get_user_by_email(email) do
    # Look up by the blind index — the email column itself is encrypted.
    hash = Hybridsocial.Crypto.blind_index(email, "user.email")

    User
    |> where([u], u.email_hash == ^hash)
    |> Repo.one()
    |> case do
      nil -> nil
      user -> Repo.preload(user, :identity)
    end
  end

  @doc """
  Look up a local user by their identity handle (username). Only local
  identities own a user row — remote actors fall through to nil, so they
  can't be logged into. Handles are globally unique in `identities`, so
  this resolves to at most one user.
  """
  def get_user_by_handle(handle) when is_binary(handle) do
    case get_identity_by_handle(handle) do
      nil ->
        nil

      identity ->
        User
        |> where([u], u.identity_id == ^identity.id)
        |> Repo.one()
        |> case do
          nil -> nil
          user -> Repo.preload(user, :identity)
        end
    end
  end

  def get_user_by_handle(_), do: nil

  # `identifier` is either an email or a handle (username) — the login
  # form accepts both. Email is tried first (the common case); a handle
  # input simply misses the email blind index and falls through.
  def get_user_by_login(identifier),
    do: get_user_by_email(identifier) || get_user_by_handle(identifier)

  def authenticate_user(identifier, password) do
    case get_user_by_login(identifier) do
      nil ->
        # Prevent timing attacks
        Bcrypt.no_user_verify()
        {:error, :invalid_credentials}

      user ->
        # The password first: the other answers tell that the account exists.
        if Bcrypt.verify_pass(password, user.password_hash) do
          with :ok <- check_may_sign_in(user), do: {:ok, user}
        else
          {:error, :invalid_credentials}
        end
    end
  end

  @doc "The same gates as `authenticate_user/2`, for a login without a password."
  def check_may_sign_in(%User{identity: identity} = user) do
    cond do
      identity.is_suspended -> {:error, :account_suspended}
      identity.deleted_at -> {:error, :account_deleted}
      unconfirmed?(user) -> {:error, :email_not_confirmed, user.identity_id}
      user.approval_required and is_nil(user.approved_at) -> {:error, :awaiting_approval}
      true -> :ok
    end
  end

  defp unconfirmed?(user) do
    is_nil(user.confirmed_at) and Hybridsocial.Config.require_email_confirmation?()
  end

  # --- Email confirmation ---

  @doc """
  Regenerates a confirmation token for an unconfirmed local account and
  re-sends the confirmation email. Non-committal: always returns `{:ok, :sent}`
  (a confirmed user or unknown email is a no-op) so it can't be used to probe
  which addresses have accounts. Abuse is bounded by the endpoint rate limit.
  """
  def resend_confirmation_email(email) when is_binary(email) and email != "" do
    case get_user_by_email(email) do
      %User{confirmed_at: nil} = user ->
        token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

        user
        |> Ecto.Changeset.change(%{
          confirmation_token: User.hash_token(token),
          confirmation_sent_at: DateTime.utc_now()
        })
        |> Repo.update()

        # Plaintext token rides the email link; the DB holds only the hash.
        email_user = %{user | confirmation_token: token}

        try do
          email_user
          |> Hybridsocial.Emails.confirmation_email()
          |> Hybridsocial.Mailer.deliver()
        rescue
          _ -> :ok
        end

        {:ok, :sent}

      _ ->
        {:ok, :sent}
    end
  end

  def resend_confirmation_email(_), do: {:ok, :sent}

  def confirm_user(token) do
    hashed = User.hash_token(token)

    User
    |> where([u], u.confirmation_token == ^hashed)
    |> Repo.one()
    |> case do
      nil ->
        {:error, :invalid_token}

      user ->
        if confirmation_expired?(user) do
          {:error, :invalid_token}
        else
          user
          |> User.confirm_changeset()
          |> maybe_auto_approve()
          |> Repo.update()
        end
    end
  end

  # The sign-in page offers to send a new link.
  @confirmation_days 7

  defp confirmation_expired?(%User{confirmation_sent_at: nil}), do: false

  defp confirmation_expired?(%User{confirmation_sent_at: sent_at}),
    do: DateTime.diff(DateTime.utc_now(), sent_at, :day) >= @confirmation_days

  # When the instance does not require manual approval (any registration_mode
  # other than "approval"), a verified email is all that's needed — stamp
  # `approved_at` at confirmation time so the account isn't left sitting in the
  # admin approval queue. In "approval" mode we leave it for an admin to act.
  defp maybe_auto_approve(changeset) do
    if Hybridsocial.Config.get("registration_mode", "open") == "approval" do
      changeset
    else
      Ecto.Changeset.put_change(
        changeset,
        :approved_at,
        DateTime.utc_now() |> DateTime.truncate(:microsecond)
      )
    end
  end

  # --- Profile updates ---

  def update_identity(identity, attrs, opts \\ []) do
    changeset =
      case Keyword.get(opts, :profile_fields) do
        nil ->
          Identity.update_changeset(identity, attrs)

        fields ->
          identity |> Identity.update_changeset(attrs) |> Identity.put_profile_fields(fields)
      end

    case Repo.update(changeset) do
      {:ok, updated} ->
        Phoenix.PubSub.broadcast(Hybridsocial.PubSub, "identities", {:identity_updated, updated})
        {:ok, updated}

      error ->
        error
    end
  end

  def admin_update_identity(identity, attrs) do
    case identity |> Identity.admin_update_changeset(attrs) |> Repo.update() do
      {:ok, updated} ->
        Phoenix.PubSub.broadcast(Hybridsocial.PubSub, "identities", {:identity_updated, updated})
        {:ok, updated}

      error ->
        error
    end
  end

  def change_handle(identity, new_handle) do
    old_handle = identity.handle

    Ecto.Multi.new()
    |> Ecto.Multi.insert(:handle_history, fn _ ->
      %Hybridsocial.Accounts.HandleHistory{
        identity_id: identity.id,
        old_handle: old_handle,
        changed_at: DateTime.utc_now(),
        reserved_until: DateTime.add(DateTime.utc_now(), 365 * 24 * 3600, :second)
      }
    end)
    |> Ecto.Multi.update(:identity, fn _ ->
      identity
      |> Ecto.Changeset.change(handle: new_handle)
      |> Ecto.Changeset.unique_constraint(:handle)
    end)
    |> Repo.transaction()
  end

  def handle_reserved?(handle) do
    normalized = String.downcase(handle)

    # Check 1: Previously used handle (cooling-off period)
    history_reserved =
      Hybridsocial.Accounts.HandleHistory
      |> where([h], h.old_handle == ^handle and h.reserved_until > ^DateTime.utc_now())
      |> Repo.exists?()

    # Check 2: Admin-configured blocklist
    blocklist = Hybridsocial.Config.get("reserved_handles", [])

    blocklist_reserved =
      is_list(blocklist) and
        Enum.any?(blocklist, fn blocked ->
          String.downcase(to_string(blocked)) == normalized
        end)

    # Check 3: Short handle requires premium purchase
    short_handle_blocked = short_handle_restricted?(normalized)

    history_reserved or blocklist_reserved or short_handle_blocked or
      Hybridsocial.Social.EveryoneMention.reserved_handle?(handle)
  end

  @doc "Check if a short handle requires premium purchase."
  def short_handle_restricted?(handle) do
    len = String.length(handle)

    cond do
      len == 1 and Hybridsocial.Config.get("premium_1char_handle_enabled", false) -> true
      len == 2 and Hybridsocial.Config.get("premium_2char_handle_enabled", false) -> true
      len == 3 and Hybridsocial.Config.get("premium_3char_handle_enabled", false) -> true
      true -> false
    end
  end

  # --- Suspension (with cascade to subaccounts) ---

  def suspend_identity(identity) do
    Ecto.Multi.new()
    |> Ecto.Multi.update(:identity, Identity.suspend_changeset(identity))
    |> Ecto.Multi.run(:cascade_children, fn _repo, _ ->
      cascade_suspend_children(identity.id)
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{identity: identity, cascade_children: child_ids}} ->
        Enum.each([identity.id | child_ids], &close_live_connections/1)
        {:ok, identity}

      {:error, :identity, changeset, _} ->
        {:error, changeset}

      {:error, _, reason, _} ->
        {:error, reason}
    end
  end

  # New requests are refused by `Plugs.Auth`; these were let in before.
  defp close_live_connections(identity_id) do
    Phoenix.PubSub.broadcast(Hybridsocial.PubSub, "session:#{identity_id}", :account_suspended)
    HybridsocialWeb.Endpoint.broadcast("user_socket:#{identity_id}", "disconnect", %{})
  end

  @doc "Whether the account exists and is neither deleted nor suspended."
  def active_identity?(identity_id),
    do: match?(%Identity{is_suspended: false}, get_identity(identity_id))

  def unsuspend_identity(identity) do
    Ecto.Multi.new()
    |> Ecto.Multi.update(:identity, Identity.unsuspend_changeset(identity))
    |> Ecto.Multi.run(:cascade_children, fn _repo, _ ->
      cascade_unsuspend_children(identity.id)
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{identity: identity}} -> {:ok, identity}
      {:error, :identity, changeset, _} -> {:error, changeset}
      {:error, _, reason, _} -> {:error, reason}
    end
  end

  defp cascade_suspend_children(parent_id) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {_count, ids} =
      Identity
      |> where([i], i.parent_identity_id == ^parent_id and is_nil(i.deleted_at))
      |> select([i], i.id)
      |> Repo.update_all(set: [is_suspended: true, suspended_at: now])

    {:ok, ids}
  end

  defp cascade_unsuspend_children(parent_id) do
    {count, _} =
      Identity
      |> where([i], i.parent_identity_id == ^parent_id and is_nil(i.deleted_at))
      |> Repo.update_all(set: [is_suspended: false, suspended_at: nil])

    {:ok, count}
  end

  # --- Silencing ---

  def silence_identity(identity, attrs \\ %{}) do
    identity
    |> Identity.silence_changeset(attrs)
    |> Repo.update()
  end

  def unsilence_identity(identity) do
    identity
    |> Identity.unsilence_changeset()
    |> Repo.update()
  end

  # --- Shadow Banning ---

  def shadow_ban_identity(identity) do
    identity
    |> Identity.shadow_ban_changeset()
    |> Repo.update()
  end

  def unshadow_ban_identity(identity) do
    identity
    |> Identity.unshadow_ban_changeset()
    |> Repo.update()
  end

  # --- Sensitivity Forcing ---

  def force_sensitive_identity(identity) do
    identity
    |> Identity.force_sensitive_changeset()
    |> Repo.update()
  end

  def unforce_sensitive_identity(identity) do
    identity
    |> Identity.unforce_sensitive_changeset()
    |> Repo.update()
  end

  # --- Admin Token Revocation ---

  @doc "Revokes all active OAuth tokens for an identity. Used by admin actions."
  def admin_revoke_all_tokens(identity_id) do
    revoke_all_tokens(identity_id)
  end

  # --- Subaccounts ---

  @doc "Creates a bot subaccount under the given parent user identity."
  def create_bot(parent_identity_id, attrs) do
    with :ok <- check_subaccount_limit(parent_identity_id, "bot") do
      Ecto.Multi.new()
      |> Ecto.Multi.insert(:identity, fn _ ->
        %Identity{}
        |> Identity.create_changeset(%{
          "type" => "bot",
          "handle" => attrs["handle"],
          "display_name" => attrs["display_name"],
          "bio" => attrs["bio"],
          "parent_identity_id" => parent_identity_id,
          "is_bot" => true
        })
      end)
      |> Ecto.Multi.insert(:bot, fn %{identity: identity} ->
        %Bot{identity_id: identity.id}
        |> Bot.changeset(attrs)
      end)
      |> Repo.transaction()
      |> case do
        {:ok, %{identity: identity, bot: bot}} ->
          {:ok, %{identity | bot: bot}}

        {:error, :identity, changeset, _} ->
          {:error, changeset}

        {:error, :bot, changeset, _} ->
          {:error, changeset}
      end
    end
  end

  @doc "Lists all subaccounts (children) of a parent identity."
  def list_subaccounts(parent_identity_id, opts \\ []) do
    type = Keyword.get(opts, :type)

    Identity
    |> where([i], i.parent_identity_id == ^parent_identity_id and is_nil(i.deleted_at))
    |> filter_by_type(type)
    |> order_by([i], asc: i.inserted_at)
    |> Repo.all()
  end

  @doc "Counts subaccounts of a given type for a parent identity."
  def count_subaccounts(parent_identity_id, type) do
    Identity
    |> where(
      [i],
      i.parent_identity_id == ^parent_identity_id and i.type == ^type and is_nil(i.deleted_at)
    )
    |> Repo.aggregate(:count)
  end

  @doc "Checks if the parent identity can create another subaccount of the given type."
  def check_subaccount_limit(parent_identity_id, type) do
    max = subaccount_limit(type)
    current = count_subaccounts(parent_identity_id, type)

    if current >= max do
      {:error, :subaccount_limit_reached}
    else
      :ok
    end
  end

  defp subaccount_limit("bot"), do: Hybridsocial.Config.get("max_bots_per_user", 4)

  defp subaccount_limit("organization"),
    do: Hybridsocial.Config.get("max_organizations_per_user", 2)

  defp subaccount_limit("group"), do: Hybridsocial.Config.get("max_groups_per_user", 4)
  defp subaccount_limit(_), do: 0

  @doc "Gets a subaccount identity, verifying it belongs to the parent."
  def get_subaccount(parent_identity_id, child_identity_id) do
    Identity
    |> where(
      [i],
      i.id == ^child_identity_id and i.parent_identity_id == ^parent_identity_id and
        is_nil(i.deleted_at)
    )
    |> Repo.one()
  end

  # --- Account deletion ---

  def soft_delete_identity(identity) do
    Ecto.Multi.new()
    |> Ecto.Multi.update(:identity, Identity.soft_delete_changeset(identity))
    |> Ecto.Multi.run(:cascade_children, fn _repo, _ ->
      cascade_soft_delete_children(identity.id)
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{identity: deleted}} ->
        Phoenix.PubSub.broadcast(
          Hybridsocial.PubSub,
          "identities",
          {:identity_deleted, deleted.id}
        )

        {:ok, deleted}

      {:error, :identity, changeset, _} ->
        {:error, changeset}

      {:error, _, reason, _} ->
        {:error, reason}
    end
  end

  defp cascade_soft_delete_children(parent_id) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {count, _} =
      Identity
      |> where([i], i.parent_identity_id == ^parent_id and is_nil(i.deleted_at))
      |> Repo.update_all(set: [deleted_at: now])

    {:ok, count}
  end

  # --- Listing ---

  @admin_sort_columns %{
    "handle" => :handle,
    "created_at" => :inserted_at,
    "status" => :is_suspended,
    "trust_level" => :trust_level
  }

  @doc """
  One page of identities for the admin panel, as `{identities, total}`.

  Options: `:limit`, `:offset`, `:id`, `:search`, `:status` ("active" or
  "suspended"), `:local` (boolean), `:email` ("verified" or "unverified"), `:type`,
  `:sort` (a key of `@admin_sort_columns`) and `:dir` ("asc" or "desc").

  Offset paging is deliberate: this is a page-numbered table over a bounded set
  with a choice of sort, not a feed. `id` is the tie-breaker, so pages stay stable
  across the many rows that share a sort value.

  Emails are encrypted at rest, so they can't be sorted or partially matched here.
  `:search` finds an email only by its exact address, through the blind index.
  """
  def list_identities_page(opts \\ []) do
    query =
      Identity
      |> where([i], is_nil(i.deleted_at))
      |> filter_by_id(opts[:id])
      |> filter_by_type(opts[:type])
      |> filter_by_local(opts[:local])
      |> filter_by_status(opts[:status])
      |> filter_by_email_state(opts[:email])
      |> filter_by_search(opts[:search])

    total = Repo.aggregate(query, :count, :id)

    identities =
      query
      |> order_identities(opts[:sort], opts[:dir])
      |> limit(^Keyword.get(opts, :limit, 40))
      |> offset(^Keyword.get(opts, :offset, 0))
      |> Repo.all()
      |> Repo.preload(:user)

    {identities, total}
  end

  defp filter_by_id(query, nil), do: query
  defp filter_by_id(query, id), do: where(query, [i], i.id == ^id)

  defp filter_by_type(query, nil), do: query
  defp filter_by_type(query, type), do: where(query, [i], i.type == ^type)

  # `is_local`, not the actor URL: local identities have one too.
  defp filter_by_local(query, nil), do: query
  defp filter_by_local(query, local), do: where(query, [i], i.is_local == ^local)

  defp filter_by_status(query, "active"), do: where(query, [i], i.is_suspended == false)
  defp filter_by_status(query, "suspended"), do: where(query, [i], i.is_suspended == true)
  defp filter_by_status(query, _status), do: query

  # Only accounts with a User row have an email to verify. Remote identities and
  # subaccounts don't, so an email filter leaves them out.
  defp filter_by_email_state(query, "verified") do
    from i in query,
      join: u in User,
      on: u.identity_id == i.id,
      where: not is_nil(u.confirmed_at)
  end

  defp filter_by_email_state(query, "unverified") do
    from i in query, join: u in User, on: u.identity_id == i.id, where: is_nil(u.confirmed_at)
  end

  defp filter_by_email_state(query, _state), do: query

  defp filter_by_search(query, search) when search in [nil, ""], do: query

  defp filter_by_search(query, search) do
    term = search |> String.trim() |> String.trim_leading("@") |> String.slice(0, 100)
    pattern = "%#{escape_like_pattern(term)}%"

    # The actor URL only counts for remote rows: every local URL contains our own
    # host, so searching for it would match all local accounts.
    matches =
      dynamic(
        [i],
        ilike(i.handle, ^pattern) or ilike(i.display_name, ^pattern) or
          (i.is_local == false and ilike(i.ap_actor_url, ^pattern))
      )

    where(query, ^(matches |> or_remote_acct(term) |> or_exact_email(term)))
  end

  # `bob@evil.example`: the actor URL holds both parts, but not with the @.
  defp or_remote_acct(matches, term) do
    case String.split(term, "@", parts: 2) do
      [user, domain] when user != "" and domain != "" ->
        user_pattern = "%#{escape_like_pattern(user)}%"
        domain_pattern = "%://#{escape_like_pattern(domain)}%"

        dynamic(
          [i],
          ^matches or
            (i.is_local == false and ilike(i.ap_actor_url, ^user_pattern) and
               ilike(i.ap_actor_url, ^domain_pattern))
        )

      _ ->
        matches
    end
  end

  defp or_exact_email(matches, term) do
    with true <- String.contains?(term, "@"),
         %User{identity_id: identity_id} <- get_user_by_email(term) do
      dynamic([i], ^matches or i.id == ^identity_id)
    else
      _ -> matches
    end
  end

  defp escape_like_pattern(term), do: String.replace(term, ~r/([\\\\%_])/, "\\\\\\1")

  defp order_identities(query, sort, dir) do
    column = Map.get(@admin_sort_columns, sort, :inserted_at)
    direction = if dir == "asc", do: :asc, else: :desc

    order_by(query, [i], [{^direction, field(i, ^column)}, {^direction, i.id}])
  end

  # --- Password Reset ---

  # Map form (from the public endpoint): gate on PoW + captcha before doing
  # anything, so reset-email requests are as abuse-resistant as signup /
  # recovery. Returns {:error, :pow_required} / {:error, :captcha_failed}
  # when the gates aren't satisfied.
  def request_password_reset(attrs) when is_map(attrs) do
    with :ok <- check_pow(attrs),
         :ok <- check_captcha(attrs) do
      do_request_password_reset(attrs["email"])
    end
  end

  def request_password_reset(email) when is_binary(email) do
    do_request_password_reset(email)
  end

  defp do_request_password_reset(email) when is_binary(email) do
    case get_user_by_email(email) do
      nil ->
        # Don't leak whether email exists
        {:ok, :sent}

      user ->
        token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
        hashed = User.hash_token(token)

        user
        |> Ecto.Changeset.change(
          reset_token: hashed,
          reset_token_at: DateTime.utc_now() |> DateTime.truncate(:microsecond)
        )
        |> Repo.update()

        # Pass the plaintext token for the email link
        email_user = %{user | reset_token: token}

        try do
          email_user
          |> Hybridsocial.Emails.password_reset_email()
          |> Hybridsocial.Mailer.deliver()
        rescue
          _ -> :ok
        end

        {:ok, :sent}
    end
  end

  # Missing/blank email — same non-committal response, no enumeration signal.
  defp do_request_password_reset(_), do: {:ok, :sent}

  def reset_password(token, password, password_confirmation) do
    hashed = User.hash_token(token)

    case Repo.one(from u in User, where: u.reset_token == ^hashed) do
      nil ->
        {:error, :invalid_token}

      user ->
        # Token lifetime is configurable (`password_reset_ttl_seconds`,
        # default 1 hour) so an onboarding/migration batch can issue
        # longer-lived links without weakening day-to-day resets.
        ttl =
          case Hybridsocial.Config.get("password_reset_ttl_seconds", 3600) do
            n when is_integer(n) and n > 0 -> n
            _ -> 3600
          end

        if DateTime.diff(DateTime.utc_now(), user.reset_token_at) > ttl do
          {:error, :token_expired}
        else
          result =
            user
            |> User.password_changeset(%{
              "password" => password,
              "password_confirmation" => password_confirmation
            })
            |> Ecto.Changeset.put_change(:reset_token, nil)
            |> Ecto.Changeset.put_change(:reset_token_at, nil)
            |> Repo.update()

          # Revoke all existing tokens for this user on password change
          case result do
            {:ok, _} ->
              revoke_all_tokens(user.identity_id)
              result

            error ->
              error
          end
        end
    end
  end

  defp revoke_all_tokens(identity_id) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {count, hashes} =
      from(t in Hybridsocial.Auth.OAuthToken,
        where: t.identity_id == ^identity_id and is_nil(t.revoked_at),
        select: t.token_hash
      )
      |> Repo.update_all(set: [revoked_at: now])

    # Otherwise a token keeps working until its cached session runs out.
    Enum.each(hashes, &Hybridsocial.Cache.TokenCache.invalidate_session/1)
    {count, nil}
  end

  @doc """
  Changes the password of someone signed in. Their other sessions end, in case
  the old password was known to someone else; the one with `current_token` stays.
  """
  def change_password(identity_id, current_password, new_password, current_token) do
    with :ok <- check_password(identity_id, current_password),
         {:ok, user} <-
           identity_id
           |> get_user()
           |> User.password_changeset(%{
             "password" => new_password,
             "password_confirmation" => new_password
           })
           |> Repo.update() do
      Hybridsocial.Auth.revoke_other_sessions(identity_id, current_token)
      {:ok, user}
    end
  end

  @doc "Whether this is the account's password, for confirming a step that can't be undone."
  def check_password(identity_id, password) when is_binary(password) do
    case get_user(identity_id) do
      %User{password_hash: hash} when is_binary(hash) ->
        if Bcrypt.verify_pass(password, hash), do: :ok, else: {:error, :invalid_password}

      _ ->
        {:error, :invalid_password}
    end
  end

  def check_password(_identity_id, _password), do: {:error, :invalid_password}

  # --- Two-Factor Authentication ---

  alias Hybridsocial.Auth.TOTP

  @doc "Generates a TOTP secret, stores it on the user, returns secret + URI."
  def setup_2fa(identity_id) do
    case get_user(identity_id) do
      nil ->
        {:error, :not_found}

      # A new secret would replace the working one: turn 2FA off first, which
      # asks for a code.
      %User{otp_enabled: true} ->
        {:error, :already_enabled}

      user ->
        secret = TOTP.generate_secret()

        case user |> User.otp_setup_changeset(secret) |> Repo.update() do
          {:ok, _user} ->
            uri = TOTP.generate_uri(secret, user.email)
            encoded_secret = Base.encode32(secret, padding: false)
            {:ok, %{secret: encoded_secret, uri: uri}}

          {:error, changeset} ->
            {:error, changeset}
        end
    end
  end

  @doc "Verifies the TOTP code and enables 2FA."
  def enable_2fa(identity_id, code) do
    case get_user(identity_id) do
      nil ->
        {:error, :not_found}

      user ->
        limit_otp_attempts(identity_id, fn ->
          with {:ok, secret} <- decode_otp_secret(user),
               true <- TOTP.valid_code?(secret, code) do
            user |> User.otp_enable_changeset() |> Repo.update()
          else
            _ -> {:error, :invalid_code}
          end
        end)
    end
  end

  @doc "Verifies the TOTP code and disables 2FA."
  def disable_2fa(identity_id, code) do
    case get_user(identity_id) do
      nil ->
        {:error, :not_found}

      user ->
        limit_otp_attempts(identity_id, fn ->
          with {:ok, secret} <- decode_otp_secret(user),
               true <- TOTP.valid_code?(secret, code) do
            user |> User.otp_disable_changeset() |> Repo.update()
          else
            _ -> {:error, :invalid_code}
          end
        end)
    end
  end

  @doc """
  Admin-only: clears TOTP, recovery codes and security keys without
  requiring a current code. Used when a user is locked out and has asked
  staff to remove 2FA so they can log in again.
  """
  def admin_disable_2fa(identity_id) do
    case get_user(identity_id) do
      nil ->
        {:error, :not_found}

      user ->
        Repo.transaction(fn ->
          Repo.delete_all(
            where(Hybridsocial.Auth.WebauthnCredential, [c], c.identity_id == ^identity_id)
          )

          user |> User.otp_disable_changeset() |> Repo.update!()
        end)
    end
  end

  @doc """
  Admin-only: marks a local user's email as confirmed without requiring
  them to click the link. Idempotent — returns `{:ok, :already_confirmed}`
  if the user was already confirmed. Returns `{:error, :not_found}` for
  remote identities or subaccounts that have no `users` row.
  """
  def admin_confirm_email(identity_id) do
    case get_user(identity_id) do
      nil ->
        {:error, :not_found}

      %User{confirmed_at: %DateTime{}} ->
        {:ok, :already_confirmed}

      user ->
        now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

        user
        |> Ecto.Changeset.change(%{confirmed_at: now, confirmation_token: nil})
        |> Repo.update()
    end
  end

  @doc """
  Admin-only: sends a password-reset email to a local user identified
  by identity_id. Unlike `request_password_reset/1` (the public-facing
  version, which intentionally swallows errors and always returns
  `:sent` to avoid leaking whether an email exists), this one surfaces
  real delivery failures — the admin needs to know whether the mail
  actually went out.

  Returns:
    * `{:ok, :sent}` — token generated and handed off to the Mailer.
    * `{:error, :not_found}` — no local user / no email on file.
    * `{:error, :email_not_configured}` — the Mailer is on the Local /
      Test adapter, which means the operator hasn't wired SMTP or
      Resend and the email would be silently discarded.
    * `{:error, {:delivery_failed, reason}}` — the adapter tried and
      returned an error.
  """
  def admin_send_password_reset_email(identity_id) do
    case get_user_by_identity(identity_id) do
      %User{email: email} = user when is_binary(email) and email != "" ->
        case check_email_configured() do
          :ok -> deliver_reset_email(user)
          {:error, _} = err -> err
        end

      _ ->
        {:error, :not_found}
    end
  end

  defp deliver_reset_email(user) do
    token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
    hashed = User.hash_token(token)

    user
    |> Ecto.Changeset.change(
      reset_token: hashed,
      reset_token_at: DateTime.utc_now() |> DateTime.truncate(:microsecond)
    )
    |> Repo.update()

    email_user = %{user | reset_token: token}

    case email_user
         |> Hybridsocial.Emails.password_reset_email()
         |> Hybridsocial.Mailer.deliver() do
      {:ok, _} -> {:ok, :sent}
      {:error, reason} -> {:error, {:delivery_failed, reason}}
    end
  end

  # The Local and Test adapters pretend to deliver but drop the mail on
  # the floor — treat them as "not configured" so the admin gets a
  # clear error instead of a misleading success.
  defp check_email_configured do
    case Application.get_env(:hybridsocial, Hybridsocial.Mailer, [])[:adapter] do
      Swoosh.Adapters.Local -> {:error, :email_not_configured}
      Swoosh.Adapters.Test -> {:error, :email_not_configured}
      nil -> {:error, :email_not_configured}
      _ -> :ok
    end
  end

  @doc "Verifies a TOTP code for login and for unlocking the admin panel."
  def verify_2fa(identity_id, code) do
    case get_user(identity_id) do
      nil ->
        {:error, :not_found}

      user ->
        limit_otp_attempts(identity_id, fn ->
          with {:ok, secret} <- decode_otp_secret(user),
               step when is_integer(step) <- TOTP.step(secret, code),
               true <- first_use?(identity_id, step) do
            with :ok <- check_may_sign_in(Repo.preload(user, :identity)), do: {:ok, user}
          else
            _ -> {:error, :invalid_code}
          end
        end)
    end
  end

  # A code stays valid for up to 90 seconds; without this, one seen over a
  # shoulder could be used again.
  defp first_use?(identity_id, step) do
    {count, _} =
      User
      |> where([u], u.identity_id == ^identity_id)
      |> where([u], is_nil(u.otp_last_step) or u.otp_last_step < ^step)
      |> Repo.update_all(set: [otp_last_step: step])

    count == 1
  end

  @otp_attempts 10
  @otp_attempt_window 900

  # Everywhere a code is checked, per account: the request limit is per address.
  defp limit_otp_attempts(identity_id, check) do
    if count_otp_attempt(identity_id) > @otp_attempts do
      {:error, :too_many_attempts}
    else
      result = check.()
      if match?({:ok, _}, result), do: clear_otp_attempts(identity_id)
      result
    end
  end

  defp count_otp_attempt(identity_id) do
    now = DateTime.utc_now()
    cutoff = DateTime.add(now, -@otp_attempt_window, :second)

    {_, counts} =
      User
      |> where([u], u.identity_id == ^identity_id)
      |> select([u], u.otp_attempts)
      |> update([u],
        set: [
          otp_attempts:
            fragment(
              "CASE WHEN ? > ? THEN ? + 1 ELSE 1 END",
              u.otp_attempts_since,
              ^cutoff,
              u.otp_attempts
            ),
          otp_attempts_since:
            fragment(
              "CASE WHEN ? > ? THEN ? ELSE ? END",
              u.otp_attempts_since,
              ^cutoff,
              u.otp_attempts_since,
              ^now
            )
        ]
      )
      |> Repo.update_all([])

    List.first(counts, 0)
  end

  defp clear_otp_attempts(identity_id) do
    User
    |> where([u], u.identity_id == ^identity_id)
    |> Repo.update_all(set: [otp_attempts: 0, otp_attempts_since: nil])
  end

  defp get_user(identity_id) do
    User
    |> where([u], u.identity_id == ^identity_id)
    |> Repo.one()
  end

  defp decode_otp_secret(%User{otp_secret: nil}), do: {:error, :no_secret}

  defp decode_otp_secret(%User{otp_secret: encoded}) do
    case Base.decode32(encoded, padding: false) do
      {:ok, secret} -> {:ok, secret}
      :error -> {:error, :invalid_secret}
    end
  end

  # --- Suggested Users ---

  def suggested_users(viewer_id, opts \\ []) do
    limit = Keyword.get(opts, :limit, 10)

    Identity
    |> where([i], i.is_suggested == true)
    |> where([i], is_nil(i.deleted_at) and i.is_suspended == false)
    |> where([i], i.id != ^viewer_id)
    |> order_by([i], desc: i.inserted_at)
    |> limit(^limit)
    |> Repo.all()
  end

  @doc """
  Trending accounts for Explore — top-level personal profiles ranked by a blend
  of recent post engagement (reactions + boosts + replies over the last week)
  and follower count, newest breaking ties. Distinct from `suggested_users/2`
  (which is an admin-curated list), this is computed from real activity.

  The list is shown to everyone, so it only ever counts **public** post
  engagement and excludes suspended and silenced accounts — silencing exists
  to cut public reach, and topping Explore is the opposite of that.

  The ranking adds up every follow and a week of posts, so it is kept for 5
  minutes. Who may be listed is checked each time.
  """
  def list_trending_accounts(opts \\ []) do
    viewer_id = Keyword.get(opts, :viewer_id)
    include_locked = not is_nil(viewer_id)
    any_instance = not Keyword.get(opts, :local_only, false)
    rank = fn -> rank_trending_accounts(listable_accounts(include_locked, any_instance), opts) end

    ids =
      if Application.get_env(:hybridsocial, :cache_trending_accounts, true),
        do:
          Hybridsocial.Cache.fetch(
            "trending:accounts:#{include_locked}:#{any_instance}",
            300,
            rank
          ),
        else: rank.()

    accounts =
      listable_accounts(include_locked, any_instance)
      |> where([i], i.id in ^ids)
      |> Repo.all()
      |> Map.new(&{&1.id, &1})

    hidden = Hybridsocial.Social.QuoteVisibility.hidden_by_viewer(ids, viewer_id)

    for id <- ids, account = accounts[id], not MapSet.member?(hidden, id), do: account
  end

  defp listable_accounts(include_locked, any_instance) do
    from(i in Identity,
      where:
        i.type == "user" and is_nil(i.parent_identity_id) and is_nil(i.deleted_at) and
          i.discoverable == true and
          i.id not in subquery(Hybridsocial.Feeds.Visibility.publicly_hidden_author_ids()) and
          (^include_locked or i.is_locked == false) and
          (^any_instance or i.is_local == true)
    )
  end

  defp rank_trending_accounts(listable, opts) do
    limit = Keyword.get(opts, :limit, 20)
    window_hours = Keyword.get(opts, :window_hours, 24 * 7)
    cutoff = DateTime.add(DateTime.utc_now(), -window_hours * 3600, :second)

    engagement =
      from(p in Hybridsocial.Social.Post,
        # Public posts only. Without this, engagement on a followers-only,
        # group, list, or direct post feeds a ranking shown to everyone —
        # activity inside a private group could put its author at the top of
        # Explore. Mirrors `Feeds.Algorithms.Trending`, which scores only
        # `visibility == "public"` posts. Admin-hidden posts don't count either.
        where:
          is_nil(p.deleted_at) and is_nil(p.hidden_at) and p.inserted_at >= ^cutoff and
            p.visibility == "public",
        group_by: p.identity_id,
        select: %{
          identity_id: p.identity_id,
          score: fragment("SUM(? + ? * 2 + ?)", p.reaction_count, p.boost_count, p.reply_count)
        }
      )

    followers =
      from(f in Hybridsocial.Social.Follow,
        where: f.status == :accepted,
        group_by: f.followee_id,
        select: %{identity_id: f.followee_id, n: count(f.id)}
      )

    from(i in listable,
      left_join: e in subquery(engagement),
      on: e.identity_id == i.id,
      left_join: fo in subquery(followers),
      on: fo.identity_id == i.id,
      order_by: [
        desc: coalesce(e.score, 0) + coalesce(fo.n, 0),
        desc: i.inserted_at
      ],
      limit: ^limit,
      select: i.id
    )
    |> Repo.all()
  end

  # --- Account Approval ---

  def pending_accounts do
    User
    |> where([u], not is_nil(u.confirmed_at) and is_nil(u.approved_at))
    |> join(:inner, [u], i in Identity, on: i.id == u.identity_id)
    |> select([u, i], %{user: u, identity: i})
    |> order_by([u], asc: u.confirmed_at)
    |> Repo.all()
  end

  def approve_account(identity_id) do
    case Repo.get_by(User, identity_id: identity_id) do
      nil ->
        {:error, :not_found}

      user ->
        user
        |> Ecto.Changeset.change(
          approved_at: DateTime.utc_now() |> DateTime.truncate(:microsecond)
        )
        |> Repo.update()
    end
  end

  def reject_account(identity_id) do
    # Soft-delete the identity
    case get_identity(identity_id) do
      nil -> {:error, :not_found}
      identity -> soft_delete_identity(identity)
    end
  end

  # --- Public user access ---

  @doc "Gets the User record for an identity_id."
  def get_user_by_identity(identity_id) do
    User
    |> where([u], u.identity_id == ^identity_id)
    |> Repo.one()
  end

  # --- Admin force password reset ---

  @doc "Admin-only: sets a new password on the user, bypassing old password check."
  def admin_force_password(identity_id, new_password) do
    case Repo.get_by(User, identity_id: identity_id) do
      nil ->
        {:error, :not_found}

      user ->
        result =
          user
          |> User.password_changeset(%{
            "password" => new_password,
            "password_confirmation" => new_password
          })
          |> Repo.update()

        case result do
          {:ok, _} ->
            revoke_all_tokens(identity_id)
            result

          error ->
            error
        end
    end
  end

  # --- Admin change email ---

  @doc "Admin-only: changes a user's email, bypassing password verification."
  def admin_change_email(identity_id, new_email) do
    case Repo.get_by(User, identity_id: identity_id) do
      nil ->
        {:error, :not_found}

      user ->
        user
        |> User.email_changeset(new_email)
        |> Repo.update()
    end
  end

  # --- Change Email ---

  @doc """
  Starts an email change. Nothing changes yet: the new address is stored as
  pending and must be confirmed through a link sent to it
  (`confirm_email_change/1`); the current address gets a heads-up, so an
  unexpected request is noticed. Requires the account password.
  """
  def request_email_change(identity_id, new_email, password) do
    with %User{} = user <- Repo.get_by(User, identity_id: identity_id) || {:error, :not_found},
         true <- Bcrypt.verify_pass(password, user.password_hash) || {:error, :invalid_password},
         changeset = User.pending_email_changeset(user, new_email),
         true <- changeset.valid? || {:error, changeset},
         pending = Ecto.Changeset.get_field(changeset, :pending_email),
         :ok <- ensure_email_available(user, pending) do
      token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

      {:ok, user} =
        changeset
        |> Ecto.Changeset.change(%{
          pending_email_token: User.hash_token(token),
          pending_email_sent_at: DateTime.utc_now()
        })
        |> Repo.update()

      deliver_quietly(fn -> Hybridsocial.Emails.email_change_confirmation_email(user, token) end)
      deliver_quietly(fn -> Hybridsocial.Emails.email_change_notice_email(user) end)
      {:ok, user}
    end
  end

  @doc "Applies a pending email change from its emailed token."
  def confirm_email_change(token) when is_binary(token) and token != "" do
    hashed = User.hash_token(token)

    with %User{} = user <-
           Repo.one(from u in User, where: u.pending_email_token == ^hashed) ||
             {:error, :invalid_token},
         :ok <- check_email_change_fresh(user),
         :ok <- ensure_email_available(user, user.pending_email) do
      user
      |> User.email_changeset(user.pending_email)
      |> Ecto.Changeset.put_change(:pending_email, nil)
      |> Ecto.Changeset.put_change(:pending_email_token, nil)
      |> Ecto.Changeset.put_change(:pending_email_sent_at, nil)
      |> Repo.update()
    end
  end

  def confirm_email_change(_), do: {:error, :invalid_token}

  @doc "Drops a requested email change that hasn't been confirmed."
  def cancel_email_change(identity_id) do
    case Repo.get_by(User, identity_id: identity_id) do
      nil ->
        {:error, :not_found}

      user ->
        user
        |> Ecto.Changeset.change(
          pending_email: nil,
          pending_email_token: nil,
          pending_email_sent_at: nil
        )
        |> Repo.update()
    end
  end

  defp ensure_email_available(user, email) do
    cond do
      Hybridsocial.Crypto.blind_index(email, "user.email") == user.email_hash ->
        {:error, :same_email}

      get_user_by_email(email) ->
        {:error, :email_taken}

      true ->
        :ok
    end
  end

  @doc "How long an email-change link stays valid (admin setting)."
  def email_change_ttl_seconds do
    case Hybridsocial.Config.get("email_change_ttl_seconds", 86_400) do
      n when is_integer(n) and n > 0 -> n
      _ -> 86_400
    end
  end

  defp check_email_change_fresh(%User{pending_email_sent_at: sent_at}) do
    if sent_at && DateTime.diff(DateTime.utc_now(), sent_at) <= email_change_ttl_seconds(),
      do: :ok,
      else: {:error, :token_expired}
  end

  # A mail outage must not fail the request: the pending change is saved and
  # the user can ask again.
  defp deliver_quietly(build) do
    build.() |> Hybridsocial.Mailer.deliver()
  rescue
    e -> Logger.warning("email change: delivery failed: #{Exception.message(e)}")
  end

  # --- Account Migration ---

  def migrate_account(identity_id, target_acct, password) do
    with user when not is_nil(user) <- Repo.get_by(User, identity_id: identity_id),
         true <- Bcrypt.verify_pass(password, user.password_hash),
         identity when not is_nil(identity) <- get_identity(identity_id) do
      identity
      |> Ecto.Changeset.change(moved_to: target_acct)
      |> Repo.update()
    else
      nil -> {:error, :not_found}
      false -> {:error, :invalid_password}
    end
  end

  # --- Account Aliases ---

  def add_alias(identity, alias_uri) do
    current = identity.also_known_as || []

    if alias_uri in current do
      {:ok, identity}
    else
      identity
      |> Ecto.Changeset.change(also_known_as: current ++ [alias_uri])
      |> Repo.update()
    end
  end

  def remove_alias(identity, alias_uri) do
    current = identity.also_known_as || []

    identity
    |> Ecto.Changeset.change(also_known_as: Enum.reject(current, &(&1 == alias_uri)))
    |> Repo.update()
  end

  # ---------------------------------------------------------------------------
  # Account recovery codes
  # ---------------------------------------------------------------------------

  alias Hybridsocial.Accounts.RecoveryCode

  @recovery_cooldown_seconds 24 * 3600

  @doc """
  Generate a new recovery code for the given identity. Requires the
  current password so an attacker with only a stolen session token
  can't lock out the real user. Returns `{:ok, plaintext_code, identity}`
  on success — the plaintext is shown to the user once and never
  persisted. Any previous code is invalidated.
  """
  def generate_recovery_code(identity_id, password)
      when is_binary(identity_id) and is_binary(password) do
    user = Repo.get_by(User, identity_id: identity_id)

    cond do
      is_nil(user) ->
        Bcrypt.no_user_verify()
        {:error, :not_found}

      not Bcrypt.verify_pass(password, user.password_hash) ->
        {:error, :invalid_password}

      user.otp_enabled != true ->
        {:error, :two_factor_required}

      true ->
        do_generate_recovery_code(identity_id)
    end
  end

  defp do_generate_recovery_code(identity_id) do
    case get_identity(identity_id) do
      nil ->
        {:error, :not_found}

      identity ->
        code = RecoveryCode.generate()
        hash = RecoveryCode.hash(code)
        now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

        case identity
             |> Ecto.Changeset.change(%{
               recovery_code_hash: hash,
               recovery_code_generated_at: now,
               recovery_code_last_used_at: nil
             })
             |> Repo.update() do
          {:ok, updated} -> {:ok, code, updated}
          other -> other
        end
    end
  end

  @doc """
  Clear the recovery code without replacing it. Requires current password.
  """
  def clear_recovery_code(identity_id, password) when is_binary(password) do
    with user when not is_nil(user) <- Repo.get_by(User, identity_id: identity_id),
         true <- Bcrypt.verify_pass(password, user.password_hash),
         identity when not is_nil(identity) <- get_identity(identity_id) do
      identity
      |> Ecto.Changeset.change(%{
        recovery_code_hash: nil,
        recovery_code_generated_at: nil,
        recovery_code_last_used_at: nil
      })
      |> Repo.update()
    else
      nil -> {:error, :not_found}
      false -> {:error, :invalid_password}
    end
  end

  @doc """
  Step 1 of account recovery: validate matching factors + anti-abuse.

  Matching factors (ALL must match): handle, recovery code, current
  TOTP code, current email. Also runs PoW and CAPTCHA gates when
  enabled in instance config.

  Returns `{:ok, identity}` when everything matches. The caller
  should then issue a short-lived signed token that allows step 2.

  Returns:
    * `{:error, :pow_required}` — PoW missing or invalid
    * `{:error, :captcha_failed}` / `{:error, :captcha_service_unavailable}` /
      `{:error, :captcha_parse_error}` / `{:error, :missing_token}` — captcha
    * `{:error, :invalid_credentials}` — any of the four factors didn't match
  """
  def validate_recovery_factors(params) when is_map(params) do
    handle = Map.get(params, "handle") || Map.get(params, :handle)
    code = Map.get(params, "recovery_code") || Map.get(params, :recovery_code)
    otp = Map.get(params, "otp_code") || Map.get(params, :otp_code)
    current_email = Map.get(params, "current_email") || Map.get(params, :current_email)

    required = [handle, code, otp, current_email]

    with false <- Enum.any?(required, &(not is_binary(&1))),
         :ok <- check_pow(params),
         :ok <- check_captcha(params),
         {:ok, identity} <- match_recovery_factors(handle, code, otp, current_email) do
      {:ok, identity}
    else
      true -> {:error, :invalid_credentials}
      {:error, _} = err -> err
    end
  end

  defp match_recovery_factors(handle, code, otp, current_email) do
    identity = get_identity_by_handle(handle)
    user = identity && Repo.get_by(User, identity_id: identity.id)

    code_ok? =
      case identity do
        %Identity{recovery_code_hash: hash} when is_binary(hash) ->
          RecoveryCode.verify(code, hash)

        _ ->
          RecoveryCode.verify(code, nil)
          false
      end

    otp_ok? =
      case user do
        %User{otp_enabled: true, otp_secret: encoded} when is_binary(encoded) ->
          case Base.decode32(encoded, padding: false) do
            {:ok, secret} -> Hybridsocial.Auth.TOTP.valid_code?(secret, otp)
            :error -> false
          end

        _ ->
          false
      end

    email_ok? =
      case user do
        %User{email: stored} when is_binary(stored) ->
          String.downcase(String.trim(current_email)) == String.downcase(stored)

        _ ->
          false
      end

    cond do
      not code_ok? -> {:error, :invalid_credentials}
      is_nil(user) -> {:error, :invalid_credentials}
      not otp_ok? -> {:error, :invalid_credentials}
      not email_ok? -> {:error, :invalid_credentials}
      true -> {:ok, identity}
    end
  end

  @doc """
  Step 2 of account recovery: apply the reset.

  Requires an identity previously validated via
  `validate_recovery_factors/1`. Resets password AND email, marks the
  account confirmed, revokes all sessions, stamps `recovered_at`
  (gates sensitive actions for 24h), auto-rotates the recovery code,
  and returns `{:ok, new_code, identity}`.

  Returns `{:error, :not_found}` if the identity or its user row no
  longer exists. Returns `{:error, :invalid_input, changeset}` when
  the new email/password fails validation.
  """
  def complete_recovery(identity_id, new_email, new_pw, new_pw_conf)
      when is_binary(identity_id) and is_binary(new_email) and is_binary(new_pw) and
             is_binary(new_pw_conf) do
    with identity when not is_nil(identity) <- get_identity(identity_id),
         user when not is_nil(user) <- Repo.get_by(User, identity_id: identity_id) do
      finalize_recovery(identity, user, new_email, new_pw, new_pw_conf)
    else
      nil -> {:error, :not_found}
    end
  end

  defp finalize_recovery(identity, user, new_email, new_pw, new_pw_conf) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    new_code = RecoveryCode.generate()
    new_hash = RecoveryCode.hash(new_code)

    Repo.transaction(fn ->
      # 1. Reset password, email, and mark account confirmed.
      case user
           |> User.password_changeset(%{
             "password" => new_pw,
             "password_confirmation" => new_pw_conf
           })
           |> User.email_changeset(new_email)
           |> Ecto.Changeset.put_change(:confirmed_at, now)
           |> Ecto.Changeset.put_change(:reset_token, nil)
           |> Ecto.Changeset.put_change(:reset_token_at, nil)
           |> Repo.update() do
        {:ok, _user} -> :ok
        {:error, cs} -> Repo.rollback({:invalid_input, cs})
      end

      # 2. Rotate recovery code + stamp recovered_at.
      identity
      |> Ecto.Changeset.change(%{
        recovery_code_hash: new_hash,
        recovery_code_generated_at: now,
        recovery_code_last_used_at: now,
        recovered_at: now
      })
      |> Repo.update!()

      # 3. Revoke every existing session.
      revoke_all_tokens(identity.id)

      new_code
    end)
    |> case do
      {:ok, code} -> {:ok, code, Repo.get!(Identity, identity.id)}
      {:error, {:invalid_input, cs}} -> {:error, :invalid_input, cs}
      error -> error
    end
  end

  @doc """
  True when the identity is within the 24h post-recovery cooldown.
  Controllers gating sensitive actions (email change, profile changes,
  posts, DMs in strict mode) should call this and refuse if true.
  """
  def in_recovery_cooldown?(%Identity{recovered_at: nil}), do: false

  def in_recovery_cooldown?(%Identity{recovered_at: recovered_at}) do
    DateTime.diff(DateTime.utc_now(), recovered_at, :second) < @recovery_cooldown_seconds
  end

  def in_recovery_cooldown?(_), do: false
end
