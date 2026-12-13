# MIX_ENV=test mix run --no-start bench/memory.exs
true = Mix.env() == :test

defmodule MemoryBench do
  use GenServer

  def init(map), do: {:ok, map}
  def handle_call({:put, id, value}, _, map), do: {:reply, :ok, Map.put(map, id, value)}
  def handle_call(id, _, map), do: {:reply, Map.fetch!(map, id), map}

  def measure(workers, n, operation) do
    samples =
      for _ <- 1..5 do
        {us, _} =
          :timer.tc(fn ->
            1..workers
            |> Task.async_stream(
              fn _ ->
                Enum.each(1..div(n, workers), operation)
              end,
              max_concurrency: workers,
              timeout: 30_000
            )
            |> Enum.each(fn {:ok, :ok} -> :ok end)
          end)

        us * 1000 / n
      end

    Enum.at(Enum.sort(samples), 2)
  end
end

alias LLMProxy.ProviderUsage.Snapshot
now = DateTime.utc_now()

map =
  Map.new(1..1000, fn id ->
    {id,
     %Snapshot{
       token_id: id,
       provider_label: "mock",
       account_label: "fake",
       availability: :unavailable,
       state: :fresh,
       refreshed_at: now
     }}
  end)

{:ok, server} = GenServer.start_link(MemoryBench, map)
table = :ets.new(:memory_bench, [:set, :public, read_concurrency: true])
true = :ets.insert(table, Map.to_list(map))
key = {MemoryBench, make_ref()}
:persistent_term.put(key, map)

try do
  for {label, read, write} <- [
        {:server, fn id -> GenServer.call(server, id) end,
         fn value -> GenServer.call(server, {:put, 1, value}) end},
        {:ets, fn id -> :ets.lookup_element(table, id, 2) end,
         fn value -> :ets.insert(table, {1, value}) end},
        {:persistent_term, fn id -> Map.fetch!(:persistent_term.get(key), id) end,
         fn value -> :persistent_term.put(key, Map.put(map, 1, value)) end}
      ] do
    for workers <- [1, 16] do
      ns =
        MemoryBench.measure(workers, 32_000, fn i ->
          id = rem(i, 1000) + 1
          %Snapshot{token_id: ^id} = read.(id)
        end)

      IO.inspect({label, workers, ns}, label: "read, workers, ns per completed lookup")
    end

    ns =
      MemoryBench.measure(1, 100, fn i ->
        write.(%{map[1] | account_label: Integer.to_string(i)})
      end)

    IO.inspect({label, ns}, label: "one writer, ns per update")
  end
after
  :persistent_term.erase(key)
  :ets.delete(table)
  GenServer.stop(server)
end
