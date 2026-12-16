defmodule Hybridsocial.Repo.Migrations.ClearBackupPassphraseHashes do
  use Ecto.Migration

  # An unsalted hash of the passphrase makes it quick to guess. Restoring never
  # needed it: a wrong passphrase already fails to decrypt.
  def up, do: execute("UPDATE backup_jobs SET encryption_key_hash = NULL")
  def down, do: :ok
end
