defmodule Hybridsocial.Media do
  @moduledoc """
  The Media context. Manages file uploads, validation, storage, and retrieval.
  """
  import Ecto.Query
  require Logger

  alias Hybridsocial.Antivirus
  alias Hybridsocial.Repo

  alias Hybridsocial.Media.{
    MediaFile,
    Storage,
    Validator,
    Hash,
    Filter,
    Audio,
    Conversions,
    Video,
    ImageOptimizer
  }

  @doc """
  Uploads a file: validates magic bytes, validates size, stores to disk, creates DB record.
  Returns {:ok, media} or {:error, reason}.
  """
  # sobelow_skip ["Traversal.FileModule"]
  def upload(identity_id, %Plug.Upload{path: path, filename: filename} = upload) do
    with {:ok, content_type} <- Validator.file_content_type(path),
         {:ok, %{size: original_size}} <- File.stat(path),
         :ok <- Validator.validate_file_size(original_size, content_type),
         :ok <- Antivirus.scan_file(path),
         :ok <- Hash.check_upload(path),
         :ok <- Validator.strip_metadata(path),
         :ok <- maybe_sanitize_svg(path, content_type),
         {:ok, filtered, {final_path, final_content_type, final_size}, video_meta} <-
           Conversions.run(fn -> convert(path, filename, content_type) end) do
      try do
        with {:ok, storage_path} <-
               Storage.store(
                 %{
                   upload
                   | path: final_path,
                     content_type: final_content_type,
                     filename: filtered.filename
                 },
                 identity_id
               ) do
          base_metadata = %{
            "original_filename" => filename,
            "original_size" => original_size,
            "optimized" => final_path != path
          }

          {duration, width, height, metadata} =
            case video_meta do
              nil ->
                {w, h} = image_dimensions(final_path, final_content_type)
                {nil, w, h, base_metadata}

              %{} = vm ->
                extra = %{
                  "framerate" => vm[:framerate],
                  "streams" => summarize_video_streams(vm[:streams])
                }

                {vm[:duration_seconds], vm[:width], vm[:height], Map.merge(base_metadata, extra)}
            end

          attrs = %{
            identity_id: identity_id,
            content_type: final_content_type,
            file_size: final_size,
            storage_path: storage_path,
            processing_status: "ready",
            duration: duration,
            width: width,
            height: height,
            thumbnail_path: maybe_video_poster(final_path, final_content_type, identity_id),
            metadata: metadata
          }

          %MediaFile{}
          |> MediaFile.create_changeset(attrs)
          |> Repo.insert()
        end
      after
        # Clean up the optimizer's tmp file (the original `path` is
        # cleaned up by Plug after the request finishes).
        if final_path != path, do: File.rm(final_path)
      end
    end
  end

  defp convert(path, filename, content_type) do
    with {:ok, filtered} <-
           Filter.filter(%{path: path, filename: filename, content_type: content_type}) do
      # Resize / recompress / strip-metadata for image uploads. Runs
      # before the storage step so what S3 / disk sees is already the
      # optimized blob — no second-pass post-processing job needed.
      # Falls through with the original on any failure.
      {final_path, final_content_type, _size} =
        final =
        case ImageOptimizer.optimize(path, content_type) do
          {:ok, optimized_path, ct, size} -> {optimized_path, ct, size}
          {:skip, ^path, ct, size} -> {path, ct, size}
        end

      # Probe video uploads for duration + frame dimensions before
      # storage. Without this the player can't show a runtime before
      # the file finishes downloading, which is what surfaced the
      # "we can't detect the duration" report. Best-effort — if
      # ffprobe is unavailable or fails we fall through with empty
      # video meta so the upload itself still succeeds.
      video_meta =
        if Validator.video?(final_content_type) do
          case Video.probe(final_path) do
            {:ok, probe} -> probe
            {:error, _} -> nil
          end
        end

      {:ok, filtered, final, video_meta}
    end
  end

  @doc false
  # Stores a poster frame for a video upload and returns its storage path, or
  # nil. Best-effort throughout: a video with no poster still uploads fine and
  # the grid falls back to an inline <video>, so nothing here may raise.
  #
  # Reuses Storage.store/2 by wrapping the extracted JPEG in a Plug.Upload,
  # which keeps posters on whatever backend (local / S3 / R2) the instance is
  # configured for rather than special-casing a second path.
  def maybe_video_poster(path, content_type, identity_id) do
    if Validator.video?(content_type) do
      case Conversions.run(fn -> Video.poster(path) end) do
        {:ok, poster_path} ->
          try do
            upload = %Plug.Upload{
              path: poster_path,
              content_type: "image/jpeg",
              filename: "poster.jpg"
            }

            case Storage.store(upload, identity_id) do
              {:ok, stored} -> stored
              _ -> nil
            end
          after
            File.rm(poster_path)
          end

        {:error, _} ->
          nil
      end
    end
  rescue
    e ->
      Logger.warning("poster storage failed: #{Exception.message(e)}")
      nil
  end

  @doc """
  Uploads a file with optional alt_text.
  """
  def upload(identity_id, %Plug.Upload{} = upload, alt_text) when is_binary(alt_text) do
    case upload(identity_id, upload) do
      {:ok, media} ->
        media
        |> MediaFile.update_alt_text_changeset(%{alt_text: alt_text})
        |> Repo.update()

      error ->
        error
    end
  end

  def upload(identity_id, %Plug.Upload{} = upload, _alt_text) do
    upload(identity_id, upload)
  end

  @doc """
  Audio-specific upload path. Runs the magic-byte + AV + storage
  pipeline like `upload/2`, plus ffprobe to measure duration, refine
  the content type (m4a-in-mp4 etc.), and reject the file if it
  exceeds the caller's `audio_duration` tier limit.

  `limits` is the tier map from `TierLimits.limits_for/1`; the caller
  (MediaController) has already checked `audio_allowed` and
  `audio_size_mb`. This function is the one that enforces duration,
  since that requires decoding the file.
  """
  # sobelow_skip ["Traversal.FileModule"]
  def upload_audio(
        identity_id,
        %Plug.Upload{path: path, filename: filename} = upload,
        alt_text,
        limits
      ) do
    with {:ok, magic_type} <- Validator.file_content_type(path),
         {:ok, %{size: file_size}} <- File.stat(path),
         {:ok, probe} <- Conversions.run(fn -> Audio.probe(path, magic_type) end),
         :ok <- audio_allowlist_check(probe.content_type),
         :ok <- Audio.enforce_duration(probe.duration_seconds, limits[:audio_duration]),
         :ok <- Antivirus.scan_file(path),
         :ok <- Hash.check_upload(path),
         {:ok, filtered} <-
           Filter.filter(%{path: path, filename: filename, content_type: probe.content_type}),
         {:ok, storage_path} <-
           Storage.store(
             %{upload | content_type: probe.content_type, filename: filtered.filename},
             identity_id
           ) do
      attrs = %{
        identity_id: identity_id,
        content_type: probe.content_type,
        file_size: file_size,
        storage_path: storage_path,
        processing_status: "ready",
        duration: probe.duration_seconds,
        metadata: %{
          "original_filename" => filename,
          "streams" => summarize_streams(probe.streams)
        },
        alt_text: alt_text
      }

      %MediaFile{}
      |> MediaFile.create_changeset(attrs)
      |> Repo.insert()
    end
  end

  # ffprobe refined the content type; reject anything not in the
  # explicit audio allowlist. This catches files that had audio
  # magic bytes but decoded into something weird (corrupt ogg
  # streams, audio/mp4 with video the probe missed, etc.).
  defp audio_allowlist_check(content_type) do
    if Validator.audio?(content_type) do
      :ok
    else
      {:error, :invalid_content_type}
    end
  end

  # Real pixel dimensions of an image via libvips (same toolchain as the
  # optimizer). Populates the media record's width/height so og:image and
  # layout code can use actual sizes instead of assuming any. Best-effort:
  # returns {nil, nil} if vipsheader is unavailable or the file isn't an
  # image.
  defp image_dimensions(path, "image/" <> _) do
    # Guard on the executable so environments without libvips (e.g. CI) get
    # {nil, nil} instead of a raised :enoent from System.cmd.
    with vips when is_binary(vips) <- System.find_executable("vipsheader"),
         {w_out, 0} <- System.cmd(vips, ["-f", "width", path], stderr_to_stdout: true),
         {h_out, 0} <- System.cmd(vips, ["-f", "height", path], stderr_to_stdout: true),
         {w, _} <- Integer.parse(String.trim(w_out)),
         {h, _} <- Integer.parse(String.trim(h_out)) do
      {w, h}
    else
      _ -> {nil, nil}
    end
  end

  defp image_dimensions(_path, _content_type), do: {nil, nil}

  # SVG can carry <script>/on* handlers, so strip active content in place
  # before the file continues down the pipeline to storage.
  # sobelow_skip ["Traversal.FileModule"]
  defp maybe_sanitize_svg(path, "image/svg+xml") do
    with {:ok, raw} <- File.read(path) do
      File.write(path, Hybridsocial.Media.SvgSanitizer.sanitize(raw))
    end
  end

  defp maybe_sanitize_svg(_path, _content_type), do: :ok

  # Keep only the codec/sample-rate/bitrate fields we need to render
  # the player; drop the rest. ffprobe emits a lot of noise per
  # stream (side data, dispositions, color metadata for video) that
  # bloats the metadata blob for no user-visible benefit.
  defp summarize_streams(streams) when is_list(streams) do
    Enum.map(streams, fn s ->
      %{
        "codec_name" => s["codec_name"],
        "codec_type" => s["codec_type"],
        "sample_rate" => s["sample_rate"],
        "channels" => s["channels"],
        "bit_rate" => s["bit_rate"]
      }
    end)
  end

  defp summarize_streams(_), do: []

  # Lighter shape for video streams: we want the codec + dimensions
  # (when ffprobe didn't expose them at the top level) but not the
  # full color/HDR/disposition payload Mastodon-style players ignore.
  defp summarize_video_streams(streams) when is_list(streams) do
    Enum.map(streams, fn s ->
      %{
        "codec_name" => s["codec_name"],
        "codec_type" => s["codec_type"],
        "width" => s["width"],
        "height" => s["height"],
        "bit_rate" => s["bit_rate"]
      }
    end)
  end

  defp summarize_video_streams(_), do: []

  @doc """
  Backfill duration / dimensions for an existing video media row.
  One-shot helper for rows uploaded before the upload pipeline started
  probing video — passes the row's local storage path through ffprobe
  and updates duration/width/height + metadata in place. Skipped for
  remote rows (no local file to probe) and audio/image rows.
  """
  def backfill_video_metadata(media_id) when is_binary(media_id) do
    case get_media(media_id) do
      nil ->
        {:error, :not_found}

      %MediaFile{remote_url: ru} when is_binary(ru) and ru != "" ->
        {:error, :remote}

      %MediaFile{content_type: ct} = media when is_binary(ct) ->
        if Validator.video?(ct) do
          local_path = Path.join(Storage.uploads_dir(), media.storage_path)

          if File.exists?(local_path) do
            case Video.probe(local_path) do
              {:ok, probe} ->
                base_meta = media.metadata || %{}

                merged_meta =
                  base_meta
                  |> Map.put("framerate", probe[:framerate])
                  |> Map.put("streams", summarize_video_streams(probe[:streams]))

                media
                |> MediaFile.create_changeset(%{
                  duration: probe[:duration_seconds],
                  width: probe[:width],
                  height: probe[:height],
                  metadata: merged_meta
                })
                |> Repo.update()

              {:error, reason} ->
                {:error, reason}
            end
          else
            {:error, :file_missing}
          end
        else
          {:error, :not_a_video}
        end
    end
  end

  @doc """
  Gets a media record by ID, excluding soft-deleted records.
  """
  def get_media(id) do
    MediaFile
    |> where([m], is_nil(m.deleted_at))
    |> Repo.get(id)
  end

  @doc """
  Gets a media record by ID, excluding soft-deleted records. Raises if not found.
  """
  def get_media!(id) do
    MediaFile
    |> where([m], is_nil(m.deleted_at))
    |> Repo.get!(id)
  end

  @doc """
  Updates the alt text for a media record. Verifies ownership.
  """
  def update_alt_text(media_id, identity_id, alt_text) do
    case get_media(media_id) do
      nil ->
        {:error, :not_found}

      %MediaFile{identity_id: ^identity_id} = media ->
        media
        |> MediaFile.update_alt_text_changeset(%{alt_text: alt_text})
        |> Repo.update()

      %MediaFile{} ->
        {:error, :unauthorized}
    end
  end

  @doc """
  Soft-deletes a media record. Verifies ownership.
  The actual file cleanup can be scheduled separately.
  """
  def delete_media(media_id, identity_id) do
    case get_media(media_id) do
      nil ->
        {:error, :not_found}

      %MediaFile{identity_id: ^identity_id} = media ->
        media
        |> MediaFile.soft_delete_changeset()
        |> Repo.update()

      %MediaFile{} ->
        {:error, :unauthorized}
    end
  end

  @doc """
  Returns the public URL for a media record.
  Uses the media_host config setting if available for URL generation.
  """
  def media_url(%MediaFile{storage_path: path}) when is_binary(path) and path != "" do
    Storage.url(path)
  end

  # Remote attachment not yet cached locally — serve via the media
  # proxy when enabled (hides origin from the browser), otherwise
  # fall back to the raw remote URL so the image at least loads.
  def media_url(%MediaFile{remote_url: remote_url})
      when is_binary(remote_url) and remote_url != "" do
    Hybridsocial.Media.MediaProxy.url(remote_url) || remote_url
  end

  def media_url(_), do: nil
end
