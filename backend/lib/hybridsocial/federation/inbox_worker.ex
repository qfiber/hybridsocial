defmodule Hybridsocial.Federation.InboxWorker do
  @moduledoc """
  Processes the activities waiting in `Federation.InboxQueue`, at most 10 at
  once on this node: each may fetch from other servers and uses the database.
  """

  alias Hybridsocial.Federation.{InboxQueue, QueueWorker}

  def child_spec(_opts) do
    Supervisor.child_spec(
      {QueueWorker,
       name: __MODULE__,
       max: 10,
       claim: &InboxQueue.claim/1,
       process: &InboxQueue.process/1,
       sweep: &InboxQueue.sweep/0},
      id: __MODULE__
    )
  end

  @doc "Tells the worker that there may be activities to process."
  def wake, do: QueueWorker.wake(__MODULE__)
end
