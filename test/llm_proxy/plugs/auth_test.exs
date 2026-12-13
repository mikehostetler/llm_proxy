defmodule LLMProxy.Plugs.AuthTest do
  use ExUnit.Case

  import Plug.Test
  import Plug.Conn

  alias LLMProxy.Plugs.Auth
  alias LLMProxy.Schemas.ApiKey
  alias LLMProxy.Storage
  alias LLMProxy.Storage.Repo
  alias LLMProxy.Storage.Repo.SQLite

  alias LLMProxy.TokenPool.Auth, as: AuthTable
  alias LLMProxy.TokenPool.Server

  alias Ecto.Adapters.SQL.Sandbox

  @master_key "test-master-key-xyz"

  setup do
    :ok = Sandbox.checkout(SQLite)
    :ok = LLMProxy.TestSupport.allow_token_pool()
    Application.put_env(:llm_proxy, :master_key, @master_key)

    on_exit(fn ->
      Application.delete_env(:llm_proxy, :master_key)
    end)
  end

  defp call_auth(conn) do
    Auth.call(conn, Auth.init([]))
  end

  defp auth(raw) do
    conn(:get, "/") |> put_req_header("authorization", "Bearer " <> raw) |> call_auth()
  end

  test "accounting keeps a warm policy and fresh counters" do
    {:ok, key, raw} = Storage.create_key("warm")
    policy = auth(raw).assigns.api_key
    assert [{_, ^policy}] = :ets.lookup(AuthTable, key.hash)
    refute Map.has_key?(policy, :hash)
    refute Map.has_key?(policy, :total_spend_usd)
    refute :ets.member(AuthTable, raw)

    :sys.suspend(Server)

    try do
      Storage.update_key_usage(policy, %{input: 10, output: 4, cost_usd: 0.5})
      assert Storage.authenticate(raw) == policy
    after
      :sys.resume(Server)
    end

    assert %{input_tokens: 10, output_tokens: 4, total_spend_usd: 0.5} = Storage.find_key(raw)
  end

  test "edits, disable, re-enable and delete take effect on the next request" do
    {:ok, key, raw} = Storage.create_key("edit")
    refute auth(raw).halted
    {:ok, _} = Storage.update_key_models(key.id, ["allowed"])
    assert {:error, _} = Storage.check_model_access(auth(raw).assigns.api_key, "blocked")
    {:ok, _} = Storage.set_content_capture(key.id, true)
    assert auth(raw).assigns.api_key.capture_content
    {:ok, _} = Storage.update_key_quota(key.id, %{quota_4h_messages: 0})
    assert {:error, _} = Storage.check_quota(auth(raw).assigns.api_key)
    {:ok, _} = Storage.set_key_enabled(key.id, false)
    assert auth(raw).status == 401
    {:ok, _} = Storage.set_key_enabled(key.id, true)
    refute auth(raw).halted
    {:ok, _} = Storage.delete_key(key.id)
    assert auth(raw).status == 401
  end

  test "a lifetime budget reads spend after accounting" do
    {:ok, key, raw} = Storage.create_key("budget")
    assert :ok = Storage.check_quota(Storage.authenticate(raw))
    {:ok, _} = Storage.update_key_quota(key.id, %{max_budget_usd: 1.0})
    assert :ok = Storage.check_quota(Storage.authenticate(raw))
    Storage.update_key_usage(key, %{input: 1, output: 1, cost_usd: 1.0})
    assert {:error, "Budget exceeded" <> _} = Storage.check_quota(Storage.authenticate(raw))
    refute :ets.member(AuthTable, key.hash)
  end

  test "bulk revocation and invalid keys leave no positive entry" do
    {:ok, key, raw} = Storage.create_key("bulk")
    refute auth(raw).halted
    {_, _} = Repo.update_all(ApiKey, set: [enabled: false])
    assert auth(raw).status == 401
    assert auth("unknown").status == 401
    refute :ets.member(AuthTable, key.hash)
    assert :ets.info(AuthTable, :size) == 0
  end

  test "explicit invalidation drops a policy after direct maintenance" do
    {:ok, key, raw} = Storage.create_key("maintenance")
    refute auth(raw).halted
    {:ok, _} = SQLite.update(Ecto.Changeset.change(key, enabled: false))
    :ok = Server.invalidate_credentials()
    assert auth(raw).status == 401
  end

  test "guardrails receive the current record even if a policy was cached" do
    {:ok, key, raw} = Storage.create_key("guarded")
    refute auth(raw).halted
    Storage.update_key_usage(key, %{input: 9, output: 3})
    old = Application.fetch_env(:llm_proxy, :guardrails)

    on_exit(fn ->
      case old do
        :error -> Application.delete_env(:llm_proxy, :guardrails)
        {:ok, value} -> Application.put_env(:llm_proxy, :guardrails, value)
      end
    end)

    Application.put_env(:llm_proxy, :guardrails, [__MODULE__])
    assert %ApiKey{input_tokens: 9, output_tokens: 3} = Storage.authenticate(raw)
  end

  describe "missing API key" do
    test "returns 401 when no auth header" do
      conn = conn(:get, "/") |> call_auth()

      assert conn.status == 401
      assert conn.halted

      assert %{
               "error" => %{
                 "message" => "Missing API key",
                 "type" => "authentication_error",
                 "code" => "authentication_error",
                 "status" => 401
               }
             } = Jason.decode!(conn.resp_body)
    end

    test "returns 401 with empty Authorization header" do
      conn =
        conn(:get, "/")
        |> put_req_header("authorization", "")
        |> call_auth()

      assert conn.status == 401
      assert conn.halted
    end
  end

  describe "master key" do
    test "accepts master key via Bearer token" do
      conn =
        conn(:get, "/")
        |> put_req_header("authorization", "Bearer #{@master_key}")
        |> call_auth()

      refute conn.halted
      assert conn.assigns.api_key.id == "master"
      assert conn.assigns.api_key.name == "Master"
      assert conn.assigns.api_key.quota_4h_input == nil
      assert conn.assigns.api_key.allowed_models == nil
    end

    test "accepts master key via x-api-key header" do
      conn =
        conn(:get, "/")
        |> put_req_header("x-api-key", @master_key)
        |> call_auth()

      refute conn.halted
      assert conn.assigns.api_key.id == "master"
    end
  end

  describe "API key from storage" do
    test "accepts valid API key" do
      {:ok, key, raw_key} = Storage.create_key("test-user")

      conn =
        conn(:get, "/")
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> call_auth()

      refute conn.halted
      assert conn.assigns.api_key.id == key.id
      assert conn.assigns.api_key.name == "test-user"
    end

    test "accepts valid API key via x-api-key" do
      {:ok, key, raw_key} = Storage.create_key("alt-header-user")

      conn =
        conn(:get, "/")
        |> put_req_header("x-api-key", raw_key)
        |> call_auth()

      refute conn.halted
      assert conn.assigns.api_key.id == key.id
    end

    test "returns 401 for invalid API key" do
      conn =
        conn(:get, "/")
        |> put_req_header("authorization", "Bearer sk-proxy-invalid-key")
        |> call_auth()

      assert conn.status == 401
      assert conn.halted
      assert get_in(Jason.decode!(conn.resp_body), ["error", "message"]) == "Invalid API key"
    end

    test "returns 401 for a disabled API key" do
      {:ok, key, raw_key} = Storage.create_key("disabled-user")
      assert {:ok, _key} = Storage.set_key_enabled(key.id, false)

      conn =
        conn(:get, "/")
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> call_auth()

      assert conn.status == 401
      assert conn.halted
      assert get_in(Jason.decode!(conn.resp_body), ["error", "message"]) == "Invalid API key"
    end
  end

  describe "header precedence" do
    test "Authorization header takes precedence over x-api-key" do
      {:ok, _key, raw_key} = Storage.create_key("precedence-user")

      conn =
        conn(:get, "/")
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("x-api-key", "wrong-key")
        |> call_auth()

      refute conn.halted
      assert conn.assigns.api_key.name == "precedence-user"
    end
  end
end
