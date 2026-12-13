defmodule LLMProxy.TokenPool.Server do
  @moduledoc """
  Manages provider tokens with rate-limit cooldowns.

  Picks tokens using the configured affinity or fill-first strategy.
  Priority: OAuth tokens first, then API keys as fallback.
  """

  use GenServer

  alias LLMProxy.Provider.Credential
  alias LLMProxy.Provider.TokenCodec
  alias LLMProxy.Schemas.{ApiKey, ProviderToken, ProviderTokenCooldown}
  alias LLMProxy.Storage.Repo
  alias LLMProxy.TokenPool.{Auth, Cache, Cooldown, Postgres}

  import Bitwise
  import Ecto.Query

  defmodule State do
    @moduledoc """
    Runtime token-pool server state.
    """
    defstruct []
  end

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, %State{}, name: __MODULE__)
  end

  def pick_token(provider, user_id \\ "", model \\ nil) do
    model_key = optional_model_key(model)
    pick(provider, ["oauth", "api-key"], user_id, model_key)
  end

  def pick_token_by_kind(provider, kind, user_id \\ "", model \\ nil) do
    model_key = optional_model_key(model)
    pick(provider, [kind], user_id, model_key)
  end

  def mark_rate_limited(token, cooldown_ms \\ nil)

  def mark_rate_limited(%{provider: provider} = token, nil),
    do: mark_rate_limited(token, LLMProxy.Config.rate_limit_cooldown_ms(provider))

  def mark_rate_limited(%ProviderToken{id: id}, cooldown_ms),
    do: persist_account_cooldown(id, cooldown_ms)

  def mark_rate_limited(%Credential{id: id}, cooldown_ms),
    do: persist_account_cooldown(id, cooldown_ms)

  def mark_rate_limited(%ProviderToken{id: id}, model, cooldown_ms),
    do: persist_model_cooldown(id, model, cooldown_ms)

  def mark_rate_limited(%Credential{id: id}, model, cooldown_ms),
    do: persist_model_cooldown(id, model, cooldown_ms)

  @doc """
  Drops local credential snapshots after an out-of-band maintenance commit.
  The next selection reloads its provider. This does not notify other nodes.
  """
  @spec invalidate_credentials() :: :ok
  def invalidate_credentials, do: Cache.write(:all, fn -> :ok end)

  def clear_rate_limits do
    Cache.write(fn -> Repo.delete_all(ProviderTokenCooldown) end)
    :ok
  end

  # Callbacks

  @impl true
  def init(state) do
    Cache.init()
    {:ok, state}
  end

  @impl true
  def handle_info(:renew_credentials, state) do
    Postgres.renew()
    {:noreply, state}
  end

  @impl true
  def handle_call({:pick, provider, kinds, user_id, strategy, model_key}, _from, state) do
    now = DateTime.utc_now()

    pools =
      if Cache.readable?(),
        do: Cache.pool(provider, strategy, now),
        else: database_pool(provider, kinds, strategy, model_key, now)

    {:reply, select_token(pools, kinds, user_id, strategy, model_key, now), state}
  end

  def handle_call({:authenticate, hash}, _from, state) do
    result =
      if Cache.readable?(),
        do: Auth.load(hash),
        else: Repo.get_by(ApiKey, hash: hash, enabled: true)

    {:reply, result, state}
  end

  def handle_call({:write, scope, fun}, _from, state) do
    {:reply, Cache.commit(scope, fun), state}
  end

  defp pick(provider, kinds, user_id, model_key) do
    strategy = LLMProxy.Config.token_selection_strategy()

    now = DateTime.utc_now()

    # Without a valid lease, read in the caller's database context.
    pools =
      case Cache.lookup(provider, strategy) do
        :disabled -> database_pool(provider, kinds, strategy, model_key, now)
        cached -> cached
      end

    result =
      if pools, do: select_token(pools, kinds, user_id, strategy, model_key, now), else: :miss

    if result == :miss do
      GenServer.call(__MODULE__, {:pick, provider, kinds, user_id, strategy, model_key})
    else
      result
    end
  end

  defp select_token(pools, kinds, user_id, strategy, model_key, now) do
    Enum.reduce_while(kinds, {:error, :no_tokens}, fn kind, status ->
      case pick_available(Map.get(pools, kind), user_id, strategy, model_key, now) do
        :miss -> {:halt, :miss}
        :empty -> {:cont, status}
        nil -> {:cont, {:error, :all_rate_limited}}
        {token, _} -> {:halt, TokenCodec.for_provider(token)}
      end
    end)
  end

  defp database_pool(provider, kinds, strategy, model_key, now) do
    cooldowns = active_cooldowns(model_key, now)

    from(t in ProviderToken,
      as: :token,
      where: t.provider == ^provider and t.kind in ^kinds and t.enabled == true,
      select: {t, exists(subquery(cooldowns))}
    )
    |> order_tokens(strategy)
    |> Repo.all()
    |> Enum.group_by(fn {token, _blocked} -> token.kind end)
  end

  defp order_tokens(query, :affinity), do: order_by(query, [t], asc: t.id)
  defp order_tokens(query, :fill_first), do: order_by(query, [t], desc: t.priority, asc: t.id)

  defp pick_available(nil, _user_id, _strategy, _key, _now), do: :empty

  defp pick_available(candidates, user_id, strategy, model_key, now) do
    available? = fn {token, blocked} ->
      not Cache.blocked?(blocked, model_key, now) and
        LLMProxy.ProviderUsage.token_available?(token.id, now)
    end

    case candidates do
      {_, size} ->
        start = if strategy == :affinity, do: pick_index(user_id, size), else: 0
        Cache.find(candidates, start, available?)

      list ->
        list |> ordered_candidates(strategy, user_id) |> Enum.find(available?)
    end
  end

  defp ordered_candidates([_] = tokens, _strategy, _user_id), do: tokens

  defp ordered_candidates(tokens, :fill_first, _user_id), do: tokens

  defp ordered_candidates(tokens, :affinity, user_id) do
    pool_size = length(tokens)
    start_idx = pick_index(user_id, pool_size)

    {prefix, suffix} = Enum.split(tokens, start_idx)
    suffix ++ prefix
  end

  defp active_cooldowns(model_key, now) do
    account_scope = Cooldown.account_scope()

    scope_filter =
      case model_key do
        nil ->
          dynamic([c], c.scope == ^account_scope)

        key ->
          model_scope = Cooldown.model_scope()

          dynamic(
            [c],
            c.scope == ^account_scope or (c.scope == ^model_scope and c.model_key == ^key)
          )
      end

    ProviderTokenCooldown
    |> where([c], c.token_id == parent_as(:token).id and c.available_at > ^now)
    |> where(^scope_filter)
    |> select([c], 1)
  end

  defp persist_account_cooldown(token_id, cooldown_ms) do
    persist_cooldown(
      token_id,
      Cooldown.account_scope(),
      Cooldown.account_model_key(),
      cooldown_ms
    )
  end

  defp persist_model_cooldown(token_id, model, cooldown_ms) do
    persist_cooldown(token_id, Cooldown.model_scope(), Cooldown.model_key!(model), cooldown_ms)
  end

  defp persist_cooldown(token_id, scope, model_key, cooldown_ms)
       when is_integer(token_id) and token_id > 0 do
    cooldown_ms = Cooldown.duration!(cooldown_ms)
    Cache.write(fn -> write_cooldown(token_id, scope, model_key, cooldown_ms) end)
  end

  defp persist_cooldown(token_id, _scope, _model_key, _cooldown_ms) do
    raise ArgumentError, "provider token ID must be a positive integer, got: #{inspect(token_id)}"
  end

  defp write_cooldown(token_id, scope, model_key, cooldown_ms) do
    now = DateTime.utc_now()
    available_at = DateTime.add(now, cooldown_ms, :millisecond)

    Repo.delete_all(from(c in ProviderTokenCooldown, where: c.available_at <= ^now))

    lookup = [token_id: token_id, scope: scope, model_key: model_key]

    insert_result =
      %ProviderTokenCooldown{}
      |> ProviderTokenCooldown.changeset(%{
        token_id: token_id,
        scope: scope,
        model_key: model_key,
        available_at: available_at,
        reason: "rate_limited"
      })
      |> Repo.insert(
        on_conflict: :nothing,
        conflict_target: [:token_id, :scope, :model_key]
      )

    with {:ok, _cooldown} <- insert_result do
      ProviderTokenCooldown
      |> where(^lookup)
      |> where([c], c.available_at < ^available_at)
      |> Repo.update_all(set: [available_at: available_at, reason: "rate_limited"])

      case Repo.get_by(ProviderTokenCooldown, lookup) do
        %ProviderTokenCooldown{} = cooldown -> {:ok, cooldown}
        nil -> {:error, :cooldown_not_persisted}
      end
    end
  end

  defp optional_model_key(nil), do: nil
  defp optional_model_key(model), do: Cooldown.model_key!(model)

  defp pick_index(_user_id, pool_size) when pool_size <= 1, do: 0

  defp pick_index(user_id, pool_size) do
    rem(fnv1a(user_id), pool_size)
  end

  defp fnv1a(str) do
    str
    |> :binary.bin_to_list()
    |> Enum.reduce(0x811C9DC5, fn byte, hash ->
      hash
      |> bxor(byte)
      |> Kernel.*(0x01000193)
      |> band(0xFFFFFFFF)
    end)
  end
end
