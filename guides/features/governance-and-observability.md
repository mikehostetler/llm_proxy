# Governance and Observability

LLMProxy applies authentication, model access, limits, accounting, and tracing at the provider execution boundary. In-process, ReqLLM, [SafeRPC](https://hexdocs.pm/safe_rpc), and HTTP callers therefore receive the same controls.

## API keys

Create an application key through the storage facade:

```elixir
{:ok, api_key, raw_key} =
  LLMProxy.Storage.create_key("production-worker", %{
    allowed_models: ["fast", "coding"]
  })
```

`raw_key` is returned once. LLMProxy uses the hash to authenticate later requests. Deliver the raw key through your normal secret-management channel.

HTTP clients authenticate with either header:

```text
Authorization: Bearer sk-proxy-...
x-api-key: sk-proxy-...
```

In-process callers pass the raw key, an API-key schema/map, or `%LLMProxy.Actor{}`.

The configured master key represents operator access. It bypasses ordinary model and quota checks and should be reserved for bootstrap, administration, and trusted service operations.

### Local authentication

With [bundled storage or a valid PostgreSQL lease](providers-and-routing.md#local-credential-cache),
the first successful lookup reads the enabled key from the database.
The token pool keeps the policy in protected ETS under the key hash.
It never stores raw keys or caches rejected credentials. No new setting
is required.

Use `LLMProxy.Storage.authenticate/1` for request policy. The cached
`conn.assigns.api_key` is a map without the hash, Ecto metadata or usage
totals. Use `LLMProxy.Storage.find_key/1` for the current record.
Configured guardrails, keys with `max_budget_usd`, uncached repositories and
custom storage adapters keep live reads. Window limits still query usage.
Accounting still writes the usage row and key totals.

Use the storage API for key creation, edits, revocation and deletion.
Bundled storage clears local policies before the write and requires one writer.
[PostgreSQL triggers](providers-and-routing.md#postgresql-credential-cache)
expire leases on all instances before commit. Requests already admitted can finish.
An outer transaction around a key edit is unsupported with bundled caching.
Direct SQL and other processes bypass invalidation. For maintenance, stop
traffic and call `LLMProxy.TokenPool.Server.invalidate_credentials/0` after
the commit before you resume traffic.

### Billing writes

Apply migration `20261212000001` before serving requests with bundled
SQLite. Use `mix ecto.migrate` for a Mix checkout. The migration leaves
historical charges and totals unchanged.

The inference path calls `LLMProxy.Storage.account_usage/2`. Bundled SQLite
uses a single insert. A trigger increments the key totals in the same
statement. A missing key aborts the insert.

PostgreSQL uses a single parameterized SQL statement for standard host
repositories. The update returns the key ID to the usage insert. A missing
key produces no insert. A failed insert rolls back the update. The SQL uses
the connection search path and bypasses Ecto query hooks. Keys with an
Ecto schema prefix and repos with custom insert or update defaults keep
the Ecto transaction. Other Ecto repositories also use a transaction. Custom storage adapters still own the
consistency of their two callbacks. `Storage.record_usage/1` is a log-only
operation. It does not change key totals.

The bundled QuackDB server defaults to one Ecto connection. DuckDB can
reject concurrent updates to the same key. One connection serializes
billing transactions in this instance. Keep this default for inference.
An explicit larger pool or another writer can reintroduce conflicts.
Long queries on the same connection can delay charges.

Accounting waits for the database. There is no in-memory billing queue.
The proxy reports a failed write through the accounting exception event.
It does not retry an uncertain charge or fail a completed provider response.
Monitor these events and reconcile failures. Atomic writes keep the two
records consistent, but do not guarantee that every provider call was
recorded. Optional message updates and traces remain separate.

## Model access

Set `allowed_models` on an API key to constrain it to public catalog names:

```elixir
%{
  allowed_models: ["fast", "coding"]
}
```

Clients never need direct access to upstream provider names or credentials. Catalog aliases are the policy boundary.

## Composable limits

Most composable limits operate over stored usage windows. A concurrent-request
limit controls admission without a time window.

```elixir
%{
  budget_limits: [
    LLMProxy.Limit.cost(:day, 10.00),
    LLMProxy.Limit.requests(:minute, 60),
    LLMProxy.Limit.input_tokens(:four_hours, 100_000),
    LLMProxy.Limit.output_tokens(:week, 500_000),
    LLMProxy.Limit.concurrent_requests(8)
  ]
}
```

Supported metrics:

- `:cost_usd`
- `:requests`
- `:input_tokens`
- `:output_tokens`
- `:cache_read_tokens`
- `:cache_write_tokens`
- `:concurrent_requests`

Accounting `input_tokens` excludes separately counted cache reads/writes. OpenAI
wire `prompt_tokens` and Responses `input_tokens` include cached input; LLMProxy
normalizes these once before calculating cost and restores the total when
rendering its internal usage structs back to those protocols. Raw ReqLLM usage
maps already contain wire-total input and are not incremented again.

The Codex accounting repair does not rewrite historical rows or lifetime key
counters. Older Chat rows may count cached input both as regular input and as
cache reads, inflating their estimated cost. Do not infer a provider quota
improvement solely from a drop in proxy cost estimates after upgrading.

Supported windows:

- `:minute`
- `:hour`
- `:four_hours`
- `:day`
- `:week`
- `:month`

A concurrent request occupies one slot until it finishes or its stream ends.
A full key returns HTTP 429 with a retry delay of one second. Local counters
in `LLMProxy.ConcurrencyLimiter.status/0`, `status/1` and the health response
describe only this node. The configured concurrency limit can exceed the
effective limit for keys with a dollar budget.

### PostgreSQL admission

Run migrations through `20261212000005` before upgrading the proxy.
Grant SELECT, INSERT and DELETE on `llm_proxy_request_slots` and EXECUTE
on `llm_proxy_admit` to the application role. Use
one primary, one schema and READ COMMITTED isolation. Drain old instances
before relying on shared enforcement. Pass current key policies to library
calls. Do not wrap a limited request in a database transaction.

With built-in Ecto storage on PostgreSQL, `concurrent_requests` applies
across all nodes. Keys with `max_budget_usd` or any `cost_usd` window get
at most one active request. A zero concurrency limit still blocks all work.
Admission locks the key, checks committed usage and claims a slot in a
short transaction. Simple concurrency limits and lifetime budgets use one
prepared PostgreSQL call. Window and mixed policies can require an extra
call before the full Ecto check. The connection returns to the pool before inference.
Ordinary keys without either policy skip this transaction. Other storage
backends retain local concurrency limits.

This prevents parallel requests from spending the same balance. The final
request can exceed the remaining amount. The proxy records the full actual
charge. It cannot predict the cost of an unfinished response. Token and
request windows alone do not serialize calls. An accounting failure or
missing provider usage can leave recorded spend below actual spend.

### Recovering request slots

A process monitor releases slots on owner exit. If a delete fails, the
proxy retries that slot ID after five seconds. A retry only removes a
slot. It never replays inference or billing.

Use a stable, exclusive Erlang node name for each instance. Start Erlang
distribution before the proxy. Ensure the previous VM has stopped before
assigning its name to a replacement. Two live VMs with the same name can
incorrectly free each other's slots.

Migration `20261212000004` adds a VM identifier to new slots. On startup a
named node removes slots for its own name from earlier VMs. Restarting a
supervisor in the same VM keeps that identifier. Slot age and a lost Erlang
connection do not cause removal. Recovery leaves committed charges intact.
Check provider records for any usage missing after an interrupted request.

For a retired name, an unnamed VM or a legacy slot with no VM identifier,
inspect `id`, `key_id`, `owner_node`, `owner_boot` and `started_at` in
`llm_proxy_request_slots`. Confirm the owner has stopped and reconcile any
outstanding charge before deleting that specific slot by ID.

Stored maps may use equivalent strings such as `"cost_usd"`, `"4h"`, `"24h"`, `"7d"`, and `"30d"`.

Existing fixed quota fields remain supported for four-hour and weekly token/message limits. New integrations should prefer `budget_limits` when they need several metrics or windows.

## Usage and cost

Successful requests record:

- input and output tokens;
- cache read and write tokens;
- estimated USD cost from LLMDB pricing;
- provider and upstream model;
- request duration and time to first token when available;
- public model, tags, metadata, and trace ID;
- the API key and optional message record responsible for the call.

`LLMProxy.Response` exposes usage and routing information to in-process callers:

```elixir
response.usage
response.provider_name
response.model
response.trace_id
response.cache_hit
```

HTTP wire responses retain their protocol shape. The trace ID is returned through `x-request-id` and `x-llm-proxy-trace-id` headers.

## Traces and messages

Content capture is disabled for new API keys. Usage, cost, model, provider, latency, tags, metadata, and trace identifiers remain available when content capture is off.

Set `capture_content: true` only on keys allowed to retain prompts and model output. This enables user-message records and deterministic response caching. Set `trace_requests: true` as well when you need trace records. A trace remains content-free unless both settings are true.

```elixir
{:ok, key, _raw_key} =
  LLMProxy.Storage.create_key("debug-worker", %{
    capture_content: true,
    trace_requests: true
  })

{:ok, key} = LLMProxy.Storage.set_content_capture(key.id, false)
```

The setting controls new message and trace-body writes as well as cache reads and writes. Disabling it does not remove content already stored by a message, trace, or external cache adapter; apply each storage owner's retention policy separately.

Existing installations get the following migration behavior:

- Existing keys with `trace_requests: true` keep content capture enabled. This preserves their explicit full-trace behavior.
- All other existing keys get `capture_content: false`. Their automatic user-message capture stops after migration.
- New keys get `capture_content: false` unless an operator enables it.

LLMProxy does not apply an automatic content-retention period. Define a retention period for your deployment. Delete expired message rows and trace bodies through the storage owner. Deleting an API key through `LLMProxy.Storage.delete_key/1` deletes its messages, traces, feedback, and usage rows in one transaction.

The optional Incant message table marks captured text as sensitive. Local table/detail models and remote SafeRPC results contain only a redacted value. Direct storage access to messages and trace details is an approved-content path and must use operator authorization.

Before enabling body tracing:

- define retention and deletion policy;
- restrict access to trace storage and admin surfaces;
- avoid tracing keys that carry secrets or regulated data unless storage controls permit it;
- understand that metadata and tags may also contain user-defined values.

Message logs and traces share request identifiers so authorized operators can move from aggregate usage to an individual call.

## Feedback

Submit feedback by `request_id` or `trace_id` through:

```text
POST /feedback
POST /v1/feedback
```

The feedback record links to the stored trace and API key. Use it for operator review or downstream evaluation systems; LLMProxy does not bundle a hosted evaluation product.

## Telemetry events

LLMProxy emits `:telemetry` events for routing attempts and circuit-breaker transitions.

Routing event prefixes include:

```elixir
[:llm_proxy, :routing, :attempt, :start]
[:llm_proxy, :routing, :attempt, :stop]
[:llm_proxy, :routing, :attempt, :exception]
[:llm_proxy, :routing, :attempt, :skip]
[:llm_proxy, :routing, :stream_attempt, :start]
```

Circuit event prefixes include:

```elixir
[:llm_proxy, :circuit, :open]
[:llm_proxy, :circuit, :half_open]
[:llm_proxy, :circuit, :closed]
[:llm_proxy, :circuit, :skip]
```

Metadata identifies provider, upstream model, and timeout. Stop and exception events add result-specific measurements or metadata.

Attempt events also include `attempt_number`, `max_attempts`, and `replay_policy`. Failure and route-skip events add `replay_safety`, `replay_decision`, and `replay_reason`. Skip reasons distinguish open circuits from unsupported native protocols without consuming the attempt budget. These values are bounded routing labels and do not include request or response content.

## OpenTelemetry

Provider execution creates spans named by operation, such as:

```text
llm_proxy.provider.call
llm_proxy.provider.stream
```

Spans include provider and model attributes plus the LLMProxy trace ID. HTTP, Ecto, and Req integrations are instrumented through their OpenTelemetry packages.

Standalone releases enable OTLP export when `telemetry.otlp_endpoint` is set in TOML. Without it, trace export is disabled.

## Operational admin

The optional Incant integration presents API keys, provider tokens, traces, messages, and an operations dashboard without making Incant a runtime requirement for the gateway.

See [Admin Integration](admin-integration.md) for topology and access boundaries.
