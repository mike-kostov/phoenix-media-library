defmodule PhxMediaLibrary.RefusingRepo do
  @moduledoc """
  A Repo for tests: reads go to `PhxMediaLibrary.TestRepo`; every `insert/2`
  and `update/2` returns `{:error, :refused}`, as a constraint or validation
  failure would, so tests can check that callers don't treat it as success.
  """

  alias PhxMediaLibrary.TestRepo

  def insert(_changeset, _opts \\ []), do: {:error, :refused}
  def update(_changeset, _opts \\ []), do: {:error, :refused}

  def transaction(fun, opts \\ []) do
    send(self(), {:transaction, opts})
    TestRepo.transaction(fun, opts)
  end

  def rollback(reason), do: TestRepo.rollback(reason)
  def __adapter__, do: TestRepo.__adapter__()
  def in_transaction?, do: TestRepo.in_transaction?()
  def get(queryable, id, opts \\ []), do: TestRepo.get(queryable, id, opts)
  def get!(queryable, id, opts \\ []), do: TestRepo.get!(queryable, id, opts)
  def reload!(struct, opts \\ []), do: TestRepo.reload!(struct, opts)
  def reload(struct, opts \\ []), do: TestRepo.reload(struct, opts)
  def all(queryable, opts \\ []), do: TestRepo.all(queryable, opts)
  def one(queryable, opts \\ []), do: TestRepo.one(queryable, opts)
  def exists?(queryable, opts \\ []), do: TestRepo.exists?(queryable, opts)
end
