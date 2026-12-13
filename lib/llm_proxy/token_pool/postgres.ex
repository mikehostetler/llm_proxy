defmodule LLMProxy.TokenPool.Postgres do
  @moduledoc false

  alias LLMProxy.Storage.Repo
  alias LLMProxy.TokenPool.{Auth, Cache}

  # The migration holds the epoch row for at least 100 ms before commit.
  # Start both clocks BEFORE the query so transport delays consume the lease.
  @lease_ms 80
  @sql "SELECT epoch FROM llm_proxy_credential_epoch WHERE id FOR SHARE SKIP LOCKED"

  def init do
    repo = Repo.configured()

    if LLMProxy.Config.storage() == LLMProxy.Storage.Ecto and
         function_exported?(repo, :__adapter__, 0) and
         repo.__adapter__() == Ecto.Adapters.Postgres and
         match?(
           {:ok, %{rows: [[true]]}},
           repo.query("SELECT to_regclass('llm_proxy_credential_epoch') IS NOT NULL")
         ) do
      :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
      send(self(), :renew_credentials)
      true
    else
      false
    end
  end

  # Never use shared policies inside a private checkout or a dynamic repo.
  def valid? do
    repo = Repo.configured()

    case :ets.lookup(__MODULE__, :lease) do
      [{:lease, ^repo, _, mono, wall}] ->
        System.monotonic_time(:millisecond) < mono and System.system_time(:millisecond) < wall and
          repo.get_dynamic_repo() == repo and repo.default_options(:all) == [] and
          not repo.checked_out?()

      _ ->
        false
    end
  rescue
    ArgumentError -> false
  end

  def renew do
    repo = Repo.configured()
    mono = System.monotonic_time(:millisecond) + @lease_ms
    wall = System.system_time(:millisecond) + @lease_ms

    case repo.query(@sql, [],
           log: false,
           timeout: 500,
           telemetry_options: [credential_lease: true]
         ) do
      {:ok, %{rows: [[epoch]]}} ->
        unless match?([{:lease, ^repo, ^epoch, _, _}], :ets.lookup(__MODULE__, :lease)),
          do: clear()

        :ets.insert(__MODULE__, {:lease, repo, epoch, mono, wall})

      _ ->
        clear()
    end
  rescue
    DBConnection.ConnectionError -> clear()
  after
    Process.send_after(self(), :renew_credentials, 40)
  end

  defp clear do
    :ets.delete(__MODULE__, :lease)
    :ets.delete_all_objects(Auth)
    :ets.delete_all_objects(Cache)
  end
end
