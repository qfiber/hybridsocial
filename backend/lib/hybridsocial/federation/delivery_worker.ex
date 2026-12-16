defmodule Hybridsocial.Federation.DeliveryWorker do
  @moduledoc """
  Sends the activities queued in `federation_deliveries`, at most 20 at once on
  this node, however many servers a post goes to: every delivery uses the
  database, whose connections it shares with visitors.
  """

  alias Hybridsocial.Federation.{Publisher, QueueWorker}

  def child_spec(_opts) do
    Supervisor.child_spec(
      {QueueWorker,
       name: __MODULE__,
       max: 20,
       claim: &Publisher.claim_pending/1,
       process: &Publisher.process_delivery/1,
       sweep: &Publisher.retry_failed_deliveries/0},
      id: __MODULE__
    )
  end

  @doc "Tells the worker that there are new deliveries in the table."
  def wake, do: QueueWorker.wake(__MODULE__)
end
