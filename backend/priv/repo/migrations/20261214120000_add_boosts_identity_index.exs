defmodule Hybridsocial.Repo.Migrations.AddBoostsIdentityIndex do
  use Ecto.Migration

  # Built concurrently so a large `boosts` table stays writable while the
  # index builds; that can't run inside a transaction or under the lock.
  @disable_ddl_transaction true
  @disable_migration_lock true

  # The only index was (post_id, identity_id), which answers "who boosted
  # this post" but not "what did this account boost": the profile's Boosts
  # tab and the boosts half of Home scanned the whole table. This one serves
  # both, newest first, with `id` as the same tie-breaker the queries use.
  def change do
    create_if_not_exists index(:boosts, [:identity_id, :inserted_at, :id], concurrently: true)
  end
end
