defmodule Hybridsocial.Federation.BurstTest do
  # async: false, as the work runs in other processes, on the test's connection.
  use Hybridsocial.DataCase, async: false

  alias Hybridsocial.Accounts.Identity
  alias Hybridsocial.Federation.{Delivery, Inbox}
  alias Hybridsocial.Social.Post

  # An IP literal, so that no test needs DNS.
  @origin "https://203.0.113.10"
  @public "https://www.w3.org/ns/activitystreams#Public"

  setup {Req.Test, :set_req_test_to_shared}

  setup do
    Application.put_env(:hybridsocial, :object_resolver_req_options, plug: {Req.Test, __MODULE__})
    on_exit(fn -> Application.delete_env(:hybridsocial, :object_resolver_req_options) end)

    remote =
      Repo.insert!(%Identity{
        type: "user",
        handle: "burst_remote",
        display_name: "Remote",
        is_local: false,
        ap_actor_url: @origin <> "/u/a",
        inbox_url: @origin <> "/u/a/inbox"
      })

    %{remote: remote}
  end

  defp note(name, extra \\ %{}) do
    Map.merge(
      %{
        "id" => "#{@origin}/n/#{name}",
        "type" => "Note",
        "content" => "<p>#{name}</p>",
        "attributedTo" => @origin <> "/u/a",
        "published" => "2026-03-22T12:00:00Z",
        "to" => [@public]
      },
      extra
    )
  end

  test "a burst of replies loads every missing parent, a few at a time" do
    {:ok, fetching} = Agent.start_link(fn -> {0, 0, 0} end)

    Req.Test.stub(__MODULE__, fn conn ->
      Agent.update(fetching, fn {now, most, all} -> {now + 1, max(most, now + 1), all + 1} end)
      Process.sleep(20)
      Agent.update(fetching, fn {now, most, all} -> {now - 1, most, all} end)

      # One bad answer must not stop the rest.
      if conn.request_path == "/n/parent1", do: raise("broken server")

      conn
      |> Plug.Conn.put_resp_content_type("application/activity+json")
      |> Plug.Conn.send_resp(200, Jason.encode!(note(Path.basename(conn.request_path))))
    end)

    # Two replies to each parent.
    for n <- 1..20, reply <- ["a", "b"] do
      object = note("reply#{n}#{reply}", %{"inReplyTo" => "#{@origin}/n/parent#{n}"})

      assert {:ok, %Post{parent_id: nil}} =
               Inbox.process(%{
                 "id" => object["id"] <> "/create",
                 "type" => "Create",
                 "actor" => @origin <> "/u/a",
                 "object" => object
               })
    end

    linked =
      from p in Post, where: not is_nil(p.parent_id) and like(p.ap_id, ^"#{@origin}/n/reply%")

    assert wait_until(fn -> Repo.aggregate(linked, :count) == 38 end)

    {_now, most, all} = Agent.get(fetching, & &1)
    assert most in 2..4
    # Once each, and twice for the broken one.
    assert all == 21

    assert Repo.aggregate(from(p in Post, where: like(p.ap_id, ^"#{@origin}/n/parent%")), :count) ==
             19
  end

  test "the answer to a follow goes through the delivery queue", %{remote: remote} do
    local =
      %Identity{}
      |> Identity.create_changeset(%{"type" => "user", "handle" => "burst_local"})
      |> Repo.insert!()

    follow = %{
      "id" => @origin <> "/follow/1",
      "type" => "Follow",
      "actor" => remote.ap_actor_url,
      "object" => "#{HybridsocialWeb.Endpoint.url()}/actors/#{local.id}"
    }

    assert {:ok, _} = Inbox.process(follow)

    assert [%{status: "pending", activity_type: "Accept"} = delivery] = Repo.all(Delivery)
    assert delivery.target_inbox == remote.inbox_url
    assert delivery.actor_id == local.id
    assert delivery.activity_body["object"] == follow
  end

  defp wait_until(fun, tries \\ 250) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end
end
