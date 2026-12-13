defmodule LLMProxy.ConcurrencyLimiter.Postgres do
  @moduledoc false

  import Ecto.Query
  alias LLMProxy.Schemas.ApiKey
  alias LLMProxy.Storage.Repo
  require Logger

  @boot {__MODULE__, :boot}

  # The node name must be exclusive. An application or supervisor restart
  # within the same VM must never reclaim a live stream.
  def init do
    if Repo.shared_postgres?() do
      if :persistent_term.get(@boot, nil) == nil do
        :persistent_term.put(@boot, Ecto.UUID.generate())
      end

      if Node.alive?(), do: recover()
    end
  end

  defp recover do
    sql = "DELETE FROM llm_proxy_request_slots WHERE owner_node = $1 AND owner_boot <> $2"

    case Repo.query(sql, [to_string(node()), :persistent_term.get(@boot)]) do
      {:ok, %{num_rows: 0}} ->
        :ok

      {:ok, %{num_rows: n}} ->
        Logger.warning("Recovered #{n} request slots from the previous VM")

      {:error, %{postgres: %{code: code}}} when code in [:undefined_table, :undefined_column] ->
        :ok

      {:error, error} ->
        raise error
    end
  end

  # Lock only for admission. No connection stays checked out during inference.
  def reserve(key_id, limit, slot) do
    repo = Repo.configured()

    if repo.in_transaction?() do
      raise ArgumentError, "shared request slots require an independent transaction"
    end

    params = [slot, key_id, to_string(node()), limit, :persistent_term.get(@boot)]

    case repo.query!("SELECT llm_proxy_admit($1,$2,$3,$4,$5)", params,
           cache_statement: "llm_proxy_admit"
         ) do
      %{rows: [[true]]} -> {:ok, slot}
      %{rows: [[false]]} -> {:error, :full}
      %{rows: [[nil]]} -> reserve_checked(repo, key_id, limit, slot)
    end
  end

  defp reserve_checked(repo, key_id, limit, slot) do
    repo.transact(fn ->
      key = Repo.one(from(k in ApiKey, where: k.id == ^key_id and k.enabled, lock: "FOR UPDATE"))

      with %ApiKey{} <- key,
           :ok <- LLMProxy.Storage.check_quota(key) do
        insert(key, limit, slot)
      else
        _ -> {:error, :full}
      end
    end)
  end

  # A separate statement after the row lock sees the prior admission's commit.
  @insert """
  INSERT INTO llm_proxy_request_slots (id, key_id, owner_node, owner_boot)
  SELECT $1, $2::varchar, $3, $5
  WHERE (SELECT count(*) FROM llm_proxy_request_slots WHERE key_id = $2) < $4
  """
  defp insert(key, limit, slot) do
    current = min(limit, LLMProxy.Limit.concurrent_request_limit(key) || limit)
    cap = if LLMProxy.Limit.dollar_budget?(key), do: min(current, 1), else: current

    case Repo.configured().query!(@insert, [
           slot,
           key.id,
           to_string(node()),
           cap,
           :persistent_term.get(@boot)
         ]) do
      %{num_rows: 1} -> {:ok, slot}
      %{num_rows: 0} -> {:error, :full}
    end
  end

  def release(nil), do: :ok

  def release(slot) do
    case Repo.query("DELETE FROM llm_proxy_request_slots WHERE id = $1", [slot],
           cache_statement: "llm_proxy_release"
         ) do
      {:ok, _} -> :ok
      {:error, _} -> failed(slot)
    end
  rescue
    DBConnection.ConnectionError -> failed(slot)
  end

  defp failed(slot) do
    Logger.error("Failed to release PostgreSQL request slot #{slot}. Retrying in 5 seconds.")
    Process.send_after(LLMProxy.ConcurrencyLimiter.Server, {:retry_release, slot}, 5000)
    :ok
  end
end
