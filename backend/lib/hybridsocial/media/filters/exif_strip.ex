defmodule Hybridsocial.Media.Filters.ExifStrip do
  @moduledoc """
  Strips metadata (location, device, author) from uploaded images and MP4/MOV
  videos using exiftool. The upload is refused when stripping fails: publishing
  someone's home address is worse than asking them to try another file.

  The Docker image ships exiftool. On an install without it, files are stored
  as they are and a warning is logged.
  """

  require Logger

  @doc "Strip EXIF data from the file at the given path."
  def filter(%{path: path, content_type: content_type} = file_info) do
    if strippable?(content_type) and exiftool_available?() do
      # Keeps what is needed to show the picture right: which way is up, and
      # its colours. `-m` lets minor format faults pass.
      args = ~w(-m -all= --icc_profile:all -tagsfromfile @ -orientation -overwrite_original)

      case System.cmd("exiftool", args ++ [path], stderr_to_stdout: true) do
        {_output, 0} ->
          {:ok, file_info}

        {output, _code} ->
          Logger.warning("exiftool could not strip metadata: #{output}")
          {:error, :metadata_strip_failed}
      end
    else
      {:ok, file_info}
    end
  end

  def filter(file_info), do: {:ok, file_info}

  # SVG is cleaned by the sanitizer; exiftool can't write it.
  defp strippable?("image/svg" <> _), do: false
  defp strippable?("image/" <> _), do: true
  defp strippable?(type), do: type in ["video/mp4", "video/quicktime"]

  defp exiftool_available? do
    case System.find_executable("exiftool") do
      nil ->
        Logger.warning("exiftool is not installed: photos keep their location data")
        false

      _ ->
        true
    end
  end
end
