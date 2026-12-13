# MIX_ENV=test mix run --no-start bench/selection.exs
true = Mix.env() == :test
Logger.configure(level: :warning)
{:ok, _} = Application.ensure_all_started(:ecto_sqlite3)
alias LLMProxy.Storage
alias LLMProxy.Storage.Repo.SQLite
alias LLMProxy.TokenPool.Server
db = Path.join(System.tmp_dir!(), "pool-#{Base.url_encode64(:crypto.strong_rand_bytes(12))}.db")
{:ok, connection} = Exqlite.Sqlite3.open(db)
:ok = Exqlite.Sqlite3.execute(connection, "PRAGMA journal_mode=WAL")
:ok = Exqlite.Sqlite3.close(connection)
Application.put_env(:llm_proxy, SQLite, database: db, pool_size: 2, log: false, priv: "priv/repo")
{:ok, _} = SQLite.start_link()
^db = SQLite.config()[:database]
Ecto.Migrator.run(SQLite, :up, all: true, log: false)
{:ok, pid} = Server.start_link([])

defmodule QueryCount do
  def inc(_, _, _, counter), do: :counters.add(counter, 1, 1)
end

queries = :counters.new(1, [])

:ok =
  :telemetry.attach(
    :selection,
    SQLite.config()[:telemetry_prefix] ++ [:query],
    &QueryCount.inc/4,
    queries
  )

for count <- [1, 32] do
  provider = "pool-#{count}"
  for i <- 1..count, do: {:ok, _} = Storage.add_token(provider, "api-key", "synthetic-#{i}")

  for workers <- [1, 16] do
    pick = fn i -> {:ok, _} = Server.pick_token(provider, to_string(i), "example-model") end
    Enum.each(1..20, pick)

    :ok = :sys.statistics(pid, true)
    before_count = :counters.get(queries, 1)
    Enum.each(1..20, pick)
    {:ok, stats} = :sys.statistics(pid, :get)
    :ok = :sys.statistics(pid, false)

    IO.inspect({(:counters.get(queries, 1) - before_count) / 20, stats[:messages_in] / 20},
      label: "queries and pool messages per warm selection"
    )

    runs =
      for _ <- 1..5 do
        {:reductions, start} = Process.info(pid, :reductions)

        {us, _} =
          :timer.tc(fn ->
            if workers == 1 do
              Enum.each(1..320, pick)
            else
              1..workers
              |> Task.async_stream(fn i -> Enum.each(1..20, fn _ -> pick.(i) end) end,
                max_concurrency: workers
              )
              |> Enum.each(fn {:ok, :ok} -> :ok end)
            end
          end)

        {:reductions, stop} = Process.info(pid, :reductions)
        {us / 320, (stop - start) / 320}
      end

    IO.inspect({count, workers, Enum.at(Enum.sort(runs), 2)},
      label: "tokens, workers, median elapsed us and server reductions per selection"
    )
  end
end

IO.puts("measured=6400 errors=0")
SQLite.stop()
for suffix <- ["", "-wal", "-shm"], do: File.rm(db <> suffix)
