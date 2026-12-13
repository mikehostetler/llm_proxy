# Library Mode

Library mode embeds LLMProxy in an existing Elixir application. The host application owns storage and supervision; LLMProxy supplies provider execution, routing, authentication, accounting, and optional HTTP routes.

Use this mode when calls originate inside one application or when an existing Phoenix endpoint should expose the gateway.

## Host application configuration

Point LLMProxy at the host repo. The repo must already be supervised by the host application.

```elixir
# config/runtime.exs
config :llm_proxy,
  repo: MyApp.Repo,
  http_enabled: false,
  master_key: System.fetch_env!("LLM_PROXY_MASTER_KEY"),
  providers: %{
    "openai" => %{api_keys: System.fetch_env!("OPENAI_API_KEYS")},
    "anthropic" => %{api_keys: System.fetch_env!("ANTHROPIC_API_KEYS")}
  },
  models: [
    fast: [
      routing: :ordered,
      routes: [
        [to: :openai, model: "gpt-4.1-mini"],
        [to: :anthropic, model: "claude-3-5-haiku-20241022", order: 2]
      ]
    ]
  ]
```

Set `http_enabled: false` unless you intentionally want LLMProxy to start its own Cowboy listener. Phoenix-mounted routes do not require that listener.

LLMProxy detects the configured repo adapter through `repo.__adapter__/0`. The storage implementation supports SQLite, PostgreSQL, MySQL-compatible adapters, and QuackDB/DuckDB. Database adapter dependencies belong to the host application.

Provider-token encryption does not require a custom Ecto type or repo. Configure
`LLMProxy.Provider.TokenCodec.AESGCM` with a separate 32-byte keyring. Keep the
active and prior keys available during rotation. See the configuration reference
for the complete codec options.

## Migrations

With Igniter installed, add LLMProxy's migration path to the host aliases:

```bash
mix igniter.install llm_proxy
```

The installer adds `mix llm_proxy.migrate` and updates conventional `ecto.setup` and test aliases to include both migration directories:

```text
priv/repo/migrations
deps/llm_proxy/priv/repo/migrations
```

Run migrations:

```bash
mix llm_proxy.migrate
```

Without Igniter, pass both paths explicitly:

```bash
mix ecto.migrate \
  --migrations-path priv/repo/migrations \
  --migrations-path deps/llm_proxy/priv/repo/migrations
```

Release migration code should pass both directories to `Ecto.Migrator.run/4`. Do not copy LLMProxy migrations into the host directory; keeping the dependency path avoids duplicate versions and makes upgrades explicit.

## In-process calls

`LLMProxy.chat/2` accepts a prompt, a message list, or a `ReqLLM.Context`:

```elixir
{:ok, response} =
  LLMProxy.chat("Summarize the last deployment",
    model: "fast",
    api_key: llm_proxy_key,
    temperature: 0.2,
    max_tokens: 400,
    metadata: %{"deployment_id" => "dep_123"},
    tags: ["operations"]
  )

text = ReqLLM.Response.text(response.message)
trace_id = response.trace_id
usage = response.usage
```

Pass either:

- `:api_key` with a raw LLMProxy key or an existing API-key schema/map; or
- `:actor` with `%LLMProxy.Actor{}`.

The key determines model access, quotas, budget and concurrent-request limits,
attribution, and stored usage. The master key is accepted for bootstrap and
operator calls but should not be distributed to ordinary clients.

## ReqLLM provider

LLMProxy registers itself as the ReqLLM provider `:llm_proxy` when the application starts:

```elixir
model = %{
  provider: :llm_proxy,
  id: "fast",
  model: "fast"
}

{:ok, response} =
  ReqLLM.Generation.generate_text(model, "Hello",
    api_key: llm_proxy_key
  )

ReqLLM.Response.text(response)

{:ok, stream_response} =
  ReqLLM.Generation.stream_text(model, "Hello",
    api_key: llm_proxy_key
  )

ReqLLM.StreamResponse.text(stream_response)
```

Both calls execute in-process. Streaming uses ReqLLM's `:in_process` transport, so routing, guardrails, accounting, telemetry, and concurrency leases apply without a Finch request. This is useful when application code already speaks ReqLLM and should gain LLMProxy controls without an HTTP round trip.

Buffered calls can also target a remote LLMProxy host by passing `:safe_rpc`. Streaming does not support SafeRPC and returns an error when that option is present.

## Phoenix routes

Add Phoenix as a dependency in the host, then import LLMProxy's router macros:

```elixir
defmodule MyAppWeb.Router do
  use MyAppWeb, :router
  use LLMProxy.Router

  scope "/" do
    pipe_through :api
    llm_proxy "/llm", setup: false
  end
end
```

The mount exposes core routes below `/llm`, including:

```text
/llm/v1/models
/llm/v1/chat/completions
/llm/v1/messages
/llm/v1/responses
/llm/v1/moderations
/llm/v1/feedback
```

Generation, moderation, and feedback routes authenticate with `Authorization: Bearer <key>` or `x-api-key`. Model listing is public. Setup helper routes remain disabled unless `setup: true` is passed.

## SafeRPC calls

A remote BEAM consumer can call the same execution path over a Unix socket with [SafeRPC](https://hexdocs.pm/safe_rpc):

```elixir
{:ok, request} = LLMProxy.Provider.chat_request("Hello", model: "fast")

{:ok, response} =
  SafeRPC.call(socket, {LLMProxy, :chat}, request,
    meta: %{api_key: llm_proxy_key},
    timeout: 30_000
  )
```

Configure `:rpc_socket` in the LLMProxy host to start its SafeRPC server. The socket is also the boundary used by the optional Incant admin host.

## Custom storage

Advanced hosts can replace the Ecto-backed implementation:

```elixir
config :llm_proxy,
  storage: MyApp.LLMProxyStorage
```

The module implements `LLMProxy.Storage.Adapter`. Keep provider execution independent of the storage implementation; callers should use the public `LLMProxy.Storage` facade rather than concrete repo modules.

## Continue reading

- [Providers and Routing](../features/providers-and-routing.md)
- [Governance and Observability](../features/governance-and-observability.md)
- [Admin Integration](../features/admin-integration.md)
- [Architecture](../internals/architecture.md)

## Erlang clusters

Run one LLMProxy supervision tree on each host application node. Use
a shared PostgreSQL primary and the same schema. Start the host repo
before LLMProxy on each node. Run migrations once before starting traffic.
Keep the routing configuration, master key and token keyring consistent.
Use the [PostgreSQL credential cache](../features/providers-and-routing.md#postgresql-credential-cache)
with its triggers in place. Bundled databases are for single writers.

The host application manages Erlang distribution, discovery and load
balancing. Give each node a unique, stable name for
[slot recovery](../features/governance-and-observability.md#recovering-request-slots).
Only reuse the name after the old VM stops. Use a private network, a shared
secret cookie and TLS distribution across hosts. The standalone release
template disables distribution by default. Do not expose Erlang distribution
or the admin socket to public clients.

| Scope | Behavior |
|---|---|
| PostgreSQL | API keys, provider credentials, cooldowns, request slots, usage logs and key totals are shared. Credential invalidation continues during an Erlang network split if both nodes can reach the primary. |
| Each node | ETS, drain mode, health counters, circuit breakers, route selection and provider usage polling run locally. |
| Each request | A completed charge updates totals and inserts a usage row atomically. [PostgreSQL admission](../features/governance-and-observability.md#postgresql-admission) serializes requests per dollar-budgeted key. One request can exceed the remaining balance. |

PostgreSQL serializes environment token seeding at startup with a transaction
advisory lock. Use the default READ COMMITTED isolation level. Remove old
seeds from every deployment before rotating or deleting credentials. A
restarted node with an old seed can add it again. For database-managed
credentials, omit seeds after provisioning. Store each Codex account once.
When a credential needs refresh, the proxy locks its PostgreSQL row and
reads it again. A waiter reuses the new credential. The lock holds one
connection during the OAuth exchange. A provider rotation followed by a
failed database commit can require a new sign-in.

For a rolling replacement, remove the target node from traffic. From a
trusted connected node, drain it and wait for active requests to finish.

```elixir
:erpc.call(target, LLMProxy.Drain, :start, [])
:erpc.call(target, LLMProxy.Drain, :await_empty, [30_000], 35_000)
```

Proceed only after `:ok`. Start the replacement, check its readiness and
restore traffic. A node failure can interrupt an active stream.

### Verify locally

Use a disposable PostgreSQL server with a private Unix socket. Set
`PGHOST` to its absolute socket directory and set `PGUSER` and `PGPORT`.
Choose an unused private EPMD port. From the project root run the following
commands with test configuration and no provider secrets.

```sh
export ERL_EPMD_PORT=44637 ERL_EPMD_ADDRESS=127.0.0.1
export PGDATABASE=llmbench_$(openssl rand -hex 6)
createdb "$PGDATABASE"
epmd -address 127.0.0.1 -port "$ERL_EPMD_PORT" -daemon
LLM_PROXY_CLUSTER_TEST=1 MIX_ENV=test mix test --only e2e test/e2e/cluster_test.exs
epmd -port "$ERL_EPMD_PORT" -kill
```

The test starts two loopback Erlang nodes and a local HTTP provider.
It checks concurrent boot, concurrent inference, disconnect, credential
changes, reconnect, remote drain, replacement, budget enforcement and
billing. Dispose of the test database after verification.
