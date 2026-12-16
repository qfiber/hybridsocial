defmodule Hybridsocial.Federation.DeliveryWorkerTest do
  # async: false, as the worker and its tasks use the test's connection.
  use Hybridsocial.DataCase, async: false

  alias Hybridsocial.Federation.{Delivery, DeliveryWorker}

  test "the application starts it" do
    source = File.read!("lib/hybridsocial/application.ex")
    assert source =~ ~r/^\s+Hybridsocial\.Federation\.DeliveryWorker,$/m
  end

  test "sends everything queued, more than it runs at once" do
    actor = create_user("sender") |> Ecto.Changeset.change(private_key: nil) |> Repo.update!()

    for n <- 1..45 do
      id = "https://local.test/activities/#{n}"

      Repo.insert!(%Delivery{
        activity_id: id,
        activity_type: "Create",
        activity_body: %{"id" => id, "type" => "Create"},
        actor_id: actor.id,
        target_inbox: "https://peer#{n}.example/inbox",
        status: "pending"
      })
    end

    start_supervised!(DeliveryWorker)
    DeliveryWorker.wake()

    # Without a key nothing leaves the machine: each is tried once and recorded.
    assert wait_until(fn ->
             Repo.all(from d in Delivery, select: {d.status, d.attempts, d.error}, distinct: true) ==
               [{"failed", 1, "missing_private_key"}]
           end)
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end
end
