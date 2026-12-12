defmodule Hybridsocial.Repo.Migrations.IndexPostHashtagsOnHashtagId do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create_if_not_exists index(:post_hashtags, [:hashtag_id], concurrently: true)
  end
end
