defmodule Hybridsocial.DataCase do
  @moduledoc """
  This module defines the setup for tests requiring
  access to the application's data layer.

  You may define functions here to be used as helpers in
  your tests.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use Hybridsocial.DataCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      alias Hybridsocial.Repo

      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import Hybridsocial.DataCase

      # Shared account factories (create_user/create_admin/…). Tests must
      # use these rather than rolling their own — see the module doc.
      import Hybridsocial.AccountsFixtures
    end
  end

  setup tags do
    Hybridsocial.DataCase.setup_sandbox(tags)
    :ok
  end

  @doc """
  Sets up the sandbox based on the test tags.
  """
  def setup_sandbox(tags) do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Hybridsocial.Repo, shared: not tags[:async])
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
  end

  @doc "How many queries `fun` makes from this process."
  def count_queries(fun) do
    counter = :counters.new(1, [])
    test = self()
    handler = fn _, _, _, _ -> if self() == test, do: :counters.add(counter, 1, 1) end

    :telemetry.attach(counter, [:hybridsocial, :repo, :query], handler, nil)
    fun.()
    :telemetry.detach(counter)
    :counters.get(counter, 1)
  end

  @doc """
  A helper that transforms changeset errors into a map of messages.

      assert {:error, changeset} = Accounts.create_user(%{password: "short"})
      assert "password is too short" in errors_on(changeset).password
      assert %{password: ["password is too short"]} = errors_on(changeset)

  """
  def errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Regex.replace(~r"%{(\w+)}", message, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
