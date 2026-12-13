defmodule LLMProxy.TokenPool.Auth do
  @moduledoc false

  alias LLMProxy.Schemas.ApiKey
  alias LLMProxy.Storage.Repo
  alias LLMProxy.TokenPool.Server

  def init do
    :ets.new(__MODULE__, [:named_table, :set, :protected, read_concurrency: true])
  end

  def lookup(hash) do
    case :ets.lookup(__MODULE__, hash) do
      [{_, policy}] -> policy
      [] -> GenServer.call(Server, {:authenticate, hash})
    end
  end

  # Only the pool owner fills the table. A key edit cannot race a cold load.
  def load(hash) do
    case :ets.lookup(__MODULE__, hash) do
      [{_, policy}] -> policy
      [] -> cache(Repo.get_by(ApiKey, hash: hash, enabled: true))
    end
  end

  # Lifetime budgets depend on the current total. Never cache that decision.
  defp cache(%ApiKey{max_budget_usd: nil, __meta__: %{prefix: nil}} = key) do
    policy =
      key
      |> Map.from_struct()
      |> Map.drop([
        :__meta__,
        :hash,
        :input_tokens,
        :output_tokens,
        :cache_read_tokens,
        :cache_write_tokens,
        :total_spend_usd
      ])

    :ets.insert(__MODULE__, {key.hash, policy})
    policy
  end

  defp cache(other), do: other
end
