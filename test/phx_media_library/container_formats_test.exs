defmodule PhxMediaLibrary.ContainerFormatsTest do
  @moduledoc "Formats kept in a container, such as a ZIP, are stored as what they are."

  use PhxMediaLibrary.DataCase, async: false

  alias PhxMediaLibrary.{Config, Fixtures, StorageWrapper}
  alias PhxMediaLibrary.TestRepo, as: Repo

  @moduletag :db

  @docx "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
  @xlsx "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
  @xls "application/vnd.ms-excel"

  @zip <<"PK", 3, 4, 20, 0, 0::800>>
  @compound <<0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, 0::800>>
  @webm <<0x1A, 0x45, 0xDF, 0xA3, 0x9F, 0x42, 0x86, 0x81, 1, 0x42, 0x82, 0x84, "webm", 0::800>>
  @matroska <<0x1A, 0x45, 0xDF, 0xA3, 0xA3, 0x42, 0x82, 0x88, "matroska", 0::800>>
  @ogg <<"OggS", 0::800>>

  setup do
    %{post: Repo.insert!(%PhxMediaLibrary.TestPost{id: Ecto.UUID.generate(), title: "Post"})}
  end

  defp add(post, collection, name, content) do
    path = Fixtures.create_temp_file(content, name)

    post
    |> PhxMediaLibrary.add(path)
    |> PhxMediaLibrary.using_filename(name)
    |> PhxMediaLibrary.to_collection(collection, disk: :memory)
  end

  for {name, content, type} <- [
        {"a.xlsx", @zip, @xlsx},
        {"a.docx", @zip, @docx},
        {"a.odt", @zip, "application/vnd.oasis.opendocument.text"},
        {"a.epub", @zip, "application/epub+zip"},
        {"A.XLSX", @zip, @xlsx},
        {"a.zip", @zip, "application/zip"},
        {"a.xls", @compound, @xls},
        {"a.ppt", @compound, "application/vnd.ms-powerpoint"},
        {"a.doc", @compound, "application/msword"},
        {"a.webm", @webm, "video/webm"},
        {"a.weba", @webm, "audio/webm"},
        {"a.mkv", @matroska, "video/x-matroska"},
        {"a.opus", @ogg, "audio/opus"},
        {"a.ogg", @ogg, "audio/ogg"}
      ] do
    test "#{name} is stored as #{type}", %{post: post} do
      assert {:ok, media} = add(post, :documents_of_any_type, unquote(name), unquote(content))
      assert media.mime_type == unquote(type)
    end
  end

  # :spreadsheets accepts .xlsx and .xls, :clips .mp4 and .webm.
  test "accepts: takes the exact type", %{post: post} do
    assert {:ok, _} = add(post, :spreadsheets, "prices.xlsx", @zip)
    assert {:ok, _} = add(post, :spreadsheets, "prices.xls", @compound)
    assert {:ok, _} = add(post, :clips, "clip.webm", @webm)
  end

  test "accepts: refuses the other formats of the container", %{post: post} do
    for {name, content, type} <- [
          {"letter.docx", @zip, @docx},
          {"files.zip", @zip, "application/zip"},
          {"letter.doc", @compound, "application/msword"},
          # .xls is no ZIP.
          {"prices.xls", @zip, "application/zip"},
          # Nothing says that these are spreadsheets.
          {"prices", @zip, "application/zip"},
          {"prices.xlsm", @zip, "application/zip"}
        ] do
      assert {:error, {:invalid_mime_type, ^type, _}} = add(post, :spreadsheets, name, content)
    end

    # The file says what it is, whatever its name.
    assert {:error, {:invalid_mime_type, "video/x-matroska", _}} =
             add(post, :clips, "clip.webm", @matroska)
  end

  # What apps had to list before 0.11.1.
  test "accepts: with the container's type takes what is in it", %{post: post} do
    for {name, content} <- [
          {"letter.docx", @zip},
          {"clip.webm", @webm},
          {"voice.opus", @ogg}
        ] do
      assert {:ok, _} = add(post, :containers, name, content)
    end

    assert {:error, {:invalid_mime_type, @xls, _}} = add(post, :word, "prices.xls", @compound)
  end

  # An app may turn the check off to take files that it used to refuse.
  test "accepts: with the container's type and no check of the content", %{post: post} do
    for {name, content} <- [{"prices.xls", @compound}, {"voice.weba", @webm}] do
      assert {:ok, _} = add(post, :unverified_containers, name, content)
    end
  end

  test "verify/3 takes the container's type as the declared one" do
    for {name, content, declared} <- [
          {"a.docx", @zip, "application/zip"},
          {"a.docx", @zip, "application/x-zip-compressed"},
          {"a.docx", @zip, @xlsx},
          {"a.xls", @zip, @xls},
          {"a.xls", @compound, "application/msword"},
          {"a.weba", @webm, "video/webm"},
          {"a.opus", @ogg, "audio/ogg"}
        ] do
      assert PhxMediaLibrary.MimeDetector.verify(content, name, declared) == :ok
    end
  end

  test "another file with an Office name is still refused", %{post: post} do
    for {name, content} <- [
          {"prices.xlsx", <<"MZ", 0::800>>},
          {"prices.xlsx", @compound},
          {"page.html", @zip},
          {"photo.jpg", @compound}
        ] do
      assert {:error, {:content_type_mismatch, _, _}} =
               add(post, :documents_of_any_type, name, content)
    end
  end

  test "a file sent straight to storage", %{post: post} do
    path = "posts/#{post.id}/#{Ecto.UUID.generate()}/prices.xlsx"
    :ok = :memory |> Config.storage_adapter() |> StorageWrapper.put(path, @zip)

    assert {:ok, %{mime_type: @xlsx}} =
             PhxMediaLibrary.complete_external_upload(post, :spreadsheets, path,
               disk: :memory,
               filename: "prices.xlsx"
             )
  end
end
