defmodule Hybridsocial.Repo.Migrations.TrimReactionSets do
  use Ecto.Migration

  # Basic: 👍 ❤️ 😡 😢 😂. Premium: 😝 💔 🤔 🤮 🤦. Reactions already left with a
  # removed emoji become 👍. Premium rows an admin has customised are kept.
  def up do
    execute("""
    INSERT INTO premium_reaction_emojis
      (id, shortcode, character, position, enabled, inserted_at, updated_at)
    SELECT gen_random_uuid(), 'tongue', '😝', position, enabled,
           now() AT TIME ZONE 'utc', now() AT TIME ZONE 'utc'
      FROM premium_reaction_emojis
     WHERE shortcode = 'pray' AND character = '🤲'
    ON CONFLICT (shortcode) DO NOTHING
    """)

    execute("""
    DELETE FROM premium_reaction_emojis
     WHERE (shortcode, character) IN (('pray', '🤲'), ('fire', '🔥'), ('cool', '😎'))
    """)

    for {table, column} <- [{"reactions", "type"}, {"message_reactions", "emoji"}] do
      execute("""
      UPDATE #{table} SET #{column} = 'like'
       WHERE #{column} IN ('care', 'wow', 'pray', 'fire', 'cool')
         AND #{column} NOT IN (SELECT shortcode FROM premium_reaction_emojis)
      """)
    end
  end

  # The original reactions are not recorded, so there is nothing to restore.
  def down, do: :ok
end
