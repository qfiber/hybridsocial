defmodule Hybridsocial.Push.DeliveryWorker do
  @moduledoc """
  Sends the pushes waiting in `Hybridsocial.Push.Delivery`, at most 20 at once on
  this node, however many devices a notification goes to.
  """

  alias Hybridsocial.Federation.QueueWorker
  alias Hybridsocial.Push.Delivery

  def child_spec(_opts) do
    Supervisor.child_spec(
      {
        QueueWorker,
        name: __MODULE__,
        max: 20,
        claim: &Delivery.claim/1,
        process: &Delivery.process/1,
        sweep: &Delivery.sweep/0
      },
      id: __MODULE__
    )
  end

  @doc "Tells the worker that there are new pushes in the table."
  def wake, do: QueueWorker.wake(__MODULE__)
end
