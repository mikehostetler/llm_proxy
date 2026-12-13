defmodule LLMProxy.ClusterTest do
  use ExUnit.Case, async: false
  alias LLMProxy.{ClusterNode, ConcurrencyLimiter, Drain, Storage}
  alias LLMProxy.ClusterNode.Repo

  @moduletag :e2e
  @moduletag timeout: 180_000
  @moduletag skip: System.get_env("LLM_PROXY_CLUSTER_TEST") != "1"

  defmodule LocalProvider do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, owner) do
      send(owner, {:credential, get_req_header(conn, "authorization")})
      {:ok, body, conn} = read_body(conn)

      if String.contains?(body, "hold-open") do
        send(owner, {:waiting, self()})

        receive do
          :continue -> :ok
        after
          5000 -> raise "test provider timed out"
        end
      end

      body = %{
        id: "chatcmpl-test",
        model: "gpt-4o-mini",
        object: "chat.completion",
        created: 1_700_000_000,
        choices: [
          %{index: 0, message: %{role: "assistant", content: "hello"}, finish_reason: "stop"}
        ],
        usage: %{prompt_tokens: 10, completion_tokens: 1, total_tokens: 11}
      }

      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
    end
  end

  test "connected proxies share credentials and charges across disconnect and rejoin" do
    "/" <> _ = socket = System.fetch_env!("PGHOST")
    "llmbench_" <> _ = db = System.fetch_env!("PGDATABASE")

    opts = [
      database: db,
      socket_dir: socket,
      port: String.to_integer(System.fetch_env!("PGPORT")),
      username: System.fetch_env!("PGUSER"),
      pool_size: 4,
      log: false,
      priv: "priv/repo"
    ]

    {:ok, _} =
      Plug.Cowboy.http(LocalProvider, self(), ip: {127, 0, 0, 1}, port: 0, ref: LocalProvider)

    on_exit(fn -> Plug.Cowboy.shutdown(LocalProvider) end)
    url = "http://127.0.0.1:#{:ranch.get_port(LocalProvider)}/v1"
    cookie = Base.encode16(:crypto.strong_rand_bytes(32))
    {a, an} = peer(cookie, url, opts)
    name = :peer.random_name()
    {b, bn} = peer(cookie, url, opts, "local-test", name)
    assert call(a, Node, :connect, [bn])
    assert [an] == call(b, Node, :list)
    assert %{rows: [[nil]]} = call(a, Repo, :query!, ["SELECT to_regclass('api_keys')::text"])
    :ok = call(a, LLMProxy.ReleaseTasks, :migrate)

    [pa, pb] =
      [a, b]
      |> Enum.map(fn p -> Task.async(fn -> call(p, ClusterNode, :start) end) end)
      |> Task.await_many(30_000)

    assert %{rows: [[1]]} = call(a, Repo, :query!, ["SELECT count(*) FROM provider_tokens"])
    {:ok, key, raw} = call(a, Storage, :create_key, ["cluster"])

    for result <-
          Task.async_stream(1..40, fn i -> request(if(rem(i, 2) == 0, do: pa, else: pb), raw) end,
            max_concurrency: 8
          ) do
      assert {:ok, 200} = result
      assert_receive {:credential, ["Bearer local-test"]}
    end

    for peer <- [a, b] do
      assert call(peer, LLMProxy.TokenPool.Cache, :enabled?)
      assert call(peer, :ets, :info, [LLMProxy.TokenPool.Auth, :size]) == 1
    end

    assert call(a, Node, :disconnect, [bn])
    assert [] == call(b, Node, :list)
    {:ok, _} = call(a, Storage, :set_key_enabled, [key.id, false])
    assert request(pb, raw) == 401
    call(a, Repo, :query!, ["UPDATE provider_tokens SET token='rotated'"])
    {:ok, _} = call(a, Storage, :set_key_enabled, [key.id, true])
    assert request(pb, raw) == 200
    assert_receive {:credential, ["Bearer rotated"]}
    assert call(b, Node, :connect, [an])
    assert [bn] == call(a, Node, :list)
    assert %{draining: true} = call(a, :erpc, :call, [bn, Drain, :start, []])
    assert request(pb, raw) == 503
    assert request(pa, raw) == 200
    assert_receive {:credential, ["Bearer rotated"]}

    {:ok, _, recover} = call(a, Storage, :create_key, ["recover", %{max_budget_usd: 1.0}])
    :ok = call(b, ClusterNode, :hold, [recover])

    call(a, Repo, :query!, [
      "UPDATE llm_proxy_request_slots SET started_at = now() - interval '1 day'"
    ])

    :ok = call(b, ConcurrencyLimiter.Postgres, :init)
    assert request(pa, recover) == 429
    :ok = :peer.stop(b)
    assert request(pa, recover) == 429
    assert request(pa, raw) == 200
    assert_receive {:credential, ["Bearer rotated"]}
    {c, cn} = peer(cookie, url, opts, "rotated", name)
    assert call(c, Node, :connect, [an])
    pc = call(c, ClusterNode, :start)
    assert [cn] == call(a, Node, :list)
    assert request(pc, raw) == 200
    assert_receive {:credential, ["Bearer rotated"]}
    assert %{rows: [[1]]} = call(c, Repo, :query!, ["SELECT count(*) FROM provider_tokens"])

    {:ok, _} = call(a, Storage, :update_key_quota, [key.id, %{max_budget_usd: 0.000001}])
    assert request(pc, raw) == 429
    assert request(pa, raw) == 429

    assert %{rows: [[44, 440, 44, cost]]} =
             call(a, Repo, :query!, [
               "SELECT count(*),sum(input_tokens),sum(output_tokens),sum(cost_usd) FROM usage_log"
             ])

    saved = call(c, Storage, :find_key, [raw])
    assert {saved.input_tokens, saved.output_tokens} == {440, 44}

    expected =
      44 * LLMProxy.Pricing.calculate_cost("gpt-4o-mini", LLMProxy.Usage.new(10, 1), "openai")

    assert expected > 0
    assert_in_delta cost, expected, 1.0e-9
    assert_in_delta cost, saved.total_spend_usd, 1.0e-9

    assert request(pa, recover) == 200
    assert call(c, Storage, :find_key, [recover]).input_tokens == 10
    assert call(a, Node, :disconnect, [cn])
    if System.get_env("CLUSTER_BENCH") == "1", do: benchmark(a, pa, pc)

    assert refresh_pair(a, c) == 1
    check_two_slots(a, pa, pc)
    check_failed_release(a, pa, pc)

    for {policy, after_charge} <- [
          {%{budget_limits: [LLMProxy.Limit.concurrent_requests(1)]}, 200},
          {%{max_budget_usd: expected / 44}, 429},
          {%{budget_limits: [LLMProxy.Limit.cost(:hour, expected / 44)]}, 429}
        ] do
      {:ok, original, secret} = call(a, Storage, :create_key, ["limited", policy])
      first = Task.async(fn -> request(pa, secret, "hold-open") end)
      assert_receive {:waiting, provider}, 3000
      assert request(pc, secret) == 429
      send(provider, :continue)
      assert Task.await(first) == 200
      assert request(pc, secret) == after_charge

      if after_charge == 429 do
        assert {:error, {:limit_exceeded, 1}} = call(c, ConcurrencyLimiter, :acquire, [original])
      end

      charges = if after_charge == 200, do: 2, else: 1
      billed = call(c, Storage, :find_key, [secret])
      assert billed.input_tokens == 10 * charges
      assert_in_delta billed.total_spend_usd, charges * expected / 44, 1.0e-9
    end

    assert %{rows: [[0]]} =
             call(a, Repo, :query!, ["SELECT count(*) FROM llm_proxy_request_slots"])
  end

  defp check_failed_release(a, pa, pc) do
    {:ok, _, raw} = call(a, Storage, :create_key, ["retry", %{max_budget_usd: 1.0}])

    call(a, Repo, :query!, [
      """
      CREATE FUNCTION reject_release() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN RAISE EXCEPTION 'simulated failed slot release'; END $$
      """
    ])

    call(a, Repo, :query!, [
      """
      CREATE TRIGGER reject_release BEFORE DELETE ON llm_proxy_request_slots
      FOR EACH ROW EXECUTE FUNCTION reject_release()
      """
    ])

    assert request(pa, raw) == 200
    call(a, Repo, :query!, ["DROP TRIGGER reject_release ON llm_proxy_request_slots"])
    assert request(pc, raw) == 429

    assert Enum.any?(1..80, fn _ ->
             Process.sleep(100)

             call(a, Repo, :query!, ["SELECT count(*) FROM llm_proxy_request_slots"]).rows == [
               [0]
             ]
           end)

    assert request(pc, raw) == 200
    assert call(a, Storage, :find_key, [raw]).input_tokens == 20
  end

  defp check_two_slots(a, pa, pc) do
    policy = %{budget_limits: [LLMProxy.Limit.concurrent_requests(2)]}
    {:ok, _, raw} = call(a, Storage, :create_key, ["two", policy])
    left = Task.async(fn -> request(pa, raw, "hold-open") end)
    right = Task.async(fn -> request(pc, raw, "hold-open") end)
    assert_receive {:waiting, first}, 3000
    assert_receive {:waiting, second}, 3000
    assert request(pc, raw) == 429
    assert request(pa, raw) == 429
    send(first, :continue)
    send(second, :continue)
    assert [200, 200] == Task.await_many([left, right])
    assert call(a, Storage, :find_key, [raw]).input_tokens == 20
    :ok = call(a, ClusterNode, :abandon, [raw])

    assert Enum.any?(1..100, fn _ ->
             Process.sleep(10)

             call(a, Repo, :query!, ["SELECT count(*) FROM llm_proxy_request_slots"]).rows == [
               [0]
             ]
           end)
  end

  defp timed_request(n, pa, pc, key) do
    port = if rem(n, 2) == 0, do: pa, else: pc
    {us, 200} = :timer.tc(fn -> request(port, key) end)
    us
  end

  defp benchmark(a, pa, pc) do
    policies = [
      plain: %{},
      budget: %{max_budget_usd: 10.0},
      limited: %{budget_limits: [LLMProxy.Limit.concurrent_requests(2)]}
    ]

    keys =
      for {label, policy} <- policies do
        {:ok, _, raw} = call(a, Storage, :create_key, ["bench", policy])
        {label, raw}
      end

    samples =
      for n <- 1..210, {label, raw} <- keys do
        {label, timed_request(n, pa, pc, raw)}
      end

    for {label, raw} <- keys do
      times = samples |> Keyword.get_values(label) |> Enum.drop(10) |> Enum.sort()
      saved = call(a, Storage, :find_key, [raw])
      assert {saved.input_tokens, saved.output_tokens} == {2100, 210}

      assert_in_delta saved.total_spend_usd,
                      210 *
                        LLMProxy.Pricing.calculate_cost(
                          "gpt-4o-mini",
                          LLMProxy.Usage.new(10, 1),
                          "openai"
                        ),
                      1.0e-9

      IO.puts("HTTP us median p95 #{label} #{Enum.at(times, 99)} #{Enum.at(times, 189)}")
    end
  end

  defp refresh_pair(a, c) do
    {:ok, token} =
      call(a, Storage, :add_token, [
        "openai-codex",
        "oauth",
        "old",
        %{refresh_token: "old-refresh", expires_at: DateTime.add(DateTime.utc_now(), -3600)}
      ])

    run = fn p -> Task.async(fn -> call(p, ClusterNode, :refresh, [token]) end) end

    {us, results} =
      :timer.tc(fn ->
        [a, c]
        |> Enum.map(run)
        |> Task.await_many(10_000)
      end)

    count = Enum.sum(results)

    if System.get_env("CLUSTER_BENCH") == "1",
      do: IO.puts("refresh pair us and exchanges #{us} #{count}")

    count
  end

  defp peer(cookie, url, opts, seed \\ "local-test", name \\ :peer.random_name()) do
    args =
      ~w(+S 2:2 -start_epmd false -kernel inet_dist_use_interface {127,0,0,1} -setcookie #{cookie} -pa)c ++
        :code.get_path()

    {:ok, p, n} =
      :peer.start(%{
        name: name,
        host: ~c"127.0.0.1",
        longnames: true,
        connection: :standard_io,
        args: args
      })

    on_exit(fn -> if Process.alive?(p), do: :peer.stop(p) end)
    {:ok, _} = call(p, :application, :ensure_all_started, [:elixir])
    call(p, Code, :require_file, [Path.expand("../../test_support/cluster_node.exs", __DIR__)])
    :ok = call(p, ClusterNode, :prepare, [url, opts, seed])
    {p, n}
  end

  defp call(peer, mod, fun, args \\ []), do: :peer.call(peer, mod, fun, args, 30_000)

  defp request(port, key, content \\ "hi") do
    Req.post!("http://127.0.0.1:#{port}/v1/chat/completions",
      auth: {:bearer, key},
      json: %{model: "gpt-4o-mini", messages: [%{role: "user", content: content}]},
      retry: false
    ).status
  end
end
