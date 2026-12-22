defmodule PhxMediaLibrary.StorageWrapper do
  @moduledoc false
  # Wraps a storage adapter to automatically pass config and emit Telemetry events.

  alias PhxMediaLibrary.Telemetry

  require Logger

  defstruct [:adapter, :config]

  # `opts` go to the adapter with the disk's own, as `:content_type`.
  def put(%__MODULE__{adapter: adapter, config: config}, path, content, opts \\ []) do
    Telemetry.span(
      [:phx_media_library, :storage],
      %{operation: :put, path: path, adapter: adapter},
      fn ->
        result = adapter.put(path, content, Keyword.merge(config, opts))
        {result, %{operation: :put, path: path, adapter: adapter}}
      end
    )
  end

  def get(%__MODULE__{adapter: adapter, config: config}, path) do
    Telemetry.span(
      [:phx_media_library, :storage],
      %{operation: :get, path: path, adapter: adapter},
      fn ->
        result = adapter.get(path, config)
        {result, %{operation: :get, path: path, adapter: adapter}}
      end
    )
  end

  def delete(%__MODULE__{adapter: adapter, config: config}, path) do
    Telemetry.span(
      [:phx_media_library, :storage],
      %{operation: :delete, path: path, adapter: adapter},
      fn ->
        result = adapter.delete(path, config)
        {result, %{operation: :delete, path: path, adapter: adapter}}
      end
    )
  end

  # Several files at once where the adapter can (delete_many/2), else one by
  # one. Every path is tried. Callers go on when files stay behind, as their
  # record is gone or changed, so those are logged here.
  def delete_many(%__MODULE__{} = storage, paths) do
    with {:error, failed} = error <- do_delete_many(storage, paths) do
      Logger.warning(
        "[PhxMediaLibrary] files could not be deleted and are still in storage " <>
          "(#{length(failed)}): #{Enum.map_join(Enum.take(failed, 20), ", ", &describe_failure/1)}" <>
          if(length(failed) > 20, do: ", ...", else: "")
      )

      error
    end
  end

  defp describe_failure({path, reason}), do: "#{path} (#{inspect(reason, limit: 10)})"

  defp do_delete_many(_storage, []), do: :ok

  defp do_delete_many(%__MODULE__{adapter: adapter, config: config} = storage, paths) do
    Code.ensure_loaded(adapter)

    if length(paths) > 1 and function_exported?(adapter, :delete_many, 2) do
      # `path` is in every storage event, so handlers can rely on it.
      metadata = %{operation: :delete_many, path: hd(paths), paths: paths, adapter: adapter}

      Telemetry.span([:phx_media_library, :storage], metadata, fn ->
        {adapter.delete_many(paths, config), metadata}
      end)
    else
      failed =
        for path <- paths, {:error, reason} <- [delete(storage, path)], do: {path, reason}

      if failed == [], do: :ok, else: {:error, failed}
    end
  end

  def exists?(%__MODULE__{adapter: adapter, config: config}, path) do
    Telemetry.span(
      [:phx_media_library, :storage],
      %{operation: :exists?, path: path, adapter: adapter},
      fn ->
        result = adapter.exists?(path, config)
        {result, %{operation: :exists?, path: path, adapter: adapter}}
      end
    )
  end

  # Size and first bytes of a stored object; adapters without stat/3 fall
  # back to reading the whole object.
  def stat(%__MODULE__{adapter: adapter, config: config}, path, header_bytes) do
    Code.ensure_loaded(adapter)

    if function_exported?(adapter, :stat, 3) do
      adapter.stat(path, header_bytes, config)
    else
      with {:ok, content} <- adapter.get(path, config) do
        size = byte_size(content)
        {:ok, %{size: size, header: binary_part(content, 0, min(size, header_bytes))}}
      end
    end
  end

  def url(%__MODULE__{adapter: adapter, config: config}, path, opts \\ []) do
    adapter.url(path, Keyword.merge(config, opts))
  end

  @doc """
  Sign a direct client-to-storage upload.

  Returns `{:ok, presigned_upload}`, or `{:error, :not_supported}` if the
  adapter can't sign uploads.
  """
  def presigned_upload(%__MODULE__{adapter: adapter, config: config}, path, presigned_opts) do
    Code.ensure_loaded(adapter)

    if function_exported?(adapter, :presigned_upload, 3) do
      span(:presigned_upload, path, adapter, fn ->
        adapter.presigned_upload(path, presigned_opts, config)
      end)
    else
      {:error, :not_supported}
    end
  end

  defp span(operation, path, adapter, fun) do
    metadata = %{operation: operation, path: path, adapter: adapter}
    Telemetry.span([:phx_media_library, :storage], metadata, fn -> {fun.(), metadata} end)
  end
end
