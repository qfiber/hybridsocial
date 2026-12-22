defmodule Hybridsocial.Social.EveryoneMentionWorker do
  @moduledoc """
  Sends the notifications waiting in `Social.EveryoneMention`, for at most 2
  posts at once on this node. There is nothing to sweep: a row cut off midway
  comes due again by itself.
  """

  alias Hybridsocial.Federation.QueueWorker
  alias Hybridsocial.Social.EveryoneMention

  def child_spec(_opts) do
    Supervisor.child_spec(
      {
        QueueWorker,
        name: __MODULE__,
        max: 2,
        claim: &EveryoneMention.claim/1,
        process: &EveryoneMention.process/1,
        sweep: fn -> :ok end
      },
      id: __MODULE__
    )
  end

  @doc "Tells the worker that there may be posts to notify about."
  def wake, do: QueueWorker.wake(__MODULE__)
end
