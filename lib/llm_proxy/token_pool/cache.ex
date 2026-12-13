defmodule LLMProxy.TokenPool.Cache do
  @moduledoc false

  import Ecto.Query
  alias LLMProxy.Schemas.{ProviderToken, ProviderTokenCooldown}
  alias LLMProxy.Storage.Repo
  alias LLMProxy.TokenPool.{Auth, Cooldown, Postgres, Server}

  def init do
    if local_storage?() or Postgres.init() do
      Auth.init()
      :ets.new(__MODULE__, [:named_table, :set, :protected, read_concurrency: true])
    end
  end

  def local_storage?, do: Repo.bundled?() and LLMProxy.Config.storage() == LLMProxy.Storage.Ecto

  def readable?, do: enabled?() and (local_storage?() or Postgres.valid?())

  def enabled?, do: :ets.whereis(__MODULE__) != :undefined

  # Serialize writes with cold reads. Evict before writing so a concurrent
  # miss waits for the commit. A failed write also leaves the cache cold.
  def write(fun), do: write(:providers, fun)

  def write(scope, fun) do
    # Offline release tasks start only the repo. In a running application,
    # never bypass the writer while the pool is restarting.
    if serialize?(scope) and self() != Process.whereis(Server) do
      if Repo.configured().in_transaction?() do
        raise ArgumentError, "credential cache writes cannot run inside an outer transaction"
      end

      case GenServer.call(Server, {:write, scope, fun}, :infinity) do
        {:returned, result} -> result
        {:raised, kind, reason, stack} -> :erlang.raise(kind, reason, stack)
      end
    else
      fun.()
    end
  end

  defp serialize?(:all), do: enabled?() or serialize?(:providers)

  defp serialize?(_scope) do
    local_storage?() and (enabled?() or Process.whereis(LLMProxy.Supervisor) != nil)
  end

  def commit(scope, fun) do
    if scope in [:keys, :all], do: :ets.delete_all_objects(Auth)
    if scope in [:providers, :all], do: :ets.delete_all_objects(__MODULE__)
    {:returned, fun.()}
  catch
    kind, reason -> {:raised, kind, reason, __STACKTRACE__}
  end

  def lookup(provider, strategy) do
    if readable?(), do: read({provider, strategy}), else: :disabled
  end

  # A new reference for each list prevents a concurrent refresh from
  # combining the previous pool size with a new credential at the same slot.
  defp read(key) do
    case :ets.lookup(__MODULE__, key) do
      [{_, value}] -> value
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  def pool(provider, strategy, now) do
    read({provider, strategy}) || publish(provider, strategy, load(provider, strategy, now))
  end

  defp publish(provider, strategy, pools) do
    index =
      Map.new(pools, fn
        {_, [_]} = single ->
          single

        {kind, candidates} ->
          ref = make_ref()
          rows = Enum.with_index(candidates, fn candidate, i -> {{ref, i}, candidate} end)
          :ets.insert(__MODULE__, rows)
          {kind, {ref, length(rows)}}
      end)

    if map_size(index) > 0, do: :ets.insert(__MODULE__, {{provider, strategy}, index})
    index
  end

  def find({ref, count}, start, available?) do
    Enum.find_value(0..(count - 1), fn offset ->
      case read({ref, rem(start + offset, count)}) do
        nil -> :miss
        candidate -> available?.(candidate) && candidate
      end
    end)
  end

  defp load(provider, strategy, now) do
    tokens =
      Repo.all(
        from(t in ProviderToken,
          where: t.provider == ^provider and t.enabled == true,
          order_by: [asc: t.id]
        )
      )

    deadlines =
      Repo.all(
        from(c in ProviderTokenCooldown,
          join: t in ProviderToken,
          on: t.id == c.token_id,
          where: t.provider == ^provider and c.available_at > ^now,
          select: {c.token_id, c.model_key, c.available_at}
        )
      )
      |> Enum.reduce(%{}, fn {id, key, at}, acc ->
        Map.update(acc, id, %{key => at}, &Map.put(&1, key, at))
      end)

    tokens
    |> order(strategy)
    |> Enum.group_by(& &1.kind, fn token -> {token, Map.get(deadlines, token.id, %{})} end)
  end

  defp order(tokens, :affinity), do: tokens
  defp order(tokens, :fill_first), do: Enum.sort_by(tokens, &{-&1.priority, &1.id})

  def blocked?(deadlines, model_key, now) when is_map(deadlines) do
    active?(deadlines[Cooldown.account_model_key()], now) or active?(deadlines[model_key], now)
  end

  def blocked?(flag, _, _), do: flag not in [false, 0]
  defp active?(nil, _), do: false
  defp active?(deadline, now), do: DateTime.compare(deadline, now) == :gt
end
