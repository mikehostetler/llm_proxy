defmodule LLMProxy.Accounting.ChargesTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias LLMProxy.Accounting.UsageTracking
  alias LLMProxy.Schemas.UsageLog
  alias LLMProxy.Storage
  alias LLMProxy.Storage.Repo.SQLite
  alias LLMProxy.TestSupport
  alias LLMProxy.Usage

  defmodule HostRepo do
    defdelegate transaction(fun, opts), to: SQLite
    defdelegate rollback(reason), to: SQLite
    defdelegate insert(change, opts), to: SQLite
    defdelegate update_all(query, changes), to: SQLite
  end

  setup do
    TestSupport.checkout_repo()
    {:ok, key, raw} = Storage.create_key("accounting", %{max_budget_usd: 0.25})

    attrs = %{
      key_id: key.id,
      model: "chat",
      input_tokens: 10,
      output_tokens: 2,
      cache_read_tokens: 3,
      cache_write_tokens: 4,
      cost_usd: 0.25,
      timestamp: DateTime.utc_now(),
      provider: "mock",
      tags: ["test"],
      metadata: %{"trace_id" => "request"}
    }

    %{key: key, raw: raw, attrs: attrs}
  end

  test "one charge updates all totals and the next budget check", %{
    key: key,
    raw: raw,
    attrs: attrs
  } do
    assert :ok = Storage.check_quota(Storage.authenticate(raw))
    assert {:ok, _} = Storage.account_usage(key, attrs)

    assert [%{tags: ["test"], metadata: %{"trace_id" => "request"}, cost_usd: 0.25}] =
             SQLite.all(UsageLog)

    assert %{
             input_tokens: 10,
             output_tokens: 2,
             cache_read_tokens: 3,
             cache_write_tokens: 4,
             total_spend_usd: 0.25
           } = Storage.find_key(raw)

    assert {:error, "Budget exceeded" <> _} = Storage.check_quota(Storage.authenticate(raw))
  end

  test "log-only inserts cannot charge a key", %{raw: raw, attrs: attrs} do
    assert {:ok, _} = Storage.record_usage(Map.put(attrs, :charge_key, true))
    key = Storage.find_key(raw)
    assert key.input_tokens == 0
    assert key.total_spend_usd == 0.0
  end

  test "invalid accounting data leaves both records unchanged", %{key: key, raw: raw} do
    log =
      capture_log(fn ->
        assert :ok = UsageTracking.track_usage(key, "", Usage.new(3, 2))
      end)

    assert log =~ "Usage accounting failed"
    assert [] == SQLite.all(UsageLog)
    assert Storage.find_key(raw).input_tokens == 0
  end

  test "a missing key rolls back the usage insert and reports a failure", %{key: key} do
    assert {:ok, _} = Storage.delete_key(key.id)

    log =
      capture_log(fn ->
        assert :ok = UsageTracking.track_usage(key, "chat", Usage.new(3, 2))
      end)

    assert log =~ "Usage accounting failed"
    assert [] == SQLite.all(UsageLog)
  end

  test "host transactions roll back the counter update if validation fails", %{
    key: key,
    raw: raw,
    attrs: attrs
  } do
    with_host_repo(fn ->
      assert {:error, _} = Storage.account_usage(key, %{attrs | model: ""})
    end)

    assert [] == SQLite.all(UsageLog)
    assert Storage.find_key(raw).input_tokens == 0
  end

  test "host transactions charge once with a normal log insert", %{
    key: key,
    raw: raw,
    attrs: attrs
  } do
    with_host_repo(fn -> assert {:ok, _} = Storage.account_usage(key, attrs) end)
    assert [%{input_tokens: 10}] = SQLite.all(UsageLog)
    assert Storage.find_key(raw).input_tokens == 10
  end

  defp with_host_repo(fun) do
    original = Application.fetch_env!(:llm_proxy, :repo)
    Application.put_env(:llm_proxy, :repo, HostRepo)

    try do
      fun.()
    after
      Application.put_env(:llm_proxy, :repo, original)
    end
  end
end
