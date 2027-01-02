defmodule Hybridsocial.Accounts.AccountDeletion do
  @moduledoc """
  Admin-initiated account deletion with content cleanup.

  Hard-deletes the account's own content:

    * posts and replies (their attached media rows too)
    * media the account owns, removing the underlying storage blob
      (main file, thumbnail, and every resolution variant)

  Direct messages are deliberately kept, because each conversation also
  belongs to the other participant. Instead we:

    * drop a conversation entirely when every *other* participant is also
      deleted (nobody is left to read it), and
    * otherwise leave the thread in place. The sender/participant renders
      as "Deleted User" for the survivor, because the identity row is
      soft-deleted (see `HybridsocialWeb.Helpers.Account.serialize_summary/1`).

  The identity row itself is soft-deleted (not dropped) so message
  references stay intact and federation IDs remain stable. Sub-identities
  (bots/groups/orgs) are included in the purge and cascade-soft-deleted.

  An account that its owner deletes is hidden at once (`Accounts.soft_delete_identity/1`)
  and erased later by `erase_expired/1`, which also removes the email, sign-ins,
  profile and everything else tied to the person. What stays is the username, so
  that nobody else can take it, and the staff's own records.
  """

  import Ecto.Query
  require Logger

  alias Hybridsocial.Repo
  alias Hybridsocial.Accounts
  alias Hybridsocial.Accounts.Identity
  alias Hybridsocial.Social.Post
  alias Hybridsocial.Media.{MediaFile, MediaVariant, Storage}
  alias Hybridsocial.Messaging.{Conversation, Participant, Message}
  alias Hybridsocial.Search.Indexer

  @doc """
  Purges `identity` (and its sub-identities) and soft-deletes the account.

  Returns `{:ok, summary}` where summary counts what was removed, or
  `{:error, reason}` if the final soft-delete fails.
  """
  def delete_account(%Identity{} = identity) do
    child_ids =
      Repo.all(from(i in Identity, where: i.parent_identity_id == ^identity.id, select: i.id))

    ids = Enum.uniq([identity.id | child_ids])

    summary = purge_content(ids)

    Enum.each(ids, fn id -> Accounts.admin_revoke_all_tokens(id) end)

    case Accounts.soft_delete_identity(identity) do
      {:ok, _} ->
        Enum.each(ids, fn id -> safe(fn -> Indexer.remove_identity(id) end) end)

        Logger.info("[account-deletion] #{inspect(summary)} for #{identity.handle}")
        {:ok, summary}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Rows that belong to the person: {table, columns that name them}. Messages and
  # their threads stay for the other side, and the tables in `kept_tables/0` are
  # the staff's or the bookkeeping's. A test fails when a new table points at
  # identities and is in neither list.
  @personal_rows [
    {"account_deletions", [:identity_id]},
    {"account_notes", [:author_id, :target_id]},
    {"announcement_dismissals", [:identity_id]},
    {"blocks", [:blocker_id, :blocked_id]},
    {"bookmarks", [:identity_id]},
    {"boost_mutes", [:muter_id, :target_id]},
    {"boosts", [:identity_id]},
    {"bot_webhook_deliveries", [:bot_identity_id]},
    {"bots", [:identity_id]},
    {"crypto_addresses", [:identity_id]},
    {"data_exports", [:identity_id]},
    {"dm_preferences", [:identity_id]},
    {"drive_folders", [:identity_id]},
    {"everyone_mentions", [:identity_id]},
    {"excerpts", [:identity_id]},
    {"followed_tags", [:identity_id]},
    {"follows", [:follower_id, :followee_id]},
    {"group_applications", [:identity_id]},
    {"group_invites", [:invited_id, :invited_by]},
    {"group_members", [:identity_id]},
    {"handle_history", [:identity_id]},
    {"idempotency_keys", [:identity_id]},
    {"identity_roles", [:identity_id]},
    {"list_members", [:target_identity_id]},
    {"lists", [:identity_id]},
    {"markers", [:identity_id]},
    {"message_delivery_status", [:recipient_id]},
    {"message_reactions", [:identity_id]},
    {"mutes", [:muter_id, :muted_id]},
    {"notification_preferences", [:identity_id]},
    {"notifications", [:recipient_id, :actor_id]},
    {"oauth_authorization_codes", [:identity_id]},
    {"oauth_tokens", [:identity_id]},
    {"organization_roles", [:identity_id]},
    {"organizations", [:identity_id]},
    {"page_invites", [:invited_id, :invited_by, :page_id]},
    {"poll_votes", [:identity_id]},
    {"post_drafts", [:identity_id]},
    {"post_mentions", [:identity_id]},
    {"post_mutes", [:identity_id]},
    {"post_recipients", [:identity_id]},
    {"push_subscriptions", [:identity_id]},
    {"reactions", [:identity_id]},
    {"stories", [:identity_id]},
    {"story_reactions", [:identity_id]},
    {"story_views", [:viewer_id]},
    {"user_content_filters", [:identity_id]},
    {"user_domain_blocks", [:identity_id]},
    {"user_interaction_signals", [:identity_id, :target_identity_id]},
    {"verification_vouches", [:voucher_id]},
    {"verifications", [:identity_id]},
    {"webauthn_credentials", [:identity_id]},
    # Last: its row marks an account that is still to be erased.
    {"users", [:identity_id]}
  ]

  @kept_tables ~w(
    posts media
    messages conversation_participants conversations
    ads announcements audit_log backup_jobs banned_domains blocked_hashtags content_filters
    custom_badges email_domain_bans identities instance_policies instance_settings invites
    ip_bans media_hash_bans moderation_appeals moderation_notes moderation_queued_items
    moderation_takedowns moderation_webhooks oauth_applications reports site_pages
    donations promotions subscriptions
    groups stream_views
  )

  @doc false
  def personal_tables, do: Enum.map(@personal_rows, &elem(&1, 0))

  @doc "Tables that name an identity and are not cleared by `erase/1` itself. See `@personal_rows`."
  def kept_tables, do: @kept_tables

  @doc "Local accounts deleted more than `days` days ago that are still to be erased, oldest first."
  def expired(days) when is_integer(days) and days > 0 do
    cutoff = DateTime.add(DateTime.utc_now(), -days, :day)

    Repo.all(
      from(i in Identity,
        join: u in assoc(i, :user),
        where: i.is_local and i.deleted_at < ^cutoff,
        order_by: [asc: i.deleted_at]
      )
    )
  end

  @doc "Erases every account in `expired/1`. One that fails is logged and tried again next time."
  def erase_expired(days) do
    Enum.count(expired(days), fn identity ->
      try do
        {:ok, _} = erase(identity)
        true
      rescue
        e ->
          Logger.error("[account-erasure] #{identity.id} failed: #{Exception.message(e)}")
          false
      end
    end)
  end

  @doc """
  Erases a deleted account, and its sub-identities that are deleted too. IRREVERSIBLE.
  Safe to run again after a failure half way.
  """
  def erase(%Identity{deleted_at: %DateTime{}} = identity) do
    children =
      from(i in Identity,
        where: i.parent_identity_id == ^identity.id and not is_nil(i.deleted_at),
        select: i.id
      )

    ids = [identity.id | Repo.all(children)]
    summary = purge_content(ids)

    {:ok, _} =
      Repo.transaction(fn ->
        lower_counts(ids)

        for {table, columns} <- @personal_rows, column <- columns do
          Repo.delete_all(from(r in table, where: field(r, ^column) in ^dump(ids)))
        end

        Repo.update_all(from(v in "stream_views", where: v.identity_id in ^dump(ids)),
          set: [identity_id: nil]
        )

        Repo.update_all(from(i in Identity, where: i.id in ^ids),
          set: [
            display_name: nil,
            bio: nil,
            avatar_url: nil,
            header_url: nil,
            metadata: %{},
            birthday: nil,
            location: nil,
            also_known_as: [],
            moved_to: nil,
            recovery_code_hash: nil
          ]
        )
      end)

    Enum.each(ids, fn id -> safe(fn -> Indexer.remove_identity(id) end) end)
    Logger.info("[account-erasure] #{inspect(summary)} for #{identity.id}")
    {:ok, summary}
  end

  defp dump(ids), do: Enum.map(ids, &Ecto.UUID.dump!/1)

  # These numbers are stored, so they go down with the rows that they count.
  # Poll totals stay: a result shouldn't change after the vote.
  defp lower_counts(ids) do
    # A reaction to one picture of a post isn't in the post's own number.
    for {table, counter, counted} <- [
          {"reactions", "reaction_count", "target_media_id IS NULL"},
          {"boosts", "boost_count", "deleted_at IS NULL"}
        ] do
      Repo.query!(
        """
        UPDATE posts SET #{counter} = GREATEST(#{counter} - gone.n, 0)
        FROM (SELECT post_id, count(*) AS n FROM #{table}
              WHERE identity_id = ANY($1) AND #{counted} GROUP BY post_id) gone
        WHERE posts.id = gone.post_id
        """,
        [dump(ids)]
      )
    end

    Repo.query!(
      """
      UPDATE groups SET member_count = GREATEST(member_count - gone.n, 0)
      FROM (SELECT group_id, count(*) AS n FROM group_members
            WHERE identity_id = ANY($1) AND status = 'approved' GROUP BY group_id) gone
      WHERE groups.id = gone.group_id
      """,
      [dump(ids)]
    )
  end

  # Files from a migrated Mastodon or Pleroma server are in our storage, but only
  # their address is saved. They are named after their content, so one file can have
  # several owners: it stays while somebody else uses it. Only such names count,
  # because anyone can type the address of another file as their picture.
  @migrated_file ~r/\A[0-9a-f]{64}\.[a-z0-9]+\z/

  defp purge_migrated_files(ids) do
    base = Storage.url("")

    pictures =
      Repo.all(from(i in Identity, where: i.id in ^ids, select: [i.avatar_url, i.header_url]))

    media = Repo.all(from(m in MediaFile, where: m.identity_id in ^ids, select: m.remote_url))

    urls =
      for url <- Enum.uniq(List.flatten([pictures, media])),
          is_binary(url) and String.starts_with?(url, base),
          String.replace_prefix(url, base, "") =~ @migrated_file,
          do: url

    used_by_others =
      Repo.all(
        from(i in Identity,
          where: i.id not in ^ids and (i.avatar_url in ^urls or i.header_url in ^urls),
          select: [i.avatar_url, i.header_url]
        )
      ) ++
        Repo.all(
          from(m in MediaFile,
            where: m.identity_id not in ^ids and m.remote_url in ^urls,
            select: [m.remote_url]
          )
        )

    for url <- urls -- List.flatten(used_by_others) do
      url |> String.replace_prefix(base, "") |> delete_blob()
    end
  end

  defp purge_content(ids) do
    post_ids = Repo.all(from(p in Post, where: p.identity_id in ^ids, select: p.id))
    purge_migrated_files(ids)

    %{
      identities: length(ids),
      media_deleted: purge_media(ids, post_ids),
      posts_deleted: purge_posts(post_ids),
      conversations_dropped: purge_dead_conversations(ids)
    }
  end

  # Delete blobs + rows for every media the account owns OR that hangs off
  # one of its posts. Only locally-stored bytes are removed; `remote_url`
  # media points at bytes on a peer instance, so we just drop the row.
  defp purge_media(ids, post_ids) do
    media =
      from(m in MediaFile,
        where: m.identity_id in ^ids or m.post_id in ^post_ids
      )
      |> Repo.all()

    Enum.each(media, fn m ->
      variants = Repo.all(from(v in MediaVariant, where: v.media_id == ^m.id))
      Enum.each(variants, fn v -> if v.storage_path, do: delete_blob(v.storage_path) end)
      Repo.delete_all(from(v in MediaVariant, where: v.media_id == ^m.id))

      if m.storage_path, do: delete_blob(m.storage_path)
      if m.thumbnail_path, do: delete_blob(m.thumbnail_path)

      Repo.delete(m)
    end)

    length(media)
  end

  # Media rows are already gone; post FKs (reactions/boosts/polls/mentions)
  # cascade at the DB level and reply/quote references are SET NULL, so
  # replies BY OTHER users survive with a detached parent.
  defp purge_posts(post_ids) do
    post_ids
    |> Enum.chunk_every(500)
    |> Enum.each(fn chunk ->
      Repo.delete_all(from(p in Post, where: p.id in ^chunk))
      Enum.each(chunk, fn id -> safe(fn -> Indexer.remove_post(id) end) end)
    end)

    length(post_ids)
  end

  # Drop conversations where every remaining participant (other than the
  # accounts being deleted) is already soft-deleted. Otherwise leave the
  # thread — the survivor keeps their copy and sees "Deleted User".
  defp purge_dead_conversations(ids) do
    idset = MapSet.new(ids)

    conv_ids =
      Repo.all(
        from(p in Participant,
          where: p.identity_id in ^ids,
          distinct: true,
          select: p.conversation_id
        )
      )

    Enum.reduce(conv_ids, 0, fn conv_id, acc ->
      others =
        Repo.all(
          from(p in Participant,
            join: i in Identity,
            on: i.id == p.identity_id,
            where: p.conversation_id == ^conv_id and p.identity_id not in ^ids,
            select: {p.identity_id, i.deleted_at}
          )
        )

      all_gone? =
        Enum.all?(others, fn {oid, deleted_at} ->
          not is_nil(deleted_at) or MapSet.member?(idset, oid)
        end)

      if all_gone? do
        Repo.delete_all(from(m in Message, where: m.conversation_id == ^conv_id))
        Repo.delete_all(from(p in Participant, where: p.conversation_id == ^conv_id))
        Repo.delete_all(from(c in Conversation, where: c.id == ^conv_id))
        acc + 1
      else
        acc
      end
    end)
  end

  defp delete_blob(path), do: safe(fn -> Storage.delete(path) end)

  defp safe(fun) do
    fun.()
  rescue
    _ -> :ok
  end
end
