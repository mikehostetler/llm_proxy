# MIX_ENV=test mix run --no-start bench/breaker.exs
true = Mix.env() == :test
alias LLMProxy.Providers.{Attempt, CircuitBreaker}
{:ok, pid} = CircuitBreaker.start_link([])

attempt = %Attempt{
  provider_name: "mock",
  model: "chat",
  failure_threshold: 2,
  cooldown_ms: 60_000
}

request = fn ->
  true = CircuitBreaker.available?(attempt)
  :ok = CircuitBreaker.success(attempt)
end

request.()
:ok = :sys.statistics(pid, true)
for _ <- 1..100, do: request.()
{:ok, stats} = :sys.statistics(pid, :get)
:ok = :sys.statistics(pid, false)
IO.inspect(stats[:messages_in] / 100, label: "messages per healthy request")

n = 16_000

for workers <- [1, 16] do
  samples =
    for _ <- 1..7 do
      {us, :ok} =
        :timer.tc(fn ->
          1..workers
          |> Task.async_stream(
            fn _ ->
              Enum.each(1..div(n, workers), fn _ -> request.() end)
            end, max_concurrency: workers, timeout: 30_000)
          |> Enum.each(fn {:ok, :ok} -> :ok end)

          %CircuitBreaker{state: :closed, failures: 0} = CircuitBreaker.status(attempt)
          :ok
        end)

      us / n
    end

  IO.inspect({workers, Enum.at(Enum.sort(samples), 3)},
    label: "workers and median us per healthy request"
  )
end

IO.puts("measured=224000 errors=0")
