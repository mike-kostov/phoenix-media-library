defmodule PhxMediaLibrary.InstallSnippetsTest do
  use ExUnit.Case, async: true

  # An app that follows an older snippet can't resolve its dependencies.
  test "docs and messages ask for the version of :image that mix.exs requires" do
    {:image, requirement, _opts} = List.keyfind(Mix.Project.config()[:deps], :image, 0)
    files = ["README.md", "guides/getting-started.md" | Path.wildcard("lib/**/*.ex")]

    snippets =
      for file <- files,
          [_, version] <- Regex.scan(~r/\{:image, \\?"([^"\\]+)/, File.read!(file)),
          do: {file, version}

    assert length(snippets) >= 6
    assert Enum.reject(snippets, fn {_file, version} -> version == requirement end) == []
  end
end
