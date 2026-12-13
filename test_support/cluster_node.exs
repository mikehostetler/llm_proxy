defmodule LLMProxy.ClusterNode do
  defmodule Repo do
    use Ecto.Repo, otp_app: :llm_proxy, adapter: Ecto.Adapters.Postgres
  end

  def prepare(url, opts, seed) do
    Logger.configure(level: :warning)
    Application.put_env(:opentelemetry, :traces_exporter, :none)
    Application.put_env(:llm_proxy, Repo, opts)
    Application.put_env(:llm_proxy, :repo, Repo)
    Application.put_env(:llm_proxy, :http, port: 0)
    Application.put_env(:llm_proxy, :provider_usage_auto_refresh, false)
    Application.put_env(:llm_proxy, :outbound_proxy, false)

    Application.put_env(:llm_proxy, :providers, %{
      "openai" => %{base_url: url, api_keys: seed}
    })

    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, pid} = Repo.start_link()
    Process.unlink(pid)
    :ok
  end

  def hold(raw) do
    owner = spawn(fn -> Process.sleep(:infinity) end)

    {:ok, %{slot: slot}} =
      LLMProxy.ConcurrencyLimiter.acquire(LLMProxy.Storage.find_key(raw), owner)

    true = is_binary(slot)
    :ok
  end

  def abandon(raw) do
    Task.async(fn ->
      {:ok, %{slot: slot}} = LLMProxy.ConcurrencyLimiter.acquire(LLMProxy.Storage.find_key(raw))
      true = is_binary(slot)
      :ok
    end)
    |> Task.await()
  end

  def refresh(token) do
    count = :counters.new(1, [])

    {:ok, %{token: "new"}} =
      LLMProxy.Providers.OpenAICodex.OAuth.refresh_if_needed(token, fn _, _ ->
        :counters.add(count, 1, 1)
        Process.sleep(25)

        {:ok,
         %{
           "access" => "new",
           "refresh" => "new-refresh",
           "expires" => System.system_time(:millisecond) + 3_600_000,
           "accountId" => "local"
         }}
      end)

    :counters.get(count, 1)
  end

  def start do
    {:ok, _} = Application.ensure_all_started(:llm_proxy)
    :ranch.get_port(LLMProxy.HTTP.Router.HTTP)
  end
end
