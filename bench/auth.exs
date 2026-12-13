# MIX_ENV=test mix run --no-start bench/auth.exs
true = Mix.env() == :test
Logger.configure(level: :warning)
{:ok, _} = Application.ensure_all_started(:ecto_sqlite3)
alias LLMProxy.Storage
alias LLMProxy.Storage.Repo.SQLite
alias LLMProxy.TokenPool.Server
db = Path.join(System.tmp_dir!(), "auth-#{Base.url_encode64(:crypto.strong_rand_bytes(12))}.db")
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

alias LLMProxy.Plugs.Auth
{:ok, key, raw} = Storage.create_key("bench", %{allowed_models: ["gpt-4o-mini"]})
conn = Plug.Test.conn(:get, "/") |> Plug.Conn.put_req_header("authorization", "Bearer " <> raw)
id = key.id

check = fn ->
  %{halted: false, assigns: %{api_key: %{id: ^id}}} = Auth.call(conn, [])
  :ok
end

q = :counters.get(queries, 1)
check.()
IO.inspect(:counters.get(queries, 1) - q, label: "cold SQL")
:ok = :sys.statistics(pid, true)
q = :counters.get(queries, 1)
for _ <- 1..20, do: check.()
{:ok, stats} = :sys.statistics(pid, :get)
:ok = :sys.statistics(pid, false)

IO.inspect({(:counters.get(queries, 1) - q) / 20, stats[:messages_in] / 20},
  label: "SQL and pool messages per warm auth"
)

n = 1600

for workers <- [1, 16] do
  samples =
    for _ <- 1..7 do
      {us, :ok} =
        :timer.tc(fn ->
          1..workers
          |> Task.async_stream(
            fn _ ->
              Enum.each(1..div(n, workers), fn _ -> check.() end)
            end, max_concurrency: workers, timeout: 30_000)
          |> Enum.each(fn {:ok, :ok} -> :ok end)
        end)

      us / n
    end

  IO.inspect({workers, Enum.at(Enum.sort(samples), 3)}, label: "workers and median us per auth")
end

IO.puts("measured=22400 errors=0")
SQLite.stop()
for suffix <- ["", "-wal", "-shm"], do: File.rm(db <> suffix)
