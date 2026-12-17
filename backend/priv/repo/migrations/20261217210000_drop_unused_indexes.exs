defmodule Hybridsocial.Repo.Migrations.DropUnusedIndexes do
  use Ecto.Migration

  # Done while the server goes on writing.
  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    # The local feed sorts by an expression, which has its own index.
    execute ~s(DROP INDEX CONCURRENTLY IF EXISTS "posts_last_activity_at_DESC_index")
    # The global feed sorts by `published_at` alone.
    execute "DROP INDEX CONCURRENTLY IF EXISTS posts_global_timeline_index"
    # Covered by the index on (status, last_attempt_at, duration_ms).
    execute "DROP INDEX CONCURRENTLY IF EXISTS federation_deliveries_status_last_attempt_at_index"
  end

  def down do
    create index(:posts, ["last_activity_at DESC"], concurrently: true)

    execute """
    CREATE INDEX CONCURRENTLY posts_global_timeline_index
    ON posts ((COALESCE(published_at, inserted_at)) DESC, id DESC)
    WHERE visibility = 'public' AND deleted_at IS NULL AND hidden_at IS NULL AND
      published_at IS NOT NULL AND parent_id IS NULL AND parent_ap_id IS NULL
    """

    create index(:federation_deliveries, [:status, :last_attempt_at], concurrently: true)
  end
end
