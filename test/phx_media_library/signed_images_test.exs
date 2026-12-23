defmodule PhxMediaLibrary.SignedImagesTest do
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias PhxMediaLibrary.{Components, Media, ViewHelpers}
  alias PhxMediaLibrary.Plug.MediaDownload

  @signed [signed: true, expires_in: 300]

  setup do
    root = Path.join(System.tmp_dir!(), "phx_media_signed_#{System.unique_integer([:positive])}")
    disks = Application.fetch_env!(:phx_media_library, :disks)

    private = [
      adapter: PhxMediaLibrary.Storage.Disk,
      root: root,
      base_url: "/uploads",
      download_base_url: "/media",
      secret_key_base: String.duplicate("s", 64)
    ]

    s3 = [
      adapter: PhxMediaLibrary.Storage.S3,
      bucket: "media",
      region: "eu-west-1",
      access_key_id: "key",
      secret_access_key: "secret"
    ]

    r2 = Keyword.merge(s3, provider: :r2, account_id: "abc123")

    Application.put_env(
      :phx_media_library,
      :disks,
      Keyword.merge(disks, private: private, s3_private: s3, r2_private: r2)
    )

    on_exit(fn ->
      Application.put_env(:phx_media_library, :disks, disks)
      File.rm_rf(root)
    end)

    %{root: root}
  end

  defp photo(attrs \\ %{}) do
    struct(
      %Media{
        id: "0193f1d0-0000-7000-8000-000000000000",
        uuid: "u",
        collection_name: "images",
        file_name: "a.jpg",
        mime_type: "image/jpeg",
        disk: "private",
        mediable_type: "posts",
        mediable_id: "42",
        checksum: "a1b2c3d4e5f6a7b8",
        metadata: %{"width" => 1200, "height" => 800},
        custom_properties: %{"webp" => "posts/42/u/a.webp", "avif" => "posts/42/u/a.avif"},
        generated_conversions: %{"card" => "webp"},
        responsive_images: %{
          "original" => %{
            "widths" => [320, 640],
            "width" => 1200,
            "height" => 800,
            "formats" => ["avif", "webp"]
          }
        }
      },
      attrs
    )
  end

  defp video(attrs \\ %{}) do
    photo(
      Map.merge(
        %{
          file_name: "clip.mp4",
          mime_type: "video/mp4",
          custom_properties: %{},
          responsive_images: %{"poster" => %{"path" => "posts/42/u/poster.jpg"}}
        },
        attrs
      )
    )
  end

  # Every URL in the markup, of an attribute or a srcset.
  defp urls(html) do
    ~r/(?:src|srcset|poster|href)="([^"]*)"/
    |> Regex.scan(html, capture: :all_but_first)
    |> Enum.flat_map(fn [value] -> String.split(value, ", ") end)
    |> Enum.map(&(&1 |> String.split(" ") |> hd() |> String.replace("&amp;", "&")))
  end

  defp status(url) do
    uri = URI.parse(url)
    "/media/" <> path = uri.path
    opts = MediaDownload.init(disk: :private, require_signed: true)

    :get
    |> Plug.Test.conn("/#{path}?#{uri.query}")
    |> MediaDownload.call(opts)
    |> Map.fetch!(:status)
  end

  defp store(root, path) do
    file = Path.join(root, path)
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "bytes")
  end

  describe "srcset/4" do
    test "signs every size, and the plug serves them", %{root: root} do
      srcset = PhxMediaLibrary.srcset(photo(), nil, nil, @signed)
      sizes = String.split(srcset, ", ")

      assert ["320w", "640w", "1200w"] =
               Enum.map(sizes, &(&1 |> String.split(" ") |> List.last()))

      for size <- sizes do
        [url, _width] = String.split(size, " ")
        assert url =~ "sign="

        store(
          root,
          url |> URI.parse() |> Map.fetch!(:path) |> String.replace_prefix("/media/", "")
        )

        assert status(url) == 200
        assert status(String.replace(url, ~r/sign=[^&]+/, "sign=other")) == 403
      end
    end

    test "presigns on S3" do
      srcset = PhxMediaLibrary.srcset(photo(%{disk: "s3_private"}), nil, "avif", @signed)
      assert length(Regex.scan(~r/_\d+w\.avif\?[^ ]*X-Amz-Expires=300/, srcset)) == 2
      assert length(Regex.scan(~r/X-Amz-Signature=/, srcset)) == 3
    end

    test "raises when the options are given as the format" do
      assert_raise FunctionClauseError, fn ->
        PhxMediaLibrary.srcset(photo(), nil, signed: true)
      end
    end

    test "fingerprints with cache_bust: true" do
      srcset = PhxMediaLibrary.srcset(photo(), nil, nil, cache_bust: true)
      assert length(Regex.scan(~r/\?vsn=a1b2c3d4 /, srcset)) == 3
    end

    test "is what it was without options" do
      assert PhxMediaLibrary.srcset(photo()) ==
               "/uploads/posts/42/u/responsive/a_320w.webp 320w, " <>
                 "/uploads/posts/42/u/responsive/a_640w.webp 640w, " <>
                 "/uploads/posts/42/u/a.webp 1200w"
    end
  end

  test "a presigned S3 URL gets no fingerprint: S3 refuses a query it didn't sign" do
    media = photo(%{disk: "s3_private"})

    assert PhxMediaLibrary.url(media, nil, cache_bust: true) =~ "?vsn=a1b2c3d4"
    refute PhxMediaLibrary.url(media, nil, signed: true, cache_bust: true) =~ "vsn="
    refute PhxMediaLibrary.url(media, nil, download: true, cache_bust: true) =~ "vsn="
  end

  describe "components sign every URL with url_opts" do
    for {name, component, extra, count} <- [
          {"media_img", :media_img, [], 1},
          {"responsive_img", :responsive_img, [], 7},
          {"responsive_img of a conversion", :responsive_img, [conversion: :card], 1},
          {"picture", :picture, [sources: [%{media: "(max-width: 1px)", conversion: nil}]], 10},
          {"media_figure", :media_figure, [caption: "A"], 7}
        ] do
      test name do
        assigns = [media: photo(), url_opts: @signed] ++ unquote(Macro.escape(extra))
        html = render_component(&apply(ViewHelpers, unquote(component), [&1]), assigns)
        urls = urls(html)

        assert length(urls) == unquote(count)
        assert Enum.all?(urls, &(&1 =~ "sign="))

        plain =
          render_component(
            &apply(ViewHelpers, unquote(component), [&1]),
            Keyword.delete(assigns, :url_opts)
          )

        refute plain =~ "sign="
      end
    end

    test "media_video: the file, its poster and the download link" do
      html = render_component(&Components.media_video/1, media: video(), url_opts: @signed)
      assert [_, _, _] = urls = urls(html)
      assert Enum.all?(urls, &(&1 =~ "sign="))
      assert Enum.any?(urls, &(&1 =~ "/poster.jpg"))
    end

    test "media_gallery" do
      html =
        render_component(&Components.media_gallery/1,
          id: "gallery",
          media: [{"photo-1", photo()}],
          url_opts: @signed
        )

      assert [url] = urls(html)
      assert url =~ "sign="
    end
  end

  describe "poster_url/2" do
    test "is made when asked for, whatever the record says" do
      stored = %{"path" => "posts/42/u/poster.jpg", "url" => "https://old.example/poster.jpg"}
      media = video(%{responsive_images: %{"poster" => stored}})

      assert PhxMediaLibrary.poster_url(media) == "/uploads/posts/42/u/poster.jpg"
      assert PhxMediaLibrary.poster_url(media, @signed) =~ "/media/posts/42/u/poster.jpg?"
    end

    test "is nil without a poster" do
      assert PhxMediaLibrary.poster_url(photo()) == nil
      assert PhxMediaLibrary.poster_url(%{photo() | responsive_images: nil}) == nil
    end

    test "is presigned on a private R2 disk, which has no public URLs" do
      assert PhxMediaLibrary.poster_url(video(%{disk: "r2_private"}), signed: true) =~
               "X-Amz-Signature="
    end
  end
end
