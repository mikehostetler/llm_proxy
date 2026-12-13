defmodule LLMProxy.Storage.QuackDBServerTest do
  use ExUnit.Case, async: false

  alias LLMProxy.Storage.QuackDBServer
  alias LLMProxy.Storage.Repo.QuackDB, as: QuackDBRepo

  setup do
    original = Application.get_env(:llm_proxy, QuackDBRepo)

    on_exit(fn ->
      if is_nil(original) do
        Application.delete_env(:llm_proxy, QuackDBRepo)
      else
        Application.put_env(:llm_proxy, QuackDBRepo, original)
      end
    end)
  end

  test "server_options/1 lets QuackDB derive the URI from the endpoint" do
    assert QuackDBServer.server_options(
             endpoint: "quack:localhost:9494",
             uri: "http://127.0.0.1:9494",
             database: ":memory:"
           ) == [endpoint: "quack:localhost:9494", database: ":memory:"]
  end

  test "the bundled server uses one connection for concurrent charges by default" do
    Application.put_env(:llm_proxy, QuackDBRepo, priv: "priv/repo")

    assert :ok = QuackDBServer.update_repo_config(uri: "http://[::1]:9494", token: "generated")

    config = Application.fetch_env!(:llm_proxy, QuackDBRepo)
    assert config[:pool_size] == 1
    assert config[:priv] == "priv/repo"
    assert config[:uri] == "http://[::1]:9494"
    assert config[:token] == "generated"
  end

  test "a server restart updates credentials and preserves explicit repo settings" do
    Application.put_env(:llm_proxy, QuackDBRepo, pool_size: 2, token: "old")
    assert :ok = QuackDBServer.update_repo_config(token: "new")
    config = Application.fetch_env!(:llm_proxy, QuackDBRepo)
    assert config[:pool_size] == 2
    assert config[:token] == "new"
  end
end
