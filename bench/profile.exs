# Run only in a dedicated benchmark VM. Time local functions without copying arguments.
true = Mix.env() == :test

defmodule Stages do
  def time(key, f) do
    start = System.monotonic_time()
    value = f.()
    Process.put(key, Process.get(key, 0) + System.monotonic_time() - start)
    value
  end

  def instrument(file, functions) do
    file
    |> File.read!()
    |> Code.string_to_quoted!()
    |> Macro.prewalk(fn
      {:def, meta, [head, [do: body]]} = node ->
        {name, _, args} =
          case head do
            {:when, _, [signature | _]} -> signature
            signature -> signature
          end

        case functions[{name, length(args || [])}] do
          nil ->
            node

          key ->
            {:def, meta,
             [head, [do: quote(do: Stages.time(unquote(key), fn -> unquote(body) end))]]}
        end

      node ->
        node
    end)
    |> Code.compile_quoted(file)
  end

  def finch([:finch, stage, :stop], %{duration: duration}, _, _), do: Process.put(stage, duration)

  def sql(_, measurements, _, _) do
    for k <- [:queue_time, :query_time, :decode_time], do: Process.put(k, measurements[k] || 0)
  end

  def init(keys), do: keys

  def call(conn, keys) do
    conn = time(:router, fn -> LLMProxy.HTTP.Router.call(conn, []) end)

    :ets.insert(
      :stages,
      {make_ref(),
       Map.new(keys, fn k ->
         {k, Process.get(k, 0) / System.convert_time_unit(1, :microsecond, :native)}
       end)}
    )

    conn
  end

  # Cowboy may deliver the response before the handler stores the sample.
  def await_rows(n) do
    Enum.find(1..1000, fn _ ->
      if :ets.info(:stages, :size) == n do
        true
      else
        Process.sleep(1)
        false
      end
    end) || raise "missing stage timings"
  end

  def report(samples) do
    sorted = Enum.sort(samples)
    {Enum.at(sorted, div(length(sorted), 2)), Enum.at(sorted, div(length(sorted) * 95, 100))}
  end
end

[setup, _] = File.read!("bench/latency.exs") |> String.split("\nTrial.run(")
setup = String.replace(setup, "pool_size: 8,", "pool_size: 4,")

{_, env} = Code.eval_string(setup <> "\n_ = {limited, proxy, key}")
%{url: url, proxy: proxy, key: key, prefix: prefix, counter: counter, db: db} = Map.new(env)

body =
  Jason.encode!(%{
    model: "gpt-4o-mini",
    messages: [%{role: "user", content: String.duplicate("x", 128)}],
    stream: false
  })

paths = [{:direct, url, "fake-local"}, {:key, proxy, key}]
for path <- paths, _ <- 1..20, do: Trial.sample(path, body, false)
before_sql = :counters.get(counter, 2)

times =
  for _ <- 1..300 do
    for path <- paths, do: Trial.sample(path, body, false)
  end

for {label, i} <- [direct: 0, proxy: 1],
    do: IO.inspect({label, Stages.report(Enum.map(times, &Enum.at(&1, i)))})

Code.compiler_options(ignore_module_conflict: true)

files = [
  {"plugs/auth", %{{:call, 2} => :auth}},
  {"plugs/quota_check", %{{:call, 2} => :quota}},
  {"plugs/json_body_parser", %{{:call, 2} => :json}},
  {"providers/registry", %{{:resolve_attempts, 1} => :routing}},
  {"providers/openai_compatible", %{{:call, 4} => :provider}},
  {"http", %{{:new, 1} => :setup, {:send_json, 3} => :send_json}},
  {"providers/http_result", %{{:post, 4} => :post}},
  {"storage/ecto", %{{:account_usage, 3} => :billing}},
  {"pricing", %{{:calculate_cost, 3} => :pricing}},
  {"schemas/usage_log", %{{:changeset, 2} => :changeset}}
]

for {file, fns} <- files, do: Stages.instrument("lib/llm_proxy/" <> file <> ".ex", fns)

keys =
  [:router, :request, :queue, :send, :recv, :queue_time, :query_time, :decode_time] ++
    Enum.flat_map(files, fn {_, fns} -> Map.values(fns) end)

:ets.new(:stages, [:named_table, :public])

for stage <- [:request, :queue, :send, :recv],
    do: :telemetry.attach({:timing, stage}, [:finch, stage, :stop], &Stages.finch/4, nil)

:telemetry.attach(:timing, prefix ++ [:query], &Stages.sql/4, nil)
profile = {:profile, Trial.listen(Stages, keys), key}
for _ <- 1..20, do: Trial.sample(profile, body, false)
Stages.await_rows(20)
:ets.delete_all_objects(:stages)
for _ <- 1..300, do: Trial.sample(profile, body, false)
Stages.await_rows(300)
rows = :ets.tab2list(:stages)
300 = length(rows)
for k <- keys, do: IO.inspect({k, Stages.report(for {_, m} <- rows, do: m[k])})

for {stage, children} <- [
      router: [:provider, :billing, :pricing, :json, :auth, :quota, :routing, :send_json],
      provider: [:request],
      billing: [:queue_time, :query_time, :decode_time]
    ] do
  remaining = for {_, m} <- rows, do: m[stage] - Enum.sum(Enum.map(children, &m[&1]))
  IO.inspect({stage, :remaining, Stages.report(remaining)})
end

620 = :counters.get(counter, 2) - before_sql
960 = :counters.get(counter, 1)
Application.stop(:llm_proxy)
for suffix <- ["", "-shm", "-wal"], do: File.rm(db <> suffix)
