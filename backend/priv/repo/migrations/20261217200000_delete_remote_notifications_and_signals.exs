defmodule Hybridsocial.Repo.Migrations.DeleteRemoteNotificationsAndSignals do
  use Ecto.Migration

  # Accounts on other servers can't read notifications or a For You feed here.
  # Neither is made for them any more.
  def up do
    for {table, owner} <- [notifications: "recipient_id", user_interaction_signals: "identity_id"] do
      execute("""
      DELETE FROM #{table} t USING identities i
      WHERE i.id = t.#{owner} AND i.is_local = false
      """)
    end
  end

  def down, do: :ok
end
