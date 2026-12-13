# MIX_ENV=test mix run --no-start bench/drain.exs
true = Mix.env() == :test
alias LLMProxy.Drain
{:ok, pid} = Drain.start_link()

for active <- [0, 100, 1000] do
  refs =
    for _ <- 1..active//1 do
      {:ok, ref} = Drain.enter()
      ref
    end

  false = Drain.draining?()
  :ok = :sys.statistics(pid, true)
  for _ <- 1..20, do: false = Drain.draining?()
  {:ok, stats} = :sys.statistics(pid, :get)
  :ok = :sys.statistics(pid, false)

  runs =
    for _ <- 1..5 do
      {us, :ok} = :timer.tc(fn -> Enum.each(1..1000, fn _ -> false = Drain.draining?() end) end)
      us / 1000
    end

  IO.inspect({active, Enum.at(Enum.sort(runs), 2), stats[:messages_in] / 20},
    label: "leases, median us/check, server messages/check"
  )

  Enum.each(refs, &Drain.leave/1)
end

IO.puts("measured=15000 errors=0")
