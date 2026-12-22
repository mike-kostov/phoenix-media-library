defmodule PhxMediaLibrary.Storage.S3BulkDeleteTest do
  # Spec 03: files on S3 are deleted in bulk requests.
  use PhxMediaLibrary.DataCase, async: false

  import PhxMediaLibrary.Fixtures

  alias PhxMediaLibrary.{Media, Ministack, RecordingS3Client, Storage.S3}

  # Answers the bulk request as told, and sends the rest to the container.
  defmodule RefusingClient do
    @behaviour ExAws.Request.HttpClient

    @impl true
    def request(method, url, body, headers, opts) do
      if method == :post and url =~ "?delete" do
        send(self(), :bulk_attempt)
        {status, body} = Application.fetch_env!(:phx_media_library, __MODULE__)
        {:ok, %{status_code: status, body: body, headers: []}}
      else
        RecordingS3Client.request(method, url, body, headers, opts)
      end
    end
  end

  @moduletag :s3
  @moduletag :db

  setup do
    disks = Application.fetch_env!(:phx_media_library, :disks)
    s3 = Ministack.disk_opts()
    disk = [bulk_s3: Keyword.put(s3, :adapter, S3)]
    Application.put_env(:phx_media_library, :disks, disks ++ disk)
    client = Application.fetch_env!(:ex_aws, :http_client)

    on_exit(fn ->
      RecordingS3Client.record_to(nil)
      Application.put_env(:ex_aws, :http_client, client)
      Application.delete_env(:phx_media_library, RefusingClient)
      Application.put_env(:phx_media_library, :disks, disks)
    end)

    %{s3: s3, prefix: "tests/#{Ecto.UUID.generate()}", post: create_test_post()}
  end

  defp add(post) do
    png = create_temp_image(format: :png, width: 400, height: 300)
    adder = PhxMediaLibrary.add(post, png)
    {:ok, media} = PhxMediaLibrary.to_collection(adder, :images, disk: :bulk_s3)
    File.rm(png)
    TestRepo.reload!(media)
  end

  defp deletes do
    receive do
      {:s3_request, :delete, _url, _headers} ->
        [:single | deletes()]

      {:s3_request, :post, url, _headers} ->
        if(url =~ "?delete", do: [:bulk], else: []) ++ deletes()

      {:s3_request, _method, _url, _headers} ->
        deletes()
    after
      0 -> []
    end
  end

  test "a media item's files go in one request", %{post: post, s3: s3} do
    media = add(post)
    paths = Media.owned_paths(media)
    assert length(paths) > 3
    RecordingS3Client.record_to(self())

    assert :ok = PhxMediaLibrary.delete(media)
    assert deletes() == [:bulk]
    refute Enum.any?(paths, &S3.exists?(&1, s3))
  end

  test "so do the files of a whole collection", %{post: post, s3: s3} do
    paths = Enum.flat_map(1..3, fn _ -> post |> add() |> Media.owned_paths() end)
    RecordingS3Client.record_to(self())

    assert {:ok, 3} = PhxMediaLibrary.clear_collection(post, :images)
    assert deletes() == [:bulk]
    refute Enum.any?(paths, &S3.exists?(&1, s3))
  end

  test "names with special characters are deleted too", %{prefix: prefix, s3: s3} do
    paths = for name <- ["a & b.txt", "<c>.txt", "снимка #1.txt"], do: "#{prefix}/#{name}"
    for path <- paths, do: :ok = S3.put(path, "x", s3)

    RecordingS3Client.record_to(self())

    assert :ok = S3.delete_many(paths, s3)
    assert deletes() == [:bulk]
    refute Enum.any?(paths, &S3.exists?(&1, s3))
  end

  test "extra slashes in a path don't leave its file behind", %{prefix: prefix, s3: s3} do
    paths = ["/#{prefix}/a.txt", "#{prefix}//b.txt"]
    for path <- paths, do: :ok = S3.put(path, "x", s3)

    assert :ok = S3.delete_many(paths, s3)
    refute Enum.any?(paths, &S3.exists?(&1, s3))
  end

  test "nor with ExAws set to keep them", %{prefix: prefix, s3: s3} do
    Application.put_env(:ex_aws, :normalize_path, false)
    on_exit(fn -> Application.delete_env(:ex_aws, :normalize_path) end)
    paths = for name <- ~w(a b), do: "/#{prefix}/#{name}.txt"
    for path <- paths, do: :ok = S3.put(path, "x", s3)
    assert Enum.all?(paths, &S3.exists?(&1, s3))

    assert :ok = S3.delete_many(paths, s3)
    refute Enum.any?(paths, &S3.exists?(&1, s3))
  end

  test "purging trashed media takes one request too", %{post: post, s3: s3} do
    items = for _ <- 1..2, do: add(post)
    paths = Enum.flat_map(items, &Media.owned_paths/1)
    for media <- items, do: {:ok, _} = Media.soft_delete(media)
    RecordingS3Client.record_to(self())

    assert {:ok, 2} = PhxMediaLibrary.purge_trashed(post)
    assert deletes() == [:bulk]
    refute Enum.any?(paths, &S3.exists?(&1, s3))
  end

  test "more than 1,000 files take more requests", %{prefix: prefix, s3: s3} do
    RecordingS3Client.record_to(self())
    assert :ok = S3.delete_many(for(n <- 1..1_001, do: "#{prefix}/#{n}.txt"), s3)
    assert deletes() == [:bulk, :bulk]
  end

  for {name, response} <- [
        {"refuses bulk requests", {400, "<Error><Code>MalformedXML</Code></Error>"}},
        {"doesn't have bulk requests", {501, "<Error><Code>NotImplemented</Code></Error>"}},
        {"is out of order", {503, "<Error><Code>SlowDown</Code></Error>"}},
        {"fails on one key", {200, "<DeleteResult><Error><Key>a</Key></Error></DeleteResult>"}}
      ] do
    test "a service that #{name} gets single deletes", %{prefix: prefix, s3: s3} do
      Application.put_env(:phx_media_library, RefusingClient, unquote(Macro.escape(response)))
      Application.put_env(:ex_aws, :http_client, RefusingClient)
      paths = for name <- ~w(a b), do: "#{prefix}/#{name}.txt"
      for path <- paths, do: :ok = S3.put(path, "x", s3)
      RecordingS3Client.record_to(self())

      assert :ok = S3.delete_many(paths, s3)
      assert deletes() == [:single, :single]
      refute Enum.any?(paths, &S3.exists?(&1, s3))

      # ExAws would try ten times, for seconds, before giving up on a 5xx.
      {:messages, messages} = Process.info(self(), :messages)
      assert Enum.count(messages, &(&1 == :bulk_attempt)) <= 3
    end
  end
end
