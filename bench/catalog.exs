# MIX_ENV=test mix run --no-start bench/catalog.exs
true = Mix.env() == :test
alias LLMProxy.Catalog
alias LLMProxy.Catalog.Model
alias LLMProxy.Providers.Registry
Application.put_env(:llm_proxy, :public_models, ["model-1", "hidden"])

for count <- [10, 1000] do
  Catalog.load([
    %Model{name: "hidden", hidden: true} | Enum.map(1..count, &%Model{name: "model-#{&1}"})
  ])

  false = Registry.public_model?("hidden")
  true = Registry.public_model?("model-1")

  runs =
    for _ <- 1..3 do
      {time, :ok} =
        :timer.tc(fn ->
          Enum.each(1..200, fn _ -> true = Registry.public_model?("model-1") end)
        end)

      time / 200
    end

  IO.inspect({count, Enum.at(Enum.sort(runs), 1)},
    label: "catalog size, median microseconds per check"
  )
end
