alias LLMProxy.Stream.Event

payload = %{"choices" => [%{"delta" => %{"content" => "hello"}, "finish_reason" => nil}]}
wire = %{data: Jason.encode!(payload)}
n = 100_000

for {label, make} <- [
      map: fn -> Event.from_openai_map(payload) end,
      sse: fn -> Event.from_openai_sse(wire) end
    ] do
  samples =
    for _ <- 1..7 do
      :erlang.garbage_collect()
      {:reductions, start} = Process.info(self(), :reductions)

      {us, :ok} =
        :timer.tc(fn ->
          Enum.each(1..n, fn _ ->
            %Event{kind: :content, data: ^payload} = make.()
          end)
        end)

      {:reductions, finish} = Process.info(self(), :reductions)
      {us * 1000 / n, (finish - start) / n}
    end

  median = fn xs -> Enum.at(Enum.sort(xs), 3) end
  {times, work} = Enum.unzip(samples)

  IO.inspect({label, median.(times), median.(work)},
    label: "scenario, ns/event, reductions/event"
  )
end
