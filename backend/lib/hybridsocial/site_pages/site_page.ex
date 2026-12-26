defmodule Hybridsocial.SitePages.SitePage do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "site_pages" do
    field :slug, :string
    field :title, :string
    field :body_markdown, :string, default: ""
    field :body_html, :string, default: ""
    # The page itself is in English. Language code => title, body_markdown, body_html.
    field :translations, :map, default: %{}
    field :published, :boolean, default: false
    field :last_edited_by, :binary_id
    field :deleted_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end

  @allowed_slugs ~w(privacy terms about)
  @max_title 100
  @max_body 50_000

  def changeset(page, attrs) do
    page
    |> cast(attrs, [:slug, :title, :body_markdown, :translations, :published, :last_edited_by])
    |> validate_required([:slug, :title, :translations])
    |> validate_length(:title, max: @max_title)
    |> validate_length(:body_markdown, max: @max_body)
    |> validate_change(:translations, fn :translations, translations ->
      if Enum.all?(translations, &valid_translation?/1),
        do: [],
        else: [translations: "need a language code, a title and a body"]
    end)
    |> validate_inclusion(:slug, @allowed_slugs,
      message: "must be one of: #{Enum.join(@allowed_slugs, ", ")}"
    )
    |> unique_constraint(:slug)
    |> render_markdown()
    |> render_translations()
  end

  defp valid_translation?({code, %{"title" => title, "body_markdown" => body}}) do
    Hybridsocial.Instance.translation_code?(code) and
      valid_text?(title, @max_title) and valid_text?(body, @max_body)
  end

  defp valid_translation?(_), do: false

  defp valid_text?(text, max) do
    is_binary(text) and String.trim(text) != "" and String.length(text) <= max
  end

  # Always rendered here: HTML sent by the client is dropped.
  defp render_translations(%{valid?: true, changes: %{translations: translations}} = changeset) do
    rendered =
      Map.new(translations, fn {code, %{"title" => title, "body_markdown" => body}} ->
        {code, %{"title" => title, "body_markdown" => body, "body_html" => to_html(body)}}
      end)

    put_change(changeset, :translations, rendered)
  end

  defp render_translations(changeset), do: changeset

  defp render_markdown(changeset) do
    case get_change(changeset, :body_markdown) do
      nil ->
        changeset

      markdown ->
        put_change(changeset, :body_html, to_html(markdown))
    end
  end

  # Site pages are admin-authored and trusted — render with the full
  # GFM surface (tables, task lists, images, strikethrough, code
  # fences, ordered lists, etc.) and the widest sanitizer
  # allowlist. Links still get rel/target applied by Sanitizer.
  defp to_html(markdown) do
    markdown
    |> Hybridsocial.Content.MarkdownRenderer.render_trusted()
    |> Hybridsocial.Content.Sanitizer.sanitize_links()
  end
end
