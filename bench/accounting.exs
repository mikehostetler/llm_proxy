# MIX_ENV=test mix run --no-start bench/accounting.exs
true = Mix.env() == :test
Logger.configure(level: :warning)
alias LLMProxy.Storage
alias LLMProxy.Storage.Repo.{SQLite, QuackDB}

db =
  Path.join(
    System.tmp_dir!(),
    "accounting-#{Base.url_encode64(:crypto.strong_rand_bytes(12))}.db"
  )

repo =
  case System.argv() do
    [] ->
      {:ok, _} = Application.ensure_all_started(:ecto_sqlite3)
      {:ok, connection} = Exqlite.Sqlite3.open(db)
      :ok = Exqlite.Sqlite3.execute(connection, "PRAGMA journal_mode=WAL")
      :ok = Exqlite.Sqlite3.close(connection)

      Application.put_env(:llm_proxy, SQLite,
        database: db,
        pool_size: 4,
        log: false,
        priv: "priv/repo"
      )

      SQLite

    ["postgres"] ->
      defmodule BenchPostgres do
        use Ecto.Repo, otp_app: :llm_proxy, adapter: Ecto.Adapters.Postgres
      end

      "/" <> _ = socket = System.fetch_env!("PGHOST")
      "llmbench_" <> _ = database = System.fetch_env!("PGDATABASE")

      Application.put_env(:llm_proxy, BenchPostgres,
        socket_dir: socket,
        database: database,
        username: System.fetch_env!("PGUSER"),
        port: String.to_integer(System.get_env("PGPORT", "5432")),
        pool_size: 4,
        log: false,
        priv: "priv/repo"
      )

      BenchPostgres

    ["quackdb"] ->
      {:ok, _} = Application.ensure_all_started(:quackdb)
      {:ok, socket} = :gen_tcp.listen(0, [:inet6, ip: {0, 0, 0, 0, 0, 0, 0, 1}])
      {:ok, port} = :inet.port(socket)
      :ok = :gen_tcp.close(socket)

      Application.put_env(:llm_proxy, :quackdb_server,
        duckdb: :managed,
        database: db,
        endpoint: "quack:localhost:#{port}",
        install_quack?: false
      )

      Application.put_env(:llm_proxy, QuackDB, log: false, priv: "priv/repo")
      QuackDB
  end

Application.put_env(:llm_proxy, :repo, repo)
Application.put_env(:llm_proxy, :providers, %{})
Application.put_env(:llm_proxy, :http_enabled, false)

if repo == BenchPostgres do
  {:ok, _} = Application.ensure_all_started(:ecto_sql)
  {:ok, _} = Application.ensure_all_started(:postgrex)
  {:ok, _} = repo.start_link()
  %{rows: [[nil]]} = repo.query!("SELECT to_regclass('api_keys')::text")
end

:ok = LLMProxy.ReleaseTasks.migrate()
{:ok, _} = Application.ensure_all_started(:llm_proxy)
IO.inspect({repo, repo.config()[:pool_size]}, label: "repo and connections")

defmodule QueryCount do
  def inc(_, _, %{query: "SELECT epoch FROM llm_proxy_credential_epoch" <> _}, _), do: :ok
  def inc(_, _, _, counter), do: :counters.add(counter, 1, 1)
end

queries = :counters.new(1, [])

:ok =
  :telemetry.attach(
    :selection,
    repo.config()[:telemetry_prefix] ++ [:query],
    &QueryCount.inc/4,
    queries
  )

alias LLMProxy.Accounting.UsageTracking
alias LLMProxy.Schemas.UsageLog
alias LLMProxy.Usage
import Ecto.Query
{:ok, key, raw} = Storage.create_key("bench")

if repo == BenchPostgres do
  alias LLMProxy.TokenPool.{Cache, Server}
  {:ok, token} = Storage.add_token("example", "api-key", "old")

  true =
    Enum.any?(1..200, fn _ ->
      Process.sleep(10)
      Cache.readable?()
    end)

  %{id: id} = Storage.authenticate(raw)
  {:ok, %{token: "old"}} = Server.pick_token("example")
  count = :counters.get(queries, 1)
  %{id: ^id} = Storage.authenticate(raw)
  {:ok, %{token: "old"}} = Server.pick_token("example")
  ^count = :counters.get(queries, 1)

  :ok = :sys.suspend(Server)

  try do
    repo.query!("UPDATE api_keys SET enabled=false WHERE id=$1", [id])
    false = Cache.readable?()
    nil = Storage.authenticate(raw)
    repo.query!("UPDATE provider_tokens SET token='new' WHERE id=$1", [token.id])
    {:ok, %{token: "new"}} = Server.pick_token("example")
  after
    :sys.resume(Server)
  end

  {:ok, _} = Storage.set_key_enabled(id, true)

  {:error, :undo} =
    repo.transaction(fn ->
      repo.query!("UPDATE api_keys SET enabled=false WHERE id=$1", [id])
      nil = Storage.authenticate(raw)
      repo.rollback(:undo)
    end)

  %{id: ^id} = Storage.authenticate(raw)
  IO.puts("warm reads, lease expiry, rotation and rollback verified")
end

usage = Usage.new(10, 2, 3, 4)
run = fn -> :ok = UsageTracking.track_usage(key, "gpt-4o-mini", usage, %{provider: "openai"}) end
before = :counters.get(queries, 1)
run.()

IO.inspect(:counters.get(queries, 1) - before,
  label: "SQL events including transaction boundaries"
)

n = 320

for workers <- [1, 8] do
  samples =
    for _ <- 1..5 do
      {us, :ok} =
        :timer.tc(fn ->
          1..workers
          |> Task.async_stream(
            fn _ ->
              Enum.each(1..div(n, workers), fn _ -> run.() end)
            end,
            max_concurrency: workers,
            timeout: 30_000
          )
          |> Enum.each(fn {:ok, :ok} -> :ok end)
        end)

      us / n
    end

  IO.inspect({workers, Enum.at(Enum.sort(samples), 2)}, label: "workers and median us per bill")
end

total = 1 + n * 10
key = Storage.find_key(raw)

{^total, input, output, read, write, cost} =
  repo.one(
    from(u in UsageLog,
      select:
        {count(u.id), sum(u.input_tokens), sum(u.output_tokens), sum(u.cache_read_tokens),
         sum(u.cache_write_tokens), sum(u.cost_usd)}
    )
  )

true =
  [key.input_tokens, key.output_tokens, key.cache_read_tokens, key.cache_write_tokens] == [
    input,
    output,
    read,
    write
  ]

true = [input, output, read, write] == Enum.map([10, 2, 3, 4], &(&1 * total))
expected = LLMProxy.Pricing.calculate_cost("gpt-4o-mini", usage, "openai") * total
true = expected > 0 and abs(cost - expected) < 1.0e-9
true = abs(key.total_spend_usd - cost) < 1.0e-9
IO.inspect({total, cost}, label: "verified rows and USD")
# Validation fails after the counter update in the transaction path.
assertion = %{
  key_id: key.id,
  model: "",
  input_tokens: 1,
  output_tokens: 1,
  cache_read_tokens: 1,
  cache_write_tokens: 1,
  cost_usd: 1.0,
  timestamp: DateTime.utc_now()
}

{:error, _} = Storage.account_usage(key, assertion)

if repo == BenchPostgres do
  # Force a database error on the INSERT after the UPDATE has run.
  {:error, %Postgrex.Error{}} =
    Storage.account_usage(key, %{assertion | model: String.duplicate("x", 256)})

  fields =
    Map.merge(assertion, %{
      model: "demo",
      tags: ["tag"],
      metadata: %{"id" => "O'Neil"},
      duration_ms: 4,
      ttft_ms: 2,
      provider: "demo"
    })

  {:error, :undo} =
    repo.transaction(fn ->
      {:ok, row} = Storage.account_usage(key, fields)
      saved = repo.get!(UsageLog, row.id)
      true = Map.take(saved, Map.keys(fields) -- [:timestamp]) == Map.delete(fields, :timestamp)
      true = saved.timestamp == DateTime.truncate(fields.timestamp, :second)
      repo.rollback(:undo)
    end)

  missing = Ecto.UUID.generate()

  {:error, :missing_key} =
    Storage.account_usage(%{key | id: missing}, %{assertion | model: "missing", key_id: missing})
end

^total = repo.aggregate(UsageLog, :count)
true = Storage.find_key(raw).total_spend_usd == key.total_spend_usd

:ok = Application.stop(:llm_proxy)

if repo == BenchPostgres do
  :ok = repo.stop()
  {:ok, _} = repo.start_link()
end

{:ok, _} = Application.ensure_all_started(:llm_proxy)
^total = repo.aggregate(UsageLog, :count)
reopened = Storage.find_key(raw)

true =
  [input, output, read, write] == [
    reopened.input_tokens,
    reopened.output_tokens,
    reopened.cache_read_tokens,
    reopened.cache_write_tokens
  ]

true = abs(reopened.total_spend_usd - cost) < 1.0e-9
:ok = Application.stop(:llm_proxy)
if repo == BenchPostgres, do: repo.stop()
IO.puts("rollback and reopen verified, measured=3200 errors=0")
for suffix <- ["", "-wal", "-shm", ".wal"], do: File.rm(db <> suffix)
