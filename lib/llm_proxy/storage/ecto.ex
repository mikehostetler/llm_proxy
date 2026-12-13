defmodule LLMProxy.Storage.Ecto do
  @moduledoc """
  Context functions for all database operations: keys, usage, quotas, tokens.
  """

  alias LLMProxy.Provider.TokenCodec
  alias LLMProxy.Storage.{JSON, Repo, SQL}
  alias LLMProxy.TokenPool.{Auth, Cache}

  alias LLMProxy.Schemas.{
    ApiKey,
    MessageLog,
    ProviderToken,
    ProviderTokenCooldown,
    ServiceUsage,
    Trace,
    TraceFeedback,
    UsageLog
  }

  import Ecto.Query

  @behaviour LLMProxy.Storage.Adapter

  @min_tokens_for_ratio_check 50_000

  # --- API Keys ---

  def create_key(name, opts \\ %{}) do
    raw_key = "sk-proxy-#{generate_uuid()}"
    hash = hash_key(raw_key)
    id = generate_uuid()

    attrs =
      Map.merge(opts, %{id: id, hash: hash, name: name})

    case %ApiKey{} |> ApiKey.changeset(attrs) |> Repo.insert() do
      {:ok, key} -> {:ok, key, raw_key}
      {:error, changeset} -> {:error, changeset}
    end
  end

  def authenticate(raw_key) do
    if Cache.readable?() and
         Application.get_env(:llm_proxy, :guardrails, []) == [] do
      Auth.lookup(hash_key(raw_key))
    else
      find_key(raw_key)
    end
  end

  def find_key(raw_key) do
    hash = hash_key(raw_key)
    Repo.get_by(ApiKey, hash: hash, enabled: true)
  end

  def list_keys(opts \\ %{}) do
    query = from(k in ApiKey)

    query =
      apply_sort(query, opts[:sort], opts[:dir], [
        :name,
        :input_tokens,
        :output_tokens,
        :cache_read_tokens
      ])

    query = if query_has_order?(query), do: query, else: order_by(query, desc: :inserted_at)
    Repo.all(query)
  end

  def delete_key(id) do
    case Repo.get(ApiKey, id) do
      nil ->
        {:error, :not_found}

      key ->
        Cache.write(:keys, fn -> delete_key_rows(key) end)
    end
  end

  def set_key_enabled(id, enabled) do
    case Repo.get(ApiKey, id) do
      nil -> {:error, :not_found}
      key -> key |> ApiKey.changeset(%{enabled: enabled}) |> Repo.update()
    end
  end

  defp delete_key_rows(%ApiKey{id: id} = key) do
    Repo.transaction(fn ->
      delete_trace_feedback_for_key(id)
      Repo.delete_all(from(t in Trace, where: t.key_id == ^id))
      Repo.delete_all(from(m in MessageLog, where: m.key_id == ^id))
      Repo.delete_all(from(s in ServiceUsage, where: s.key_id == ^id))
      Repo.delete_all(from(u in UsageLog, where: u.key_id == ^id))

      case Repo.delete(key) do
        {:ok, key} -> key
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
  end

  defp delete_trace_feedback_for_key(key_id) do
    Repo.delete_all(from(f in TraceFeedback, where: f.key_id == ^key_id))
  end

  def update_key_usage(key, %{input: input, output: output} = usage) do
    cache_read = Map.get(usage, :cache_read, 0)
    cache_write = Map.get(usage, :cache_write, 0)
    cost_usd = Map.get(usage, :cost_usd, 0.0)

    # This increment changes no authentication policy. Keep accounting durable.
    from(k in ApiKey, where: k.id == ^key.id)
    |> Repo.configured().update_all(
      inc: [
        input_tokens: input,
        output_tokens: output,
        cache_read_tokens: cache_read,
        cache_write_tokens: cache_write,
        total_spend_usd: cost_usd
      ]
    )
  end

  def update_key_quota(id, quota_attrs) do
    case Repo.get(ApiKey, id) do
      nil -> {:error, :not_found}
      key -> key |> ApiKey.changeset(quota_attrs) |> Repo.update()
    end
  end

  def update_key_models(id, allowed_models) do
    case Repo.get(ApiKey, id) do
      nil -> {:error, :not_found}
      key -> key |> ApiKey.changeset(%{allowed_models: allowed_models}) |> Repo.update()
    end
  end

  def set_content_capture(id, enabled) when is_boolean(enabled) do
    case Repo.get(ApiKey, id) do
      nil -> {:error, :not_found}
      key -> key |> ApiKey.changeset(%{capture_content: enabled}) |> Repo.update()
    end
  end

  def check_model_access(key, model) do
    case key.allowed_models do
      nil ->
        :ok

      models when is_list(models) ->
        if model in models,
          do: :ok,
          else: {:error, "Model '#{model}' not allowed. Allowed: #{Enum.join(models, ", ")}"}
    end
  end

  # --- Usage Tracking ---

  def account_usage(key, totals, attrs) do
    repo = Repo.configured()

    cond do
      repo == Repo.SQLite ->
        %UsageLog{}
        |> UsageLog.changeset(attrs)
        |> Ecto.Changeset.put_change(:charge_key, true)
        |> Repo.insert()

      postgres_charge?(repo, key) ->
        account_postgres(attrs)

      true ->
        account_transaction(key, totals, attrs)
    end
  end

  # Keep the Ecto transaction when the host supplies a schema prefix or custom options.
  defp postgres_charge?(_, %{__meta__: %{prefix: prefix}}) when not is_nil(prefix), do: false

  defp postgres_charge?(repo, %{id: _}) do
    function_exported?(repo, :__adapter__, 0) and repo.__adapter__() == Ecto.Adapters.Postgres and
      repo.default_options(:update_all) == [] and repo.default_options(:insert) == []
  end

  defp postgres_charge?(_, _), do: false

  # Both writes use the same parameters and commit together. If the key
  # disappeared, UPDATE returns no row and the INSERT has nothing to log.
  @charge_sql """
  WITH charged AS (
    UPDATE api_keys SET
      input_tokens = input_tokens + $3::integer,
      output_tokens = output_tokens + $4::integer,
      cache_read_tokens = cache_read_tokens + $5::integer,
      cache_write_tokens = cache_write_tokens + $6::integer,
      total_spend_usd = total_spend_usd + $7
    WHERE id = $1 RETURNING id
  )
  INSERT INTO usage_log
    (key_id, model, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
     cost_usd, duration_ms, ttft_ms, provider, tags, metadata, "timestamp")
  SELECT id, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13 FROM charged
  RETURNING id
  """

  defp account_postgres(attrs) do
    changeset = UsageLog.changeset(%UsageLog{}, attrs)

    with {:ok, log} <- Ecto.Changeset.apply_action(changeset, :insert),
         {:ok, tags} <- JSON.dump(log.tags),
         {:ok, metadata} <- JSON.dump(log.metadata) do
      params = [
        log.key_id,
        log.model,
        log.input_tokens,
        log.output_tokens,
        log.cache_read_tokens,
        log.cache_write_tokens,
        log.cost_usd,
        log.duration_ms,
        log.ttft_ms,
        log.provider,
        tags,
        metadata,
        DateTime.to_naive(log.timestamp)
      ]

      case Repo.query(@charge_sql, params, cache_statement: "llm_proxy_charge") do
        {:ok, %{rows: [[id]]}} -> {:ok, Ecto.put_meta(%{log | id: id}, state: :loaded)}
        {:ok, %{rows: []}} -> {:error, :missing_key}
        {:error, _} = error -> error
      end
    end
  end

  defp account_transaction(key, totals, attrs) do
    Repo.transaction(fn ->
      with {1, _} <- update_key_usage(key, totals),
           {:ok, record} <- record_usage(attrs) do
        record
      else
        {:error, reason} -> Repo.rollback(reason)
        _ -> Repo.rollback(:missing_key)
      end
    end)
  end

  def record_usage(attrs) do
    %UsageLog{}
    |> UsageLog.changeset(attrs)
    |> Repo.insert()
  end

  def get_usage_in_window(key_id, window_ms) do
    since = window_start(window_ms)

    result =
      from(u in UsageLog,
        where: u.key_id == ^key_id and u.timestamp >= ^since,
        select: %{
          input: coalesce(sum(u.input_tokens), 0),
          output: coalesce(sum(u.output_tokens), 0)
        }
      )
      |> Repo.one()

    result || %{input: 0, output: 0}
  end

  def get_message_count_in_window(key_id, window_ms) do
    since = window_start(window_ms)

    from(u in UsageLog,
      where: u.key_id == ^key_id and u.timestamp >= ^since,
      select: count(u.id)
    )
    |> Repo.one() || 0
  end

  def get_cache_ratio_in_window(key_id, window_ms) do
    since = window_start(window_ms)

    result =
      from(u in UsageLog,
        where: u.key_id == ^key_id and u.timestamp >= ^since,
        select: %{
          input: coalesce(sum(u.input_tokens), 0),
          cache_read: coalesce(sum(u.cache_read_tokens), 0)
        }
      )
      |> Repo.one()

    cache_ratio(result.input, result.cache_read)
  end

  defp cache_ratio(input, cache_read) do
    total = input + cache_read

    ratio = if total > 0, do: cache_read / total, else: 1.0
    {ratio, total}
  end

  # --- Quota Checking ---

  def check_quota(key) do
    with :ok <- LLMProxy.Limit.check(key) do
      check_usage_quotas(key)
    end
  end

  # Share each window only within this check. Admission after a row lock
  # must read current usage again.
  defp check_usage_quotas(%{
         quota_4h_input: nil,
         quota_4h_output: nil,
         quota_4h_messages: nil,
         quota_week_input: nil,
         quota_week_output: nil,
         quota_week_messages: nil,
         max_budget_usd: nil,
         min_cache_ratio: nil
       }),
       do: :ok

  defp check_usage_quotas(key) do
    with :ok <- check_lifetime_budget(key),
         four = four_hour_usage(key),
         :ok <- check_budget(four[:cost_usd], key.max_budget_usd),
         week = weekly_usage(key),
         :ok <- check_budget(week[:cost_usd], key.max_budget_usd),
         :ok <- check_max(four[:input_tokens], key.quota_4h_input, "4h input"),
         :ok <- check_max(four[:output_tokens], key.quota_4h_output, "4h output"),
         :ok <- check_max(week[:input_tokens], key.quota_week_input, "Weekly input"),
         :ok <- check_max(week[:output_tokens], key.quota_week_output, "Weekly output"),
         :ok <- check_max(four[:requests], key.quota_4h_messages, "4h message"),
         :ok <- check_max(week[:requests], key.quota_week_messages, "Weekly message") do
      check_cache_ratio(key, four)
    end
  end

  defp four_hour_usage(key) do
    quota_usage(key.id, LLMProxy.Config.usage_window_4h_ms(),
      input_tokens: key.quota_4h_input || key.min_cache_ratio,
      output_tokens: key.quota_4h_output,
      requests: key.quota_4h_messages,
      cache_read_tokens: key.min_cache_ratio,
      cost_usd: window_budget(key, "4h")
    )
  end

  defp weekly_usage(key) do
    quota_usage(key.id, LLMProxy.Config.usage_window_week_ms(),
      input_tokens: key.quota_week_input,
      output_tokens: key.quota_week_output,
      requests: key.quota_week_messages,
      cost_usd: window_budget(key, "week")
    )
  end

  defp window_budget(%{budget_period: period, max_budget_usd: max}, period), do: max
  defp window_budget(_, _), do: nil

  defp check_lifetime_budget(%{max_budget_usd: nil}), do: :ok
  defp check_lifetime_budget(%{budget_period: period}) when period in ["4h", "week"], do: :ok

  defp check_lifetime_budget(key),
    do: check_budget(key.total_spend_usd || 0.0, key.max_budget_usd)

  defp check_budget(nil, _), do: :ok
  defp check_budget(spend, max) when spend < max, do: :ok

  defp check_budget(spend, max) do
    {:error, "Budget exceeded ($#{Float.round(spend, 2)}/$#{Float.round(max, 2)})"}
  end

  defp quota_usage(id, window_ms, limits) do
    metrics = for {metric, max} <- limits, not is_nil(max), do: metric
    if metrics == [], do: %{}, else: LLMProxy.Limit.window_usage(id, window_ms, metrics)
  end

  defp check_max(_, nil, _), do: :ok
  defp check_max(usage, max, _) when usage < max, do: :ok
  defp check_max(usage, max, label), do: {:error, "#{label} quota exceeded (#{usage}/#{max})"}

  defp check_cache_ratio(%{min_cache_ratio: nil}, _), do: :ok

  defp check_cache_ratio(key, usage) do
    {ratio, total} = cache_ratio(usage.input_tokens, usage.cache_read_tokens)

    if total >= @min_tokens_for_ratio_check and ratio < key.min_cache_ratio do
      pct = Float.round(ratio * 100, 1)
      min_pct = Float.round(key.min_cache_ratio * 100, 1)

      {:error,
       "Cache hit ratio too low: #{pct}% (minimum: #{min_pct}%). Fix your prompt caching to continue."}
    else
      :ok
    end
  end

  # --- Service Usage ---

  def record_service_usage(attrs) do
    %ServiceUsage{}
    |> ServiceUsage.changeset(attrs)
    |> Repo.insert()
  end

  def get_service_usage_in_window(key_id, service, window_ms) do
    since = window_start(window_ms)

    from(s in ServiceUsage,
      where: s.key_id == ^key_id and s.service == ^service and s.timestamp >= ^since,
      select: count(s.id)
    )
    |> Repo.one() || 0
  end

  def check_service_quota(key, service) do
    quotas = get_in(key.service_quotas || %{}, [service])

    case quotas do
      nil -> :ok
      quotas -> do_check_service_quota(key.id, service, quotas)
    end
  end

  defp do_check_service_quota(key_id, service, quotas) do
    with :ok <- check_service_4h(key_id, service, quotas) do
      check_service_week(key_id, service, quotas)
    end
  end

  defp check_service_4h(key_id, service, %{"4h" => limit}) when is_integer(limit) do
    usage = get_service_usage_in_window(key_id, service, LLMProxy.Config.usage_window_4h_ms())

    if usage >= limit do
      {:error, "#{service} 4h quota exceeded (#{usage}/#{limit} requests)"}
    else
      :ok
    end
  end

  defp check_service_4h(_, _, _), do: :ok

  defp check_service_week(key_id, service, %{"week" => limit}) when is_integer(limit) do
    usage = get_service_usage_in_window(key_id, service, LLMProxy.Config.usage_window_week_ms())

    if usage >= limit do
      {:error, "#{service} weekly quota exceeded (#{usage}/#{limit} requests)"}
    else
      :ok
    end
  end

  defp check_service_week(_, _, _), do: :ok

  # --- Provider Tokens ---

  def get_tokens(provider, kind) do
    ProviderToken
    |> where([t], t.provider == ^provider and t.kind == ^kind and t.enabled == true)
    |> order_by(asc: :id)
    |> Repo.all()
  end

  def list_tokens(opts \\ %{}) do
    query = from(t in ProviderToken)
    query = if opts[:provider], do: where(query, [t], t.provider == ^opts.provider), else: query
    query = apply_sort(query, opts[:sort], opts[:dir], [:provider, :kind, :enabled])
    query = if query_has_order?(query), do: query, else: order_by(query, [:provider, :id])
    Repo.all(query)
  end

  def add_token(provider, kind, token, opts \\ %{}) do
    attrs =
      Map.merge(opts, %{
        provider: provider,
        kind: kind,
        token: token,
        added_at: DateTime.utc_now()
      })

    with {:ok, attrs} <- TokenCodec.encode_attrs(attrs) do
      %ProviderToken{}
      |> ProviderToken.changeset(attrs)
      |> Repo.insert()
    end
  end

  def remove_token(id) do
    Cache.write(fn ->
      case Repo.get(ProviderToken, id) do
        nil ->
          {:error, :not_found}

        token ->
          delete_provider_token(token)
      end
    end)
  end

  defp delete_provider_token(%ProviderToken{id: id} = token) do
    Repo.transaction(fn ->
      Repo.delete_all(from(c in ProviderTokenCooldown, where: c.token_id == ^id))

      case Repo.delete(token) do
        {:ok, token} -> token
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
  end

  def set_token_enabled(id, enabled) do
    case Repo.get(ProviderToken, id) do
      nil -> {:error, :not_found}
      token -> token |> ProviderToken.changeset(%{enabled: enabled}) |> Repo.update()
    end
  end

  def update_token_proxy(id, proxy) do
    case Repo.get(ProviderToken, id) do
      nil -> {:error, :not_found}
      token -> token |> ProviderToken.changeset(%{proxy: proxy}) |> Repo.update()
    end
  end

  def update_token_oauth(id, attrs) do
    case Repo.get(ProviderToken, id) do
      nil ->
        {:error, :not_found}

      token ->
        attrs = Map.take(attrs, oauth_token_fields())

        with {:ok, attrs} <- TokenCodec.encode_attrs(attrs) do
          token |> ProviderToken.changeset(attrs) |> Repo.update()
        end
    end
  end

  def seed_tokens_from_env(entries) do
    repo = Repo.configured()

    if function_exported?(repo, :__adapter__, 0) and repo.__adapter__() == Ecto.Adapters.Postgres do
      # Concurrent boots must check for existing secrets after the first
      # writer commits. Encoded secrets need not have identical ciphertext.
      seed_postgres(repo, entries)
    else
      seed_entries(entries)
    end
  end

  defp seed_postgres(repo, entries) do
    with {:ok, :ok} <- repo.transact(fn -> seed_locked(entries) end), do: :ok
  end

  defp seed_locked(entries) do
    with {:ok, _} <- Repo.query("SELECT pg_advisory_xact_lock(hashtext('llm_proxy.seed_tokens'))"),
         :ok <- seed_entries(entries) do
      {:ok, :ok}
    end
  end

  defp seed_entries(entries) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      case seed_token_entry(entry) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp seed_token_entry(%{provider: provider, kind: kind, tokens: tokens}) do
    stored =
      ProviderToken
      |> where([t], t.provider == ^provider and t.kind == ^kind)
      |> Repo.all()

    with {:ok, existing} <- decoded_token_set(stored) do
      tokens
      |> Enum.map(&normalize_seed_token/1)
      |> Enum.uniq_by(& &1.token)
      |> Enum.reject(&MapSet.member?(existing, &1.token))
      |> insert_seed_tokens(provider, kind)
    end
  end

  defp insert_seed_tokens(tokens, provider, kind) do
    Enum.reduce_while(tokens, :ok, fn token, :ok ->
      insert_seed_token(token, provider, kind)
    end)
  end

  defp insert_seed_token(token, provider, kind) do
    case add_token(provider, kind, token.token, Map.put(token.opts, :label, "env")) do
      {:ok, _stored} -> {:cont, :ok}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp normalize_seed_token(token) when is_binary(token), do: %{token: token, opts: %{}}

  defp normalize_seed_token(%{token: token} = attrs) when is_binary(token) do
    %{token: token, opts: Map.take(attrs, oauth_token_fields())}
  end

  defp decoded_token_set(tokens) do
    Enum.reduce_while(tokens, {:ok, MapSet.new()}, fn token, {:ok, decoded} ->
      case TokenCodec.decode(token.token, :token) do
        {:ok, plaintext} -> {:cont, {:ok, MapSet.put(decoded, plaintext)}}
        {:error, reason} -> {:halt, {:error, {:provider_token_codec, reason}}}
      end
    end)
  end

  defp oauth_token_fields, do: [:token, :refresh_token, :expires_at, :account_id]

  # --- Message Log ---

  def log_message(attrs) do
    %MessageLog{}
    |> MessageLog.changeset(Map.put(attrs, :timestamp, DateTime.utc_now()))
    |> Repo.insert()
  end

  def update_message_usage(id, usage) do
    case Repo.get(MessageLog, id) do
      nil -> {:error, :not_found}
      message -> message |> MessageLog.changeset(usage) |> Repo.update()
    end
  end

  def get_messages(opts \\ %{}) do
    per_page = Map.get(opts, :per_page, Map.get(opts, :limit, 25))

    from(m in MessageLog,
      join: k in ApiKey,
      on: k.id == m.key_id,
      select: %{
        id: m.id,
        key_id: m.key_id,
        key_name: k.name,
        model: m.model,
        route: m.route,
        user_message: m.user_message,
        input_tokens: m.input_tokens,
        output_tokens: m.output_tokens,
        timestamp: m.timestamp
      }
    )
    |> messages_filter_key(opts[:key_id])
    |> messages_search(opts[:search])
    |> messages_sort(opts[:sort], opts[:dir])
    |> limit(^(per_page + 1))
    |> messages_offset(opts[:offset])
    |> Repo.all()
  end

  defp messages_filter_key(query, nil), do: query
  defp messages_filter_key(query, key_id), do: where(query, [m], m.key_id == ^key_id)

  defp messages_search(query, nil), do: query
  defp messages_search(query, ""), do: query

  defp messages_search(query, term) do
    pattern = "%#{term}%"

    where(
      query,
      [m, k],
      fragment("lower(?) LIKE lower(?)", m.model, ^pattern) or
        fragment("lower(?) LIKE lower(?)", k.name, ^pattern) or
        fragment("lower(?) LIKE lower(?)", m.user_message, ^pattern)
    )
  end

  defp messages_sort(query, "model", dir),
    do: order_by(query, [m], [{^sort_dir(dir), m.model}])

  defp messages_sort(query, "key_name", dir),
    do: order_by(query, [m, k], [{^sort_dir(dir), k.name}])

  defp messages_sort(query, "route", dir),
    do: order_by(query, [m], [{^sort_dir(dir), m.route}])

  defp messages_sort(query, "timestamp", dir),
    do: order_by(query, [m], [{^sort_dir(dir), m.timestamp}])

  defp messages_sort(query, _, _),
    do: order_by(query, [m], desc: m.timestamp)

  defp messages_offset(query, nil), do: query
  defp messages_offset(query, offset), do: offset(query, ^offset)

  # --- Stats ---

  def get_stats(opts \\ %{}) do
    key_stats =
      from(k in ApiKey,
        select: %{
          count: count(k.id),
          input: coalesce(sum(k.input_tokens), 0),
          output: coalesce(sum(k.output_tokens), 0),
          cache_read: coalesce(sum(k.cache_read_tokens), 0),
          cache_write: coalesce(sum(k.cache_write_tokens), 0),
          spend: coalesce(sum(k.total_spend_usd), 0.0)
        }
      )
      |> Repo.one()

    usage_query = stats_window(from(u in UsageLog), opts)

    usage_stats =
      usage_query
      |> select([u], %{
        count: count(u.id),
        input: coalesce(sum(u.input_tokens), 0),
        output: coalesce(sum(u.output_tokens), 0),
        cache_read: coalesce(sum(u.cache_read_tokens), 0),
        cache_write: coalesce(sum(u.cache_write_tokens), 0),
        spend: coalesce(sum(u.cost_usd), 0.0)
      })
      |> Repo.one()

    totals = if stats_window?(opts), do: usage_stats, else: key_stats

    recent =
      usage_query
      |> order_by([u], desc: u.timestamp)
      |> limit(50)
      |> select([u], %{
        id: u.id,
        key_id: u.key_id,
        model: u.model,
        input_tokens: u.input_tokens,
        output_tokens: u.output_tokens,
        cache_read_tokens: u.cache_read_tokens,
        cache_write_tokens: u.cache_write_tokens,
        cost_usd: u.cost_usd,
        duration_ms: u.duration_ms,
        ttft_ms: u.ttft_ms,
        provider: u.provider,
        tags: u.tags,
        metadata: u.metadata,
        timestamp: u.timestamp
      })
      |> Repo.all()

    service_stats =
      from(s in ServiceUsage)
      |> stats_window(opts)
      |> group_by([s], s.service)
      |> select([s], %{service: s.service, count: count(s.id)})
      |> Repo.all()

    %{
      total_keys: key_stats.count,
      total_requests: usage_stats.count,
      total_input_tokens: totals.input,
      total_output_tokens: totals.output,
      total_cache_read_tokens: totals.cache_read,
      total_cache_write_tokens: totals.cache_write,
      total_spend_usd: totals.spend,
      recent_usage: recent,
      service_stats: service_stats
    }
  end

  defp stats_window(query, opts) do
    query
    |> maybe_stats_from(Map.get(opts, :from))
    |> maybe_stats_to(Map.get(opts, :to))
  end

  defp maybe_stats_from(query, %DateTime{} = from),
    do: where(query, [row], row.timestamp >= ^from)

  defp maybe_stats_from(query, _from), do: query

  defp maybe_stats_to(query, %DateTime{} = to),
    do: where(query, [row], row.timestamp < ^to)

  defp maybe_stats_to(query, _to), do: query

  defp stats_window?(opts), do: match?(%DateTime{}, opts[:from]) or match?(%DateTime{}, opts[:to])

  # --- Traces ---

  def record_trace(attrs) do
    %Trace{}
    |> Trace.changeset(attrs)
    |> Repo.insert()
  end

  def get_traces(opts \\ %{}) do
    per_page = Map.get(opts, :per_page, 25)

    from(t in Trace,
      join: k in ApiKey,
      on: k.id == t.key_id,
      select: %{
        id: t.id,
        key_id: t.key_id,
        key_name: k.name,
        model: t.model,
        provider: t.provider,
        input_tokens: t.input_tokens,
        output_tokens: t.output_tokens,
        cost_usd: t.cost_usd,
        duration_ms: t.duration_ms,
        ttft_ms: t.ttft_ms,
        session_id: t.session_id,
        timestamp: t.timestamp
      }
    )
    |> traces_filter_key(opts[:key_id])
    |> traces_filter_session(opts[:session_id])
    |> traces_filter_model(opts[:model])
    |> traces_search(opts[:search])
    |> order_by([t], desc: t.timestamp)
    |> limit(^(per_page + 1))
    |> traces_offset(opts[:offset])
    |> Repo.all()
  end

  def get_trace(id) do
    Repo.get(Trace, id)
  end

  def record_trace_feedback(attrs) do
    attrs =
      attrs
      |> resolve_feedback_trace()
      |> Map.put_new(:timestamp, DateTime.utc_now() |> DateTime.truncate(:second))

    %TraceFeedback{}
    |> TraceFeedback.changeset(attrs)
    |> Repo.insert()
  end

  def list_trace_feedback(trace_or_request_id) do
    TraceFeedback
    |> feedback_for(trace_or_request_id)
    |> order_by([f], desc: f.timestamp)
    |> Repo.all()
  end

  def get_trace_feedback(trace_id) when is_integer(trace_id) do
    from(f in TraceFeedback,
      where: f.trace_id == ^trace_id,
      order_by: [desc: f.timestamp]
    )
    |> Repo.all()
  end

  def find_trace_by_request_id(request_id) when is_binary(request_id) do
    Trace
    |> trace_request_id_query(request_id, SQL.supported_adapter!())
    |> order_by([t], desc: t.timestamp)
    |> limit(1)
    |> Repo.one()
  end

  defp resolve_feedback_trace(%{trace_id: trace_id} = attrs) when is_integer(trace_id) do
    attrs
    |> Map.put_new(
      :request_id,
      trace_request_id(Repo.get(Trace, trace_id)) || Integer.to_string(trace_id)
    )
  end

  defp resolve_feedback_trace(%{request_id: request_id} = attrs) when is_binary(request_id) do
    case find_trace_by_request_id(request_id) do
      %Trace{id: id} -> Map.put_new(attrs, :trace_id, id)
      nil -> attrs
    end
  end

  defp resolve_feedback_trace(attrs), do: attrs

  defp trace_request_id(%Trace{metadata: %{"trace_id" => request_id}}), do: request_id
  defp trace_request_id(_trace), do: nil

  defp trace_request_id_query(query, request_id, :sqlite) do
    where(query, [t], fragment("json_extract(?, '$.trace_id') = ?", t.metadata, ^request_id))
  end

  defp trace_request_id_query(query, request_id, :postgres) do
    where(query, [t], fragment("?->>'trace_id' = ?", t.metadata, ^request_id))
  end

  defp trace_request_id_query(query, request_id, :mysql) do
    where(
      query,
      [t],
      fragment("JSON_UNQUOTE(JSON_EXTRACT(?, '$.trace_id')) = ?", t.metadata, ^request_id)
    )
  end

  defp trace_request_id_query(query, request_id, :quackdb) do
    where(
      query,
      [t],
      fragment("json_extract_string(?, '$.trace_id') = ?", t.metadata, ^request_id)
    )
  end

  defp feedback_for(query, trace_id) when is_integer(trace_id),
    do: where(query, [f], f.trace_id == ^trace_id)

  defp feedback_for(query, request_id) when is_binary(request_id),
    do: where(query, [f], f.request_id == ^request_id)

  defp traces_filter_key(query, nil), do: query
  defp traces_filter_key(query, key_id), do: where(query, [t], t.key_id == ^key_id)

  defp traces_filter_session(query, nil), do: query
  defp traces_filter_session(query, sid), do: where(query, [t], t.session_id == ^sid)

  defp traces_filter_model(query, nil), do: query
  defp traces_filter_model(query, model), do: where(query, [t], t.model == ^model)

  defp traces_search(query, nil), do: query
  defp traces_search(query, ""), do: query

  defp traces_search(query, term) do
    pattern = "%#{term}%"

    where(
      query,
      [t, k],
      fragment("lower(?) LIKE lower(?)", k.name, ^pattern) or
        fragment("lower(?) LIKE lower(?)", t.model, ^pattern)
    )
  end

  defp traces_offset(query, nil), do: query
  defp traces_offset(query, offset), do: offset(query, ^offset)

  # --- Daily Stats ---

  def get_daily_stats(opts \\ %{}) do
    start_date = parse_date(opts[:start_date]) || Date.add(Date.utc_today(), -30)
    end_date = parse_date(opts[:end_date]) || Date.utc_today()
    start_dt = DateTime.new!(start_date, ~T[00:00:00], "Etc/UTC")
    end_dt = DateTime.new!(Date.add(end_date, 1), ~T[00:00:00], "Etc/UTC")

    UsageLog
    |> where([u], u.timestamp >= ^start_dt and u.timestamp < ^end_dt)
    |> daily_filter_key(opts[:key_id])
    |> select([u], %{
      id: u.id,
      timestamp: u.timestamp,
      input_tokens: u.input_tokens,
      output_tokens: u.output_tokens,
      cost_usd: u.cost_usd,
      duration_ms: u.duration_ms
    })
    |> Repo.all()
    |> Enum.group_by(&usage_date(&1.timestamp))
    |> Enum.map(&daily_entry/1)
    |> Enum.sort_by(& &1.date, Date)
  end

  defp daily_filter_key(query, nil), do: query
  defp daily_filter_key(query, key_id), do: where(query, [u], u.key_id == ^key_id)

  defp usage_date(%DateTime{} = timestamp), do: DateTime.to_date(timestamp)
  defp usage_date(%NaiveDateTime{} = timestamp), do: NaiveDateTime.to_date(timestamp)

  defp daily_entry({date, rows}) do
    request_count = length(rows)
    duration_sum = Enum.sum_by(rows, &(&1.duration_ms || 0))

    %{
      date: date,
      requests: request_count,
      input_tokens: Enum.sum_by(rows, &(&1.input_tokens || 0)),
      output_tokens: Enum.sum_by(rows, &(&1.output_tokens || 0)),
      cost_usd: Enum.sum_by(rows, &(&1.cost_usd || 0.0)),
      avg_duration_ms: if(request_count > 0, do: duration_sum / request_count, else: nil)
    }
  end

  defp parse_date(nil), do: nil
  defp parse_date(""), do: nil

  defp parse_date(str) when is_binary(str) do
    case Date.from_iso8601(str) do
      {:ok, date} -> date
      {:error, _} -> nil
    end
  end

  # --- Helpers ---

  defp window_start(window_ms), do: DateTime.add(DateTime.utc_now(), -window_ms, :millisecond)

  defp apply_sort(query, sort, dir, allowed_fields) do
    fields = Map.new(allowed_fields, &{Atom.to_string(&1), &1})

    case Map.fetch(fields, sort) do
      {:ok, field} -> order_by(query, [{^sort_dir(dir), ^field}])
      :error -> query
    end
  end

  defp sort_dir("desc"), do: :desc
  defp sort_dir(_), do: :asc

  defp query_has_order?(%Ecto.Query{order_bys: [_ | _]}), do: true
  defp query_has_order?(_), do: false

  defp hash_key(raw_key) do
    :crypto.hash(:sha256, raw_key) |> Base.encode16(case: :lower)
  end

  defp generate_uuid, do: Ecto.UUID.generate()
end
