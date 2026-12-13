# MIX_ENV=test mix run --no-start bench/cache_key.exs
true = Mix.env() == :test
alias LLMProxy.Cache.Runtime
alias LLMProxy.Protocol.Request
Application.delete_env(:llm_proxy, :cache)
Application.delete_env(:llm_proxy, :guardrails)

for size <- [128, 131_072] do
  {:ok, request} =
    Request.parse(:openai_chat, %{
      "model" => "mock",
      "messages" => [%{"role" => "user", "content" => String.duplicate("x", size)}]
    })

  for {label, fun} <- [
        always: fn -> Runtime.key(request, []) end,
        disabled: fn -> Runtime.key_for_call(request, [], %{capture_content: false}) end
      ] do
    fun.()

    times =
      for _ <- 1..3 do
        {us, :ok} = :timer.tc(fn -> Enum.each(1..500, fn _ -> fun.() end) end)
        us / 500
      end

    IO.inspect({size, label, Enum.at(Enum.sort(times), 1)},
      label: "bytes, mode, median microseconds"
    )
  end
end
