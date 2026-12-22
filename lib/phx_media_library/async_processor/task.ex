defmodule PhxMediaLibrary.AsyncProcessor.Task do
  @moduledoc """
  Default async processor using Task.Supervisor.

  This provides simple async processing without requiring external dependencies.
  Note that tasks are not persisted - if the application crashes, pending
  conversions will be lost.

  For production apps that need reliability, consider using the Oban adapter.

  An upload inside your own `Repo.transaction/2` is not visible to the task
  until the commit, so the task waits for it, up to a minute. Oban has no such
  limit: its job is committed together with the media.

  It is the default; to set it explicitly:

      config :phx_media_library, async_processor: PhxMediaLibrary.AsyncProcessor.Task
  """

  @behaviour PhxMediaLibrary.AsyncProcessor

  import Ecto.Query, only: [from: 2]

  alias PhxMediaLibrary.{Config, Conversions, Media}

  require Logger

  @commit_timeout 60_000
  @first_wait 100
  @longest_wait 2_000

  @impl true
  def process_async(media, conversions) do
    in_transaction? = Config.repo().in_transaction?()

    Task.Supervisor.start_child(
      PhxMediaLibrary.TaskSupervisor,
      fn ->
        if not in_transaction? or await_commit(media),
          do: Conversions.process(media, conversions)
      end
    )

    :ok
  end

  @doc false
  # Whether the media's row became visible within `timeout` milliseconds.
  @spec await_commit(Media.t(), non_neg_integer()) :: boolean()
  def await_commit(%Media{} = media, timeout \\ @commit_timeout),
    do: await_commit(media, System.monotonic_time(:millisecond) + timeout, @first_wait)

  defp await_commit(media, deadline, wait) do
    looked_up = look_up(media)
    left = deadline - System.monotonic_time(:millisecond)

    case looked_up do
      :visible ->
        true

      {:not_yet, _reason} when left > 0 ->
        Process.sleep(min(wait, left))
        await_commit(media, deadline, min(wait * 2, @longest_wait))

      {_not_yet_or_never, reason} ->
        give_up(media, reason)
    end
  end

  # The uuid is compared too: a move updates an existing row and gives it a
  # new one.
  defp look_up(%Media{id: id, uuid: uuid}) do
    if Config.repo().exists?(from(m in Media, where: m.id == ^id and m.uuid == ^uuid)),
      do: :visible,
      else:
        {:not_yet,
         "the transaction that added it rolled back, removed or moved it, or is still open"}
  rescue
    # No free connection right now; there may be one at the next look.
    error in DBConnection.ConnectionError -> {:not_yet, Exception.message(error)}
    # A test that rolled back has ended and closed its sandbox.
    error in DBConnection.OwnershipError -> {:never, Exception.message(error)}
  end

  defp give_up(media, reason) do
    Logger.warning(
      "[PhxMediaLibrary] conversions skipped for media #{inspect(media.id)}: #{reason}. If the " <>
        "media exists, make them with mix phx_media_library.doctor --regenerate --id #{media.id}"
    )

    false
  end

  @impl true
  def process_sync(media, conversions) do
    Conversions.process(media, conversions)
  end
end
