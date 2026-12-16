defmodule Hybridsocial.Repo.Migrations.AddTimelineAndSearchIndexes do
  use Ecto.Migration

  # Built while the server goes on writing.
  @disable_ddl_transaction true
  @disable_migration_lock true

  @listed "visibility = 'public' AND deleted_at IS NULL AND hidden_at IS NULL AND " <>
            "published_at IS NOT NULL AND parent_id IS NULL AND parent_ap_id IS NULL"

  # Each covered by a longer index that starts with the same column.
  @covered [{:posts, :identity_id}, {:posts, :parent_id}, {:notifications, :recipient_id}]

  def up do
    execute "CREATE EXTENSION IF NOT EXISTS pg_trgm"

    # The expressions and conditions have to stay those of the queries in
    # `Hybridsocial.Feeds`, or PostgreSQL won't use these.
    build(
      "posts_home_index",
      "posts (inserted_at DESC, id DESC) WHERE deleted_at IS NULL AND " <>
        "published_at IS NOT NULL AND parent_id IS NULL"
    )

    build(
      "posts_public_timeline_index",
      "posts ((COALESCE(last_activity_at, COALESCE(published_at, inserted_at))) DESC, " <>
        "id DESC) WHERE #{@listed}"
    )

    build(
      "posts_global_timeline_index",
      "posts ((COALESCE(published_at, inserted_at)) DESC, id DESC) WHERE #{@listed}"
    )

    build("posts_identity_id_published_at_id_index", "posts (identity_id, published_at, id)")

    build(
      "posts_group_timeline_index",
      "posts (group_id, is_pinned DESC, inserted_at DESC) WHERE group_id IS NOT NULL"
    )

    build(
      "posts_page_id_published_at_index",
      "posts (page_id, published_at) WHERE page_id IS NOT NULL"
    )

    build(
      "posts_content_trgm_index",
      "posts USING gin (content gin_trgm_ops) WHERE deleted_at IS NULL"
    )

    build(
      "media_video_post_id_index",
      "media (post_id) WHERE deleted_at IS NULL AND content_type LIKE 'video/%'"
    )

    build("reactions_identity_id_inserted_at_index", "reactions (identity_id, inserted_at)")

    build(
      "notifications_recipient_id_inserted_at_id_index",
      "notifications (recipient_id, inserted_at, id)"
    )

    for {table, column} <- @covered do
      execute "DROP INDEX CONCURRENTLY IF EXISTS #{table}_#{column}_index"
    end
  end

  def down do
    for {table, column} <- @covered do
      build("#{table}_#{column}_index", "#{table} (#{column})")
    end

    for name <- ~w(posts_home_index posts_public_timeline_index posts_global_timeline_index
                   posts_identity_id_published_at_id_index posts_group_timeline_index
                   posts_page_id_published_at_index posts_content_trgm_index
                   media_video_post_id_index
                   reactions_identity_id_inserted_at_index
                   notifications_recipient_id_inserted_at_id_index) do
      execute "DROP INDEX CONCURRENTLY IF EXISTS #{name}"
    end
  end

  # An interrupted build leaves an unusable index behind, so start over.
  defp build(name, definition) do
    execute "DROP INDEX CONCURRENTLY IF EXISTS #{name}"
    execute "CREATE INDEX CONCURRENTLY #{name} ON #{definition}"
  end
end
