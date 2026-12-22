defmodule PhxMediaLibrary.TempFiles do
  @moduledoc false
  # Every temporary file the library writes. They hold what users upload, and
  # the system's temporary folder is often shared, so only the app's own user
  # can read them. Names are random, as integers repeat between the nodes and
  # restarts that share the folder.

  @doc """
  Call `fun` with a new folder that only this user can open. The folder and
  its files are gone afterwards, also when `fun` raises.
  """
  @spec with_dir((String.t() -> result)) :: result | {:error, File.posix()} when result: term()
  def with_dir(fun) when is_function(fun, 1) do
    dir = random_path()

    with :ok <- File.mkdir(dir) do
      try do
        with :ok <- close(dir), do: fun.(dir)
      after
        File.rm_rf(dir)
      end
    end
  end

  # With a loose umask others can write to the folder until the chmod, and a
  # link left there would send the library's files elsewhere.
  defp close(dir) do
    with :ok <- File.chmod(dir, 0o700),
         {:ok, names} <- File.ls(dir),
         do: if(names == [], do: :ok, else: {:error, :eexist})
  end

  @doc """
  Call `fun` with an empty file that only this user can open. When `fun`
  returns `{:ok, _}` the file stays, for the caller to delete. Otherwise, or
  when `fun` raises, throws or exits, it's gone.
  """
  @spec create_file((String.t() -> result)) :: result | {:error, File.posix()}
        when result: {:ok, term()} | {:error, term()}
  def create_file(fun) when is_function(fun, 1) do
    with {:ok, path} <- new_file() do
      try do
        fun.(path)
      catch
        kind, reason ->
          File.rm(path)
          :erlang.raise(kind, reason, __STACKTRACE__)
      else
        {:ok, _} = kept ->
          kept

        error ->
          File.rm(path)
          error
      end
    end
  end

  defp new_file do
    path = random_path()

    # Made in a closed folder, so nobody can open it before the chmod.
    with_dir(fn dir ->
      new = Path.join(dir, "new")

      with :ok <- File.touch(new),
           :ok <- File.chmod(new, 0o600),
           :ok <- File.rename(new, path),
           do: {:ok, path}
    end)
  end

  defp random_path do
    random = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    Path.join(System.tmp_dir!(), "phx_media_#{random}")
  end
end
