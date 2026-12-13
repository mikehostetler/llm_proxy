defmodule LLMProxy.Storage.Repo do
  @moduledoc """
  Facade for the configured LLMProxy Ecto repo.

  Application code calls this module instead of concrete repo modules so local
  SQLite storage, production QuackDB storage, and host-provided repos share one
  internal storage boundary.
  """

  alias LLMProxy.Schemas.{ApiKey, ProviderToken, ProviderTokenCooldown}
  alias LLMProxy.TokenPool.Cache

  def configured do
    repo = LLMProxy.Config.repo()

    if repo == LLMProxy.Storage.Repo.SQLite and
         not Code.ensure_loaded?(LLMProxy.Storage.Repo.SQLite) do
      raise """
      LLMProxy is configured to use the bundled SQLite repo, but ecto_sqlite3 is not available.

      Either add {:ecto_sqlite3, \"~> 0.17\"} to your dependencies for standalone SQLite storage,
      or configure LLMProxy to use your host repo:

          config :llm_proxy, repo: MyApp.Repo
      """
    end

    repo
  end

  def bundled?, do: configured() in [LLMProxy.Storage.Repo.SQLite, LLMProxy.Storage.Repo.QuackDB]

  def shared_postgres? do
    repo = configured()

    LLMProxy.Config.storage() == LLMProxy.Storage.Ecto and
      function_exported?(repo, :__adapter__, 0) and repo.__adapter__() == Ecto.Adapters.Postgres
  end

  def adapter, do: configured().__adapter__()
  def config, do: configured().config()

  def aggregate(queryable, aggregate, field, opts \\ []),
    do: configured().aggregate(queryable, aggregate, field, opts)

  def all(queryable, opts \\ []), do: configured().all(queryable, opts)

  def delete(struct, opts \\ []),
    do: write(struct, fn -> configured().delete(struct, opts) end)

  def delete_all(queryable, opts \\ []),
    do: write(queryable, fn -> configured().delete_all(queryable, opts) end)

  def get(queryable, id, opts \\ []), do: configured().get(queryable, id, opts)
  def get_by(queryable, clauses, opts \\ []), do: configured().get_by(queryable, clauses, opts)

  def insert(changeset, opts \\ []),
    do: write(changeset, fn -> configured().insert(changeset, opts) end)

  def one(queryable, opts \\ []), do: configured().one(queryable, opts)
  def query(sql, params \\ [], opts \\ []), do: configured().query(sql, params, opts)
  def rollback(value), do: configured().rollback(value)
  def transaction(fun_or_multi, opts \\ []), do: configured().transaction(fun_or_multi, opts)

  def update(changeset, opts \\ []),
    do: write(changeset, fn -> configured().update(changeset, opts) end)

  def update_all(queryable, updates, opts \\ []),
    do: write(queryable, fn -> configured().update_all(queryable, updates, opts) end)

  # Admin changesets and bulk edits can bypass the higher-level storage API.
  defp write(%Ecto.Changeset{data: data}, fun), do: write(data, fun)
  defp write(%Ecto.Query{from: %{source: {_, schema}}}, fun), do: write(schema, fun)
  defp write(%schema{}, fun), do: write(schema, fun)

  defp write(schema, fun) when schema in [ProviderToken, ProviderTokenCooldown],
    do: Cache.write(fun)

  defp write(ApiKey, fun), do: Cache.write(:keys, fun)
  defp write(_, fun), do: fun.()
end
