defmodule Hybridsocial.Admin.Announcement do
  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query

  alias Hybridsocial.Repo

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "announcements" do
    field :content, :string
    field :starts_at, :utc_datetime_usec
    field :ends_at, :utc_datetime_usec
    field :published, :boolean, default: true
    field :created_by, Ecto.UUID

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(announcement, attrs) do
    announcement
    |> cast(attrs, [:content, :starts_at, :ends_at, :published, :created_by])
    |> validate_required([:content])
    |> validate_length(:content, min: 1, max: 5000)
  end

  def list_all do
    __MODULE__
    |> order_by([a], desc: a.inserted_at)
    |> Repo.all()
  end

  @doc "Published and within their dates, without what `identity_id` dismissed."
  def list_current(identity_id \\ nil) do
    now = DateTime.utc_now()

    __MODULE__
    |> where([a], a.published == true)
    |> where([a], is_nil(a.starts_at) or a.starts_at <= ^now)
    |> where([a], is_nil(a.ends_at) or a.ends_at >= ^now)
    |> without_dismissed(identity_id)
    |> order_by([a], desc: a.inserted_at)
    |> Repo.all()
  end

  defp without_dismissed(query, nil), do: query

  defp without_dismissed(query, identity_id) do
    dismissed =
      from d in "announcement_dismissals",
        where: d.identity_id == type(^identity_id, :binary_id),
        select: d.announcement_id

    where(query, [a], a.id not in subquery(dismissed))
  end

  @doc "Hides an announcement for one account, on every device."
  def dismiss(id, identity_id) do
    with {:ok, id} <- Ecto.UUID.cast(id), %__MODULE__{} <- Repo.get(__MODULE__, id) do
      row = %{announcement_id: Ecto.UUID.dump!(id), identity_id: Ecto.UUID.dump!(identity_id)}
      Repo.insert_all("announcement_dismissals", [row], on_conflict: :nothing)
      :ok
    else
      _ -> {:error, :not_found}
    end
  end

  def create(attrs) do
    %__MODULE__{}
    |> changeset(attrs)
    |> Repo.insert()
  end

  def update(id, attrs) do
    case Repo.get(__MODULE__, id) do
      nil -> {:error, :not_found}
      ann -> ann |> changeset(attrs) |> Repo.update()
    end
  end

  def delete(id) do
    case Repo.get(__MODULE__, id) do
      nil -> {:error, :not_found}
      ann -> Repo.delete(ann)
    end
  end
end
