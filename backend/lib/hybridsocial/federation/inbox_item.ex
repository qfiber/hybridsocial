defmodule Hybridsocial.Federation.InboxItem do
  @moduledoc "An activity that arrived and waits in `Federation.InboxQueue`."
  use Ecto.Schema

  schema "federation_inbox" do
    field :body, :string
    # The key that signed it. nil only where signature checks are off.
    field :key_id, :string
    field :sender, :string
    field :attempts, :integer, default: 0
    field :running, :boolean, default: false
    field :run_at, :utc_datetime_usec
  end
end
