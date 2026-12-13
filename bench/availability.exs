# MIX_ENV=test mix run --no-start bench/availability.exs
true = Mix.env() == :test
alias LLMProxy.ProviderUsage
alias LLMProxy.ProviderUsage.{Server, Snapshot}
{:ok, pid} = Server.start_link(auto_refresh: false)

for size <- [1, 100, 1000] do
  now = DateTime.utc_now()

  snapshots =
    Map.new(1..size, fn id ->
      {id,
       %Snapshot{
         token_id: id,
         provider_label: "mock",
         account_label: "test",
         availability: :unavailable,
         state: :fresh,
         refreshed_at: now
       }}
    end)

  :sys.replace_state(pid, &Server.State.put_snapshots(&1, snapshots))
  false = ProviderUsage.token_available?(size)

  n = 10_000

  checks = [
    server: fn ->
      at = DateTime.utc_now()
      snapshot = if Process.whereis(Server), do: Server.snapshot(size)
      ProviderUsage.available_snapshot?(snapshot, at)
    end,
    ets: fn -> ProviderUsage.token_available?(size) end
  ]

  runs =
    for i <- 1..7, {name, check} <- if(rem(i, 2) == 1, do: checks, else: Enum.reverse(checks)) do
      {:reductions, r0} = Process.info(pid, :reductions)

      {time, :ok} =
        :timer.tc(fn ->
          Enum.each(1..n, fn _ -> false = check.() end)
        end)

      {:reductions, r1} = Process.info(pid, :reductions)
      {name, time / n, (r1 - r0) / n}
    end

  for {name, _} <- checks do
    samples = for {^name, us, reductions} <- runs, do: {us, reductions}

    IO.inspect({size, name, Enum.at(Enum.sort(samples), 3)},
      label: "accounts, method, median microseconds and server reductions per check"
    )
  end
end
