if Code.ensure_loaded?(Phoenix.Component) do
  defmodule PhxMediaLibrary.ViewHelpers do
    @moduledoc """
    Helper functions for rendering media in Phoenix templates.

    ## Usage in Phoenix

    Add to your `my_app_web.ex`:

        def html_helpers do
          quote do
            # ... existing imports
            import PhxMediaLibrary.ViewHelpers
          end
        end

    Then in your templates:

        <.media_img media={@media} class="rounded-lg" />

        <.responsive_img media={@media} sizes="(max-width: 768px) 100vw, 50vw" />

    """

    use Phoenix.Component

    alias PhxMediaLibrary.{Media, PathGenerator, ResponsiveImages, UrlGenerator}

    @doc """
    Renders a simple img tag for a media item.

    ## Attributes

    - `media` (required) - The media item to render
    - `conversion` - Conversion name to use (default: original)
    - `alt` - Alt text (falls back to `PhxMediaLibrary.Media.alt_text/1`)
    - `width`, `height` - default to the served file's size
    - `loading` - `"lazy"` or `"eager"` (default: not set, i.e. eager)
    - `priority` - the page's main image: loads immediately and first
    - `class` - CSS classes
    - `placeholder` - Show the stored placeholder while loading (default: true)
    - `url_opts` - options of `PhxMediaLibrary.url/3` for every URL, e.g.
      `[signed: true, expires_in: 300]` for private files
    - All other attributes are passed through to the img tag

    ## Examples

        <.media_img media={@post.avatar} class="w-20 h-20 rounded-full" />

        <.media_img media={@image} conversion={:thumb} alt="Product thumbnail" loading="lazy" />

    """
    attr(:media, Media, required: true)
    attr(:conversion, :atom, default: nil)
    attr(:alt, :string, default: nil)
    attr(:width, :integer, default: nil, doc: "defaults to the served file's width")
    attr(:height, :integer, default: nil, doc: "defaults to the served file's height")
    attr(:loading, :string, default: nil, doc: ~s("lazy" or "eager"; unset means eager))
    attr(:priority, :boolean, default: false, doc: "the page's main image: load first")
    attr(:class, :string, default: nil)
    attr(:placeholder, :boolean, default: true)
    attr(:url_opts, :list, default: [], doc: "options of PhxMediaLibrary.url/3")
    attr(:rest, :global)

    @spec media_img(map()) :: Phoenix.LiveView.Rendered.t()

    def media_img(assigns) do
      assigns = assigns |> with_image_defaults() |> with_loading()

      ~H"""
      <img
        src={PhxMediaLibrary.url(@media, @conversion, @url_opts)}
        alt={@alt}
        width={@width}
        height={@height}
        loading={@loading}
        fetchpriority={@fetchpriority}
        decoding={@decoding}
        class={@class}
        style={@placeholder && placeholder_style(@media, @conversion)}
        {@rest}
      />
      """
    end

    @doc """
    Renders a responsive img tag with srcset.

    Includes progressive loading with a tiny placeholder that's
    replaced when the full image loads.

    When the image comes in several formats (`formats: [:avif, :webp]`, or
    `avif:` on), it renders a `<picture>` with a typed source per format,
    best first, each with its own `srcset`; the `<img>` carries the last,
    safe format, for browsers without the others.

    ## Attributes

    - `media` (required) - The media item to render
    - `conversion` - Conversion name to use
    - `sizes` - How wide the image is shown. Defaults to `"auto, 100vw"` for
      lazy images (browsers that support `auto` measure the real slot, others
      assume full width) and `"100vw"` otherwise. Set it for layouts you know,
      e.g. `"(max-width: 768px) 50vw, 25vw"` for a 4-column grid.
    - `alt` - Alt text
    - `width`, `height` - default to the served file's size
    - `loading` - `"lazy"` (default) or `"eager"`
    - `priority` - the page's main image (hero): loads immediately and first
    - `class` - CSS classes
    - `placeholder` - Show blur placeholder (default: true)
    - `url_opts` - options of `PhxMediaLibrary.url/3` for every URL, e.g.
      `[signed: true, expires_in: 300]` for private files

    ## Examples

        <.responsive_img media={@hero_image} priority class="w-full h-auto" />

        <.responsive_img
          media={@product.image}
          conversion={:preview}
          sizes="(max-width: 768px) 50vw, 25vw"
        />

    """
    attr(:media, Media, required: true)
    attr(:conversion, :atom, default: nil)
    attr(:sizes, :string, default: nil)
    attr(:alt, :string, default: nil)
    attr(:width, :integer, default: nil, doc: "defaults to the served file's width")
    attr(:height, :integer, default: nil, doc: "defaults to the served file's height")
    attr(:class, :string, default: nil)
    attr(:loading, :string, default: "lazy")
    attr(:priority, :boolean, default: false, doc: "the page's main image: load first")
    attr(:placeholder, :boolean, default: true)
    attr(:url_opts, :list, default: [], doc: "options of PhxMediaLibrary.url/3")
    attr(:rest, :global)

    @spec responsive_img(map()) :: Phoenix.LiveView.Rendered.t()

    def responsive_img(assigns) do
      assigns = assigns |> with_image_defaults() |> with_loading() |> with_sizes()
      %{media: media, conversion: conversion, url_opts: url_opts} = assigns

      {sources, srcset} = format_sources(media, conversion, url_opts)

      assigns =
        assigns
        |> assign(:sources, sources)
        |> assign(:srcset, srcset)
        |> assign(:src, PhxMediaLibrary.url(media, conversion, url_opts))
        |> assign(:placeholder_style, placeholder_style(media, conversion))

      ~H"""
      <%= if @sources == [] do %>
        {responsive_img_tag(assigns)}
      <% else %>
        <%!-- display: contents: the page's layout sees only the <img> --%>
        <picture style="display: contents">
          <source :for={source <- @sources} type={source.type} srcset={source.srcset} sizes={@sizes} />
          {responsive_img_tag(assigns)}
        </picture>
      <% end %>
      """
    end

    defp responsive_img_tag(assigns) do
      ~H"""
      <img
        src={@src}
        srcset={@srcset}
        sizes={@srcset && @sizes}
        alt={@alt}
        width={@width}
        height={@height}
        class={@class}
        loading={@loading}
        fetchpriority={@fetchpriority}
        decoding={@decoding}
        style={@placeholder && @placeholder_style}
        {@rest}
      />
      """
    end

    @doc """
    Renders an image with its caption: a `<figure>` with a
    `<.responsive_img>` and a `<figcaption>`.

    The caption is the `caption` attribute, else
    `custom_properties["caption"]`; without one there is no `<figcaption>`.

    ## Attributes

    - `media` (required) - The media item to render
    - `caption` - Caption text (default: `custom_properties["caption"]`)
    - `conversion`, `sizes`, `alt`, `width`, `height`, `loading`,
      `priority`, `placeholder`, `url_opts` - as for `responsive_img/1`
    - `class` - CSS classes for the image
    - `figure_class`, `caption_class` - CSS classes for the figure and the
      caption

    ## Examples

        <.media_figure media={@post.cover} caption="Our new shop in Sofia" priority />

        <.media_figure
          media={@image}
          conversion={:preview}
          sizes="(max-width: 768px) 100vw, 50vw"
          class="rounded-lg"
          caption_class="text-sm text-zinc-500"
        />

    """
    attr(:media, Media, required: true)
    attr(:caption, :string, default: nil)
    attr(:conversion, :atom, default: nil)
    attr(:sizes, :string, default: nil)
    attr(:alt, :string, default: nil)
    attr(:width, :integer, default: nil)
    attr(:height, :integer, default: nil)
    attr(:loading, :string, default: "lazy")
    attr(:priority, :boolean, default: false)
    attr(:placeholder, :boolean, default: true)
    attr(:url_opts, :list, default: [], doc: "options of PhxMediaLibrary.url/3")
    attr(:class, :string, default: nil)
    attr(:figure_class, :string, default: nil)
    attr(:caption_class, :string, default: nil)
    attr(:rest, :global)

    @spec media_figure(map()) :: Phoenix.LiveView.Rendered.t()

    def media_figure(assigns) do
      caption = assigns.caption || (assigns.media.custom_properties || %{})["caption"]
      assigns = assign(assigns, :caption, caption)

      ~H"""
      <figure class={@figure_class}>
        <.responsive_img
          media={@media}
          conversion={@conversion}
          sizes={@sizes}
          alt={@alt}
          width={@width}
          height={@height}
          loading={@loading}
          priority={@priority}
          placeholder={@placeholder}
          url_opts={@url_opts}
          class={@class}
          {@rest}
        />
        <figcaption :if={@caption not in [nil, ""]} class={@caption_class}>{@caption}</figcaption>
      </figure>
      """
    end

    @doc """
    Renders a picture element with multiple sources.

    It offers each format of the image as a typed source, best first (AVIF,
    then WebP, with their responsive `srcset`s), and the last, safe format
    as the `<img>`. `sources` adds art-direction sources before them.

    ## Attributes

    - `media` (required) - The media item to render
    - `conversion` - Conversion name
    - `alt` - Alt text
    - `width`, `height` - default to the served file's size
    - `sizes` - as for `responsive_img/1`; applied to every source
    - `loading`, `priority` - as for `media_img/1`
    - `class` - CSS classes for the img element
    - `placeholder` - Show the stored placeholder while loading (default: true)
    - `url_opts` - options of `PhxMediaLibrary.url/3` for every URL, e.g.
      `[signed: true, expires_in: 300]` for private files
    - `sources` - List of source configurations

    ## Examples

        <.picture
          media={@image}
          sources={[
            %{media: "(max-width: 768px)", conversion: :mobile},
            %{media: "(min-width: 769px)", conversion: :desktop}
          ]}
        />

    """
    attr(:media, Media, required: true)
    attr(:conversion, :atom, default: nil)
    attr(:alt, :string, default: nil)
    attr(:width, :integer, default: nil, doc: "defaults to the served file's width")
    attr(:height, :integer, default: nil, doc: "defaults to the served file's height")
    attr(:sizes, :string, default: nil)
    attr(:loading, :string, default: nil, doc: ~s("lazy" or "eager"; unset means eager))
    attr(:priority, :boolean, default: false, doc: "the page's main image: load first")
    attr(:class, :string, default: nil)
    attr(:placeholder, :boolean, default: true)
    attr(:url_opts, :list, default: [], doc: "options of PhxMediaLibrary.url/3")
    attr(:sources, :list, default: [])
    attr(:rest, :global)

    @spec picture(map()) :: Phoenix.LiveView.Rendered.t()

    def picture(assigns) do
      assigns = assigns |> with_image_defaults() |> with_loading() |> with_sizes()

      {format_sources, srcset} =
        format_sources(assigns.media, assigns.conversion, assigns.url_opts)

      assigns =
        assigns
        |> assign(:format_sources, format_sources)
        |> assign(:srcset, srcset)

      ~H"""
      <picture>
        <%= for source <- @sources do %>
          <source
            media={source[:media]}
            srcset={PhxMediaLibrary.srcset(@media, source[:conversion], nil, @url_opts)}
            sizes={@sizes}
          />
        <% end %>
        <source :for={source <- @format_sources} type={source.type} srcset={source.srcset} sizes={@sizes} />
        <img
          src={PhxMediaLibrary.url(@media, @conversion, @url_opts)}
          srcset={@srcset}
          sizes={@srcset && @sizes}
          alt={@alt}
          width={@width}
          height={@height}
          loading={@loading}
          fetchpriority={@fetchpriority}
          decoding={@decoding}
          class={@class}
          style={@placeholder && placeholder_style(@media, @conversion)}
          {@rest}
        />
      </picture>
      """
    end

    # Private helpers

    # Typed <source>s, best first, and the <img>'s srcset (spec 02, F1). The
    # <img> serves the last, safe format; every other format the image has
    # becomes a source, with its variants, or its full-size file when it has
    # none. With one format there are no sources (0.9's markup).
    defp format_sources(%Media{} = media, conversion, url_opts) do
      served = extension(UrlGenerator.served_path(media, conversion))
      full_size = full_size_paths(media, conversion)

      sources =
        for format <-
              Enum.uniq(ResponsiveImages.formats(media, conversion) ++ Map.keys(full_size)),
            format != served,
            srcset =
              Media.srcset(media, conversion, format, url_opts) ||
                full_size_url(media, full_size[format], [conversion: conversion] ++ url_opts),
            do: %{type: MIME.type(format), srcset: srcset}

      {sources, Media.srcset(media, conversion, served, url_opts)}
    end

    # The full-size file in each format: the original's AVIF and WebP, or a
    # conversion's files.
    defp full_size_paths(media, nil) do
      props = media.custom_properties || %{}

      for format <- ["avif", "webp"],
          is_binary(props[format]),
          into: %{},
          do: {format, props[format]}
    end

    defp full_size_paths(media, conversion) do
      media
      |> PathGenerator.conversion_paths(conversion)
      |> Map.new(&{extension(&1), &1})
    end

    defp full_size_url(_media, nil, _url_opts), do: nil

    defp full_size_url(media, path, url_opts),
      do: UrlGenerator.url_for_path(media, path, url_opts)

    defp extension(path), do: path |> Path.extname() |> String.trim_leading(".")

    # A priority image loads immediately and first; everything else decodes
    # off the main thread.
    defp with_loading(assigns) do
      if assigns.priority do
        assigns
        |> assign(:loading, "eager")
        |> assign(:fetchpriority, "high")
        |> assign(:decoding, nil)
      else
        assigns |> assign(:fetchpriority, nil) |> assign(:decoding, "async")
      end
    end

    # sizes="auto" lets the browser measure the slot, but only for lazy images.
    defp with_sizes(assigns) do
      default = if assigns.loading == "lazy", do: "auto, 100vw", else: "100vw"
      assign(assigns, :sizes, assigns.sizes || default)
    end

    # Alt text and intrinsic size, unless given. width/height let the browser
    # reserve the image's space before it loads (no layout shift).
    defp with_image_defaults(assigns) do
      dimensions = Media.dimensions(assigns.media, assigns.conversion)

      assigns
      |> assign(:alt, assigns.alt || Media.alt_text(assigns.media))
      |> assign(:width, assigns.width || (dimensions && elem(dimensions, 0)))
      |> assign(:height, assigns.height || (dimensions && elem(dimensions, 1)))
    end

    @doc """
    The inline CSS that shows the image's stored placeholder while it loads:
    the blurred tiny image or the average color (see the `placeholder:`
    collection option), or `nil` when it has none. A conversion without its
    own uses the original's. The components set it; use it for your own
    `<img>` tags.

    ## Examples

        <img src={PhxMediaLibrary.url(@media)} style={placeholder_style(@media, nil)} />

    """
    @spec placeholder_style(Media.t(), atom() | nil) :: String.t() | nil
    def placeholder_style(%Media{responsive_images: responsive}, conversion) do
      responsive = responsive || %{}

      placeholder =
        (conversion && get_in(responsive, [to_string(conversion), "placeholder"])) ||
          get_in(responsive, ["original", "placeholder"])

      case placeholder do
        %{"data_uri" => data_uri} when is_binary(data_uri) ->
          "background-image: url('#{data_uri}'); background-size: cover; background-repeat: no-repeat;"

        %{"color" => color} when is_binary(color) ->
          "background-color: #{color};"

        _ ->
          nil
      end
    end
  end
end
