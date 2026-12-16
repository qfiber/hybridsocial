defmodule Hybridsocial.Repo.Migrations.ScrubStoredPostHtml do
  use Ecto.Migration

  # Row by row, so each change commits on its own instead of locking the posts.
  @disable_ddl_transaction true
  @disable_migration_lock true

  def up, do: Hybridsocial.Federation.RemoteMediaBackfill.scrub_stored_html()

  def down, do: :ok
end
