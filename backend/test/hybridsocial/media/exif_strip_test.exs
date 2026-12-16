defmodule Hybridsocial.Media.Filters.ExifStripTest do
  use ExUnit.Case, async: true

  alias Hybridsocial.Media.Filters.ExifStrip

  @moduletag :tmp_dir

  if is_nil(System.find_executable("exiftool")), do: @moduletag(skip: "needs exiftool")

  defp tags(path) do
    {out, 0} = System.cmd("exiftool", ["-s", "-n", "-G1", path])
    out
  end

  for {file, type, location} <- [
        {"red.jpg", "image/jpeg", ["-GPSLatitude=31.95", "-GPSLatitudeRef=N"]},
        {"red.mp4", "video/mp4", ["-Keys:GPSCoordinates=31.95 35.91 0"]}
      ] do
    test "takes the location out of #{file}", %{tmp_dir: dir} do
      path = Path.join(dir, unquote(file))
      File.cp!("test/support/fixtures/#{unquote(file)}", path)
      args = ["-q", "-n", "-Orientation=6", "-overwrite_original", path]
      {_, 0} = System.cmd("exiftool", unquote(location) ++ args, stderr_to_stdout: true)
      assert tags(path) =~ "31.95"

      assert {:ok, _} = ExifStrip.filter(%{path: path, content_type: unquote(type)})
      refute tags(path) =~ "31.95"
      refute tags(path) =~ "GPS"

      # Phones save photos sideways and say which way is up.
      if unquote(type) == "image/jpeg", do: assert(tags(path) =~ ~r/Orientation\s+: 6/)
    end
  end

  test "refuses a file it can't clean", %{tmp_dir: dir} do
    path = Path.join(dir, "broken.jpg")
    File.write!(path, <<0xFF, 0xD8, 0xFF, 0xE0, 0::size(160)>>)

    assert {:error, :metadata_strip_failed} =
             ExifStrip.filter(%{path: path, content_type: "image/jpeg"})
  end
end
