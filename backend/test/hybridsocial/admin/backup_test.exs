defmodule Hybridsocial.Admin.BackupTest do
  use Hybridsocial.DataCase

  alias Hybridsocial.Admin.Backup
  alias Hybridsocial.Admin.BackupJob

  describe "create_backup/3" do
    test "creates a backup job record" do
      admin = create_admin("backupadmin", "backupadmin@test.com")

      {:ok, backup_job} = Backup.create_backup(admin.id, "my-secret-passphrase", "full")

      assert backup_job.type == "full"
      assert backup_job.status == "pending"
      assert backup_job.initiated_by == admin.id
    end

    test "creates a settings_only backup" do
      admin = create_admin("backupadmin2", "backupadmin2@test.com")

      {:ok, backup_job} = Backup.create_backup(admin.id, "passphrase", "settings_only")

      assert backup_job.type == "settings_only"
    end
  end

  describe "list_backups/0" do
    test "lists all backup jobs" do
      admin = create_admin("listadmin", "listadmin@test.com")

      {:ok, _job1} = Backup.create_backup(admin.id, "pass1", "full")
      {:ok, _job2} = Backup.create_backup(admin.id, "pass2", "settings_only")

      backups = Backup.list_backups()
      assert length(backups) == 2
    end

    test "returns empty list when no backups exist" do
      assert Backup.list_backups() == []
    end
  end

  describe "get_backup/1" do
    test "returns a backup job by id" do
      admin = create_admin("getadmin", "getadmin@test.com")

      {:ok, backup_job} = Backup.create_backup(admin.id, "passphrase", "full")

      found = Backup.get_backup(backup_job.id)
      assert found.id == backup_job.id
      assert found.type == "full"
    end

    test "returns nil for non-existent id" do
      assert Backup.get_backup(Ecto.UUID.generate()) == nil
    end
  end

  describe "encryption" do
    test "a backup file decrypts with its passphrase only" do
      admin = create_admin("cryptadmin", "cryptadmin@test.com")
      {:ok, job} = Backup.create_backup(admin.id, "right", "full")
      {:ok, file, _name} = Backup.read_backup_file(job.id)

      assert {:ok, "-- test backup data"} = Backup.decrypt_backup(file, "right")
      assert {:error, :decryption_failed} = Backup.decrypt_backup(file, "wrong")
      refute Backup.get_backup(job.id).encryption_key_hash
    end

    test "the key depends on the file's salt" do
      assert Backup.derive_key("same", "salt-1") != Backup.derive_key("same", "salt-2")
    end

    # How files were written before each had its own salt.
    test "older backup files still decrypt" do
      first = :crypto.hash(:sha256, "old" <> "hybridsocial_backup_salt")
      key = Enum.reduce(1..100_000, first, fn _, acc -> :crypto.hash(:sha256, acc <> "old") end)
      iv = :crypto.strong_rand_bytes(12)
      data = :zlib.compress("old dump")
      {text, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, data, <<>>, 16, true)

      assert {:ok, "old dump"} = Backup.decrypt_backup(iv <> tag <> text, "old")
    end
  end

  describe "BackupJob changeset" do
    test "validates type inclusion" do
      changeset = BackupJob.changeset(%BackupJob{}, %{type: "invalid", status: "pending"})
      assert {:type, {"is invalid", _}} = List.first(changeset.errors)
    end

    test "validates status inclusion" do
      changeset = BackupJob.changeset(%BackupJob{}, %{type: "full", status: "invalid"})
      assert {:status, {"is invalid", _}} = List.first(changeset.errors)
    end

    test "accepts valid attributes" do
      changeset = BackupJob.changeset(%BackupJob{}, %{type: "full", status: "pending"})
      assert changeset.valid?
    end
  end
end
