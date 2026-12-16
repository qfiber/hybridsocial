defmodule HybridsocialWeb.Api.V1.AnnouncementController do
  use HybridsocialWeb, :controller

  alias Hybridsocial.Admin.Announcement

  @doc "Current announcements, without those the signed-in account dismissed."
  def index(conn, _params) do
    viewer_id = conn.assigns[:current_identity] && conn.assigns.current_identity.id

    json(
      conn,
      for a <- Announcement.list_current(viewer_id) do
        Map.take(a, [:id, :content, :starts_at, :ends_at])
      end
    )
  end

  def dismiss(conn, %{"id" => id}) do
    case Announcement.dismiss(id, conn.assigns.current_identity.id) do
      :ok ->
        json(conn, %{ok: true})

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "announcement.not_found"})
    end
  end
end
