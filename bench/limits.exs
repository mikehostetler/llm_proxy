# MIX_ENV=test mix run --no-start bench/limits.exs
true = Mix.env() == :test
Logger.configure(level: :warning)
{:ok, _} = Application.ensure_all_started(:ecto_sqlite3)
alias LLMProxy.{Limit, Storage}
alias LLMProxy.Storage.Repo.SQLite
# SQLite migrations need a second connection.
db = Path.join(System.tmp_dir!(), "limits-#{Base.url_encode64(:crypto.strong_rand_bytes(12))}.db")
# Initialize WAL before the migration pool opens competing connections.
{:ok, connection} = Exqlite.Sqlite3.open(db)
:ok = Exqlite.Sqlite3.execute(connection, "PRAGMA journal_mode=WAL")
:ok = Exqlite.Sqlite3.close(connection)

Application.put_env(:llm_proxy, SQLite, database: db, pool_size: 2, log: false, priv: "priv/repo")
{:ok, _} = SQLite.start_link()
Ecto.Migrator.run(SQLite, :up, all: true, log: false)

limits = [
  Limit.requests(:hour, 5000),
  Limit.input_tokens(:hour, 50000),
  Limit.output_tokens(:hour, 50000),
  Limit.cost(:hour, 100)
]

{:ok, key, _} = Storage.create_key("limits", %{budget_limits: limits})

for _ <- 1..10 do
  rows =
    List.duplicate(
      %{
        key_id: key.id,
        timestamp: DateTime.truncate(DateTime.utc_now(), :second),
        model: "mock",
        input_tokens: 10,
        output_tokens: 5,
        cost_usd: 0.001,
        provider: "mock"
      },
      100
    )

  {100, _} = SQLite.insert_all(LLMProxy.Schemas.UsageLog, rows)
end

defmodule Count do
  def query(_, _, _, ref), do: :counters.add(ref, 1, 1)
end

ref = :counters.new(1, [])

:ok =
  :telemetry.attach(
    :limit_queries,
    SQLite.config()[:telemetry_prefix] ++ [:query],
    &Count.query/4,
    ref
  )

for count <- [1, 4] do
  k = %{key | budget_limits: Enum.take(limits, count)}
  :ok = Limit.check(k)

  runs =
    for _ <- 1..3 do
      :counters.put(ref, 1, 0)
      {us, :ok} = :timer.tc(fn -> Enum.each(1..50, fn _ -> :ok = Limit.check(k) end) end)
      {us / 50, :counters.get(ref, 1) / 50}
    end

  IO.inspect({count, Enum.at(Enum.sort(runs), 1)},
    label: "limits, median microseconds and queries per check"
  )
end

SQLite.stop()
for suffix <- ["", "-shm", "-wal"], do: File.rm(db <> suffix)
