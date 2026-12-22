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
  # Whether the media's row became visible within `timeout` milliseconds. The
  # uuid is compared too: a move updates an existing row and gives it a new one.
  @spec await_commit(Media.t(), non_neg_integer(), pos_integer()) :: boolean()
  def await_commit(%Media{} = media, timeout \\ @commit_timeout, wait \\ @first_wait) do
    cond do
      visible?(media) ->
        true

      timeout <= 0 ->
        give_up(media, "the transaction that added it rolled back, removed it, or is still open")

      true ->
        wait = min(wait, timeout)
        Process.sleep(wait)
        await_commit(media, timeout - wait, min(wait * 2, @longest_wait))
    end
  rescue
    # The repo stopped answering: it is overloaded or shutting down, or a
    # test that rolled back has ended and closed its sandbox.
    error in [DBConnection.ConnectionError, DBConnection.OwnershipError] ->
      give_up(media, Exception.message(error))
  end

  defp visible?(%Media{id: id, uuid: uuid}),
    do: Config.repo().exists?(from(m in Media, where: m.id == ^id and m.uuid == ^uuid))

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
