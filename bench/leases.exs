# MIX_ENV=test mix run --no-start bench/leases.exs
true = Mix.env() == :test
alias LLMProxy.Drain
{:ok, pid} = Drain.start_link()
run = fn -> :done = Drain.track(:request, %{route: :chat}, fn -> :done end) end
run.()
:ok = :sys.statistics(pid, true)
for _ <- 1..100, do: run.()
{:ok, stats} = :sys.statistics(pid, :get)
:ok = :sys.statistics(pid, false)
IO.inspect(stats[:messages_in] / 100, label: "messages per lease")
n = 16_000

for workers <- [1, 16] do
  samples =
    for _ <- 1..7 do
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

      %{active: %{total: 0}} = Drain.status()
      us / n
    end

  IO.inspect({workers, Enum.at(Enum.sort(samples), 3)}, label: "workers and median us per lease")
end

IO.puts("measured=224000 errors=0")
