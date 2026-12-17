defmodule Hybridsocial.Media.Filters.Dedupe do
  @moduledoc """
  Renames uploaded files to their content hash for deduplication.

  Files with identical content will map to the same storage path,
  preventing duplicate storage.
  """

  alias Hybridsocial.Media.Hash

  @doc "Rename the file to its SHA-256 content hash."
  def filter(%{path: path, filename: filename} = file_info) do
    with {:ok, hash} <- Hash.compute_hash(path) do
      {:ok, %{file_info | filename: hash <> Path.extname(filename)}}
    end
  end

  def filter(file_info), do: {:ok, file_info}
end
