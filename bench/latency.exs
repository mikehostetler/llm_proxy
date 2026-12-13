# From llm_proxy: MIX_ENV=test mix run --no-start bench/latency.exs
true = Mix.env() == :test

defmodule MockChat do
  import Plug.Conn
  def init(x), do: x

  def call(conn, counter) do
    {:ok, raw, conn} = read_body(conn)
    %{"model" => "gpt-4o-mini", "messages" => [%{"content" => msg}]} = body = Jason.decode!(raw)
    true = byte_size(msg) > 0
    :counters.add(counter, 1, 1)
    base = %{id: "chatcmpl-test", model: "gpt-4o-mini", created: 1_700_000_000}
    usage = %{prompt_tokens: 10, completion_tokens: 1, total_tokens: 11}

    if body["stream"] do
      conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)

      data = fn delta, reason ->
        "data: " <>
          Jason.encode!(
            Map.merge(base, %{
              object: "chat.completion.chunk",
              choices: [%{index: 0, delta: delta, finish_reason: reason}]
            })
          ) <> "\n\n"
      end

      {:ok, conn} = chunk(conn, data.(%{role: "assistant", content: "hello"}, nil))
      {:ok, conn} = chunk(conn, data.(%{}, "stop") <> "data: [DONE]\n\n")
      conn
    else
      payload =
        Map.merge(base, %{
          object: "chat.completion",
          usage: usage,
          choices: [
            %{index: 0, message: %{role: "assistant", content: "hello"}, finish_reason: "stop"}
          ]
        })

      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(payload))
    end
  end
end

defmodule Trial do
  def query(_, _, _, counter), do: :counters.add(counter, 2, 1)

  def listen(mod, opts) do
    {:ok, _} = Plug.Cowboy.http(mod, opts, ip: {127, 0, 0, 1}, port: 0, ref: mod)
    "http://127.0.0.1:#{:ranch.get_port(mod)}/v1"
  end

  def sample({name, url, key}, body, sse) do
    req =
      Finch.build(
        :post,
        url <> "/chat/completions",
        [{"authorization", "Bearer " <> key}, {"content-type", "application/json"}],
        body
      )

    start = System.monotonic_time(:microsecond)

    {:ok, {status, buf, first}} =
      Finch.stream(req, BenchClient, {nil, "", nil}, fn
        {:status, n}, {_, b, t} ->
          {n, b, t}

        {:data, d}, {n, b, t} ->
          b = b <> d
          {n, b, t || if(String.contains?(b, "hello"), do: System.monotonic_time(:microsecond))}

        _, acc ->
          acc
      end)

    stop = System.monotonic_time(:microsecond)

    if status != 200 or !first,
      do: raise("invalid response #{name} #{status} #{String.slice(buf, 0, 150)}")

    if sse do
      true = String.contains?(buf, "[DONE]")
    else
      %{"choices" => [%{"message" => %{"content" => "hello"}}]} = Jason.decode!(buf)
    end

    if sse, do: first - start, else: stop - start
  end

  def run(paths, counter) do
    n = String.to_integer(System.get_env("SAMPLES", "200"))

    true = n >= 8 and rem(n, 8) == 0

    for round <- 1..3,
        {bytes, sse, workers} <- [
          {128, false, 1},
          {128, true, 1},
          {131_072, false, 1},
          {128, false, 8},
          {128, true, 8}
        ] do
      body =
        Jason.encode!(%{
          model: "gpt-4o-mini",
          messages: [%{role: "user", content: String.duplicate("x", bytes)}],
          stream: sse
        })

      IO.puts("round=#{round} bytes=#{bytes} stream=#{sse} concurrency=#{workers}")
      for path <- paths, _ <- 1..10, do: sample(path, body, sse)
      before_count = :counters.get(counter, 1)

      samples =
        for i <- 1..div(n, workers),
            path <- if(rem(i, 2) == 0, do: paths, else: Enum.reverse(paths)) do
          q = :counters.get(counter, 2)

          vals =
            if workers == 1 do
              [sample(path, body, sse)]
            else
              Task.async_stream(1..workers, fn _ -> sample(path, body, sse) end,
                max_concurrency: workers
              )
              |> Enum.map(fn {:ok, u} -> u end)
            end

          {elem(path, 0), {vals, :counters.get(counter, 2) - q}}
        end

      true = :counters.get(counter, 1) - before_count == length(samples) * workers

      for {k, _, _} <- paths do
        {times, queries} = Keyword.get_values(samples, k) |> Enum.unzip()
        sorted = times |> List.flatten() |> Enum.sort()

        IO.inspect(
          {k, length(sorted), Enum.sum(queries) / n,
           Enum.map([0.5, 0.95, 0.99], fn p ->
             Enum.at(sorted, ceil(length(sorted) * p) - 1) / 1000
           end)}
        )
      end
    end
  end
end

for a <- [:ecto_sqlite3, :plug_cowboy, :finch], do: Application.ensure_all_started(a)
Logger.configure(level: :warning)
alias LLMProxy.Storage.Repo.SQLite

db =
  Path.join(System.tmp_dir!(), "llmbench-#{Base.url_encode64(:crypto.strong_rand_bytes(12))}.db")

# Initialize WAL before the migration pool opens competing connections.
{:ok, connection} = Exqlite.Sqlite3.open(db)
:ok = Exqlite.Sqlite3.execute(connection, "PRAGMA journal_mode=WAL")
:ok = Exqlite.Sqlite3.close(connection)

Application.put_env(:llm_proxy, SQLite, database: db, pool_size: 1, log: false, priv: "priv/repo")
Application.put_env(:llm_proxy, :http_enabled, false)
Application.put_env(:llm_proxy, :outbound_proxy, false)
Application.put_env(:llm_proxy, :master_key, "bench-master")
counter = :counters.new(2, [])
url = Trial.listen(MockChat, counter)

Application.put_env(:llm_proxy, :providers, %{
  "openai" => %{base_url: url, api_keys: "fake-local"}
})

^url = LLMProxy.Config.provider_value("openai", :base_url)

{:ok, _, _} =
  Ecto.Migrator.with_repo(SQLite, fn repo ->
    Ecto.Migrator.run(repo, :up, all: true, log: false)
  end)

Application.put_env(:llm_proxy, SQLite, database: db, pool_size: 8, log: false, priv: "priv/repo")
{:ok, _} = Application.ensure_all_started(:llm_proxy)
proxy = Trial.listen(LLMProxy.HTTP.Router, [])
{:ok, _} = Finch.start_link(name: BenchClient)
{:ok, _, key} = LLMProxy.Storage.create_key("bench", %{allowed_models: ["gpt-4o-mini"]})

{:ok, _, limited} =
  LLMProxy.Storage.create_key("limited", %{
    allowed_models: ["gpt-4o-mini"],
    budget_limits: [LLMProxy.Limit.requests(:minute, 100_000)]
  })

prefix = SQLite.config()[:telemetry_prefix]
:ok = :telemetry.attach(:bench_queries, prefix ++ [:query], &Trial.query/4, counter)

Trial.run(
  [
    {:direct, url, "fake-local"},
    {:key, proxy, key},
    {:limited, proxy, limited}
  ],
  counter
)

IO.puts("errors=0")
Application.stop(:llm_proxy)
for suffix <- ["", "-shm", "-wal"], do: File.rm(db <> suffix)
