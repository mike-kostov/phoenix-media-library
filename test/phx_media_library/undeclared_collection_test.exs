defmodule PhxMediaLibrary.UndeclaredCollectionTest do
  # Uploads to a collection the model doesn't declare are accepted, without
  # its checks. That is often a typo, so it is logged.
  use PhxMediaLibrary.DataCase, async: false

  import ExUnit.CaptureLog
  import PhxMediaLibrary.Fixtures

  alias PhxMediaLibrary.MediaAdder

  defmodule Memo do
    use Ecto.Schema
    use PhxMediaLibrary.HasMedia

    schema "memos" do
      field(:title, :string)
    end
  end

  @moduletag :db

  setup do
    txt = create_temp_file("notes", "notes.txt")
    on_exit(fn -> File.rm(txt) end)
    # The warning is logged once per name, so each test has its own.
    %{txt: txt, name: :"undeclared_#{System.unique_integer([:positive])}"}
  end

  defp add(model, txt, name),
    do: model |> PhxMediaLibrary.add(txt) |> PhxMediaLibrary.to_collection(name, disk: :memory)

  test "it is logged once, with the declared names", %{txt: txt, name: name} do
    log = capture_log(fn -> assert {:ok, _} = add(create_test_post(), txt, name) end)

    assert log =~ "PhxMediaLibrary.TestPost"
    assert log =~ inspect(to_string(name))
    assert log =~ "images"

    refute capture_log(fn -> assert {:ok, _} = add(create_test_post(), txt, name) end) =~
             to_string(name)
  end

  test "a declared collection logs nothing", %{txt: txt} do
    refute capture_log(fn -> assert {:ok, _} = add(create_test_post(), txt, :documents) end) =~
             "doesn't declare"
  end

  test "a model that declares no collections logs nothing", %{name: name} do
    info = %{filename: "notes.txt", mime_type: "text/plain", size: 5}

    refute capture_log(fn ->
             assert :ok = MediaAdder.validate_file(%Memo{}, name, info, "notes")
           end) =~ "doesn't declare"
  end
end
