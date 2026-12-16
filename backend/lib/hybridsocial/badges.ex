defmodule Hybridsocial.Badges do
  @moduledoc """
  Computes badges for identities based on their roles.

  Instance badges (admin/moderator/owner) respect the user's show_badge preference.
  Group/Page badges (admin/moderator/owner) are always visible within that context.
  """

  import Ecto.Query
  alias Hybridsocial.Repo
  alias Hybridsocial.Auth.RBAC

  @doc """
  Get instance-level badges for an identity.
  Returns a list of badge maps, respecting show_badge preference.
  """
  def instance_badges(identity), do: instance_badges_many([identity])[identity.id]

  @doc "The same for several identities, by their id."
  def instance_badges_many(identities) do
    identities = identities |> Enum.reject(&is_nil/1) |> Enum.uniq_by(& &1.id)
    roles = RBAC.get_roles_many(for i <- identities, i.show_badge != false, do: i.id)
    Map.new(identities, &{&1.id, instance_badges(&1, Map.get(roles, &1.id, []))})
  end

  defp instance_badges(identity, roles) do
    if identity.show_badge == false do
      []
    else
      badges = []

      badges =
        cond do
          "owner" in roles -> [%{type: "owner", label: "Owner"} | badges]
          identity.is_admin -> [%{type: "admin", label: "Admin"} | badges]
          true -> badges
        end

      badges =
        if "moderator" in roles do
          [%{type: "moderator", label: "Mod"} | badges]
        else
          badges
        end

      badges =
        if identity.is_bot do
          [%{type: "bot", label: "Bot"} | badges]
        else
          badges
        end

      # Verification tier badge (L1+)
      badges =
        case identity.verification_tier do
          "verified_starter" -> [%{type: "verified_l1", label: "Verified"} | badges]
          "verified_creator" -> [%{type: "verified_l2", label: "Verified"} | badges]
          "verified_pro" -> [%{type: "verified_l3", label: "Verified Pro"} | badges]
          _ -> badges
        end

      Enum.reverse(badges)
    end
  end

  # Badges of group staff, by {identity_id, group_id}. Can't be hidden.
  defp group_badges([]), do: %{}

  defp group_badges(posts) do
    from(gm in "group_members",
      join: g in "groups",
      on: g.id == gm.group_id,
      where:
        gm.identity_id in type(^Enum.map(posts, & &1.identity_id), {:array, Ecto.UUID}) and
          gm.group_id in type(^Enum.map(posts, & &1.group_id), {:array, Ecto.UUID}) and
          gm.status == "approved" and gm.role in ["owner", "admin", "moderator"],
      select: {type(gm.identity_id, Ecto.UUID), type(gm.group_id, Ecto.UUID), gm.role, g.name}
    )
    |> Repo.all()
    |> Map.new(fn {identity_id, group_id, role, name} ->
      {{identity_id, group_id}, %{type: role, label: "#{role_label(role)} of #{name}"}}
    end)
  end

  # Badges of page staff, by {identity_id, page_id}. Can't be hidden.
  defp page_badges([]), do: %{}

  defp page_badges(posts) do
    # `organizations` uses `identity_id` as its primary key (the row
    # is a 1:1 extension of an identity), so the page's display name
    # lives on the joined identities row, not on `organizations`.
    from(r in "organization_roles",
      join: i in "identities",
      on: i.id == r.organization_id,
      where:
        r.identity_id in type(^Enum.map(posts, & &1.identity_id), {:array, Ecto.UUID}) and
          r.organization_id in type(^Enum.map(posts, & &1.page_id), {:array, Ecto.UUID}) and
          r.role in ["admin", "moderator", "editor"],
      select:
        {type(r.identity_id, Ecto.UUID), type(r.organization_id, Ecto.UUID), r.role,
         i.display_name, i.handle}
    )
    |> Repo.all()
    |> Map.new(fn {identity_id, page_id, role, name, handle} ->
      scope = if name && name != "", do: name, else: handle
      {{identity_id, page_id}, %{type: role, label: "#{role_label(role)} of #{scope}"}}
    end)
  end

  defp role_label("owner"), do: "Owner"
  defp role_label("admin"), do: "Admin"
  defp role_label("moderator"), do: "Mod"
  defp role_label("editor"), do: "Editor"

  @doc """
  All badges to show next to each post's author, by post id: the instance ones,
  and the one for the group or page the post is in.
  """
  def badges_for_posts(posts) do
    instance = posts |> Enum.map(& &1.identity) |> instance_badges_many()
    group = posts |> Enum.filter(& &1.group_id) |> group_badges()
    page = posts |> Enum.filter(&(is_nil(&1.group_id) and &1.page_id)) |> page_badges()

    Map.new(posts, fn post ->
      context =
        if post.group_id,
          do: group[{post.identity_id, post.group_id}],
          else: page[{post.identity_id, post.page_id}]

      {post.id, Map.get(instance, post.identity_id, []) ++ List.wrap(context)}
    end)
  end
end
