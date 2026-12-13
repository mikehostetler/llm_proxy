# Offline performance checks

Run from the LLMProxy repository after installing test dependencies.
The HTTP benchmark uses loopback listeners and synthetic credentials.
It starts the proxy with a temporary SQLite database. The mock provider
returns fixed Chat Completions text or a short event stream immediately.
No external model or API key is required.

```sh
export MIX_ENV=test ERL_FLAGS="+S 4:4"
SAMPLES=80 mix run --no-start bench/latency.exs
mix run --no-start bench/availability.exs
mix run --no-start bench/limits.exs
mix run --no-start bench/cache_key.exs
mix run --no-start bench/catalog.exs
```

## Read the output

Each HTTP row reports the path, sample count, mean SQL statements per request,
and p50, p95 and p99 latency in milliseconds. The direct path calls the mock
provider. The key path uses a stored key with a model restriction. The limited
path adds a request limit per minute. Each case has ten warmup requests per
path. The runner reverses path order on alternate batches. Use a multiple
of eight for SAMPLES. Three rounds at 80 samples give 3,600 measured requests.

For JSON, measure time until the full response arrives. For streaming,
measure time until the first text arrives, then drain and check the end marker.
A response failure or an upstream dispatch count mismatch aborts the run.
Only compare runs that end with `errors=0`. Subtract the direct median from
the proxy median in each round. Report the median of those differences.
Use a quiet machine for comparisons. Eight simultaneous requests start together
in batches. This is a latency test, not a sustained throughput test.

## Check the cost of each operation

- Availability checks one unavailable account among 1, 100 and 1,000 cached
  accounts. Compare server reductions as well as elapsed time.
- Limits checks one or four hourly limits against 1,000 usage records.
  Expect one SQL statement per check in both cases.
- Cache key compares unconditional hashing with the disabled cache path.
  The cost of the disabled path should stay independent of prompt size.
- Catalog checks one allowed alias with a fixed two-name allowlist while the
  catalog grows. A hidden alias must remain inaccessible.

Keep authentication, quota rejection, account cooldowns and accounting enabled
when comparing revisions. An operator key skips some of these steps. Its
timing does not represent a normal client.

## Measure stream events and credential selection

Run these commands from the repository root with synthetic data.

```sh
ERL_FLAGS="+S 4:4" MIX_ENV=test mix run --no-start bench/events.exs
ERL_FLAGS="+S 4:4" MIX_ENV=test mix run --no-start bench/selection.exs
```

The event test compares a decoded map with a JSON event. Each result is
the median of seven runs of 100,000 events. Reductions count work in the
calling process. They do not measure CPU time.

The selection test uses a temporary SQLite database and one or 32 keys.
It reports the median of five runs of 320 selections. With 16 callers,
elapsed time per selection measures throughput. Use the HTTP test to
measure client latency. The reduction count covers only the pool server.

## Compare in-memory storage

```sh
ERL_FLAGS="+S 4:4" MIX_ENV=test mix run --no-start bench/memory.exs
ERL_FLAGS="+S 4:4" MIX_ENV=test mix run --no-start bench/availability.exs
```

Run the first script in a separate VM. It replaces a persistent term
repeatedly. It uses 1,000 synthetic account snapshots and reports the median
of five runs. Each run reads 32,000 rows or updates one row 100 times.
Sixteen readers share the work. Their result measures elapsed time per
completed lookup, not individual request latency. Task startup affects
the short update test. A GenServer call includes message delivery.

The second script alternates the previous server call and the production
ETS path for seven rounds of 10,000 checks each. Both check the same
unavailable account. Server reductions exclude work in the caller.

## Measure the credential cache

The bundled SQLite repo uses ETS automatically. The selection test counts SQL statements
and token-pool messages in 20 warm selections before each timed case.
The HTTP test includes authentication, quota checks and usage recording.

```sh
ERL_FLAGS="+S 4:4" MIX_ENV=test mix run --no-start bench/selection.exs
ERL_FLAGS="+S 4:4" MIX_ENV=test SAMPLES=24 mix run --no-start bench/latency.exs
```

Run `MIX_ENV=test mix run --no-start bench/drain.exs` to measure the
early shutdown check with zero, 100 and 1,000 active leases. Each measurement
is the median of five batches of 1,000 checks. Lease admission and release
are outside the timer.

## Measure authentication and circuit checks

```sh
ERL_FLAGS="+S 4:4" MIX_ENV=test mix run --no-start bench/auth.exs
ERL_FLAGS="+S 4:4" MIX_ENV=test mix run --no-start bench/breaker.exs
```

The authentication script validates a synthetic bearer key against temporary
SQLite storage. It counts SQL queries and token-pool messages before timing
seven runs of 1,600 checks. The breaker script measures one availability
check and one success report per request over seven runs of 16,000 requests.
Both scripts show median elapsed time per completion for one and 16 callers.
The concurrent result measures throughput.

## Measure request leases and billing

```sh
ERL_FLAGS="+S 4:4" MIX_ENV=test mix run --no-start bench/leases.exs
ERL_FLAGS="+S 4:4" MIX_ENV=test mix run --no-start bench/accounting.exs
ERL_FLAGS="+S 4:4" MIX_ENV=test mix run --no-start bench/accounting.exs quackdb
```

The lease script times admission and release together, including the
cleanup block. It checks that no lease remains after each batch. The
accounting script uses synthetic usage and a temporary database. SQLite
uses four connections. The optional QuackDB run uses the bundled server
on IPv6 loopback and the default repo pool. Prepare the managed DuckDB
binary and its matching Quack extension first. The server skips extension
installation during this benchmark.
It verifies the count, all four token totals, the total cost and the key
balance after 3,201 charges, including one warmup. The SQL count includes
transaction boundaries. SQLite trigger work runs inside the insert.
The script also checks rollback on an invalid usage log and verifies
the balances again after the application restarts.

Elapsed time per completion with concurrent callers measures throughput.
HTTP latency includes a separate network and scheduling cost.

## HTTP request preparation

Run `MIX_ENV=test mix run --no-start bench/http.exs` to measure client setup,
Plug JSON parsing and POST preparation separately. The last step uses an
existing request and runs Req through JSON encoding with a local adapter.
Each result is the median time per operation across 11 batches. Use
`latency.exs` for the full HTTP and SQLite path.

## Profile the request path

Run `MIX_ENV=test ERL_FLAGS="+S 4:4" mix run --no-start bench/profile.exs`
in a fresh VM. This uses four SQLite connections. The historical latency
benchmark keeps eight for comparison. The profiler first measures 300 pairs
of direct and proxied JSON requests. It then adds timers to selected
functions in this VM and measures 300 more proxy requests. It also captures
Finch and Ecto timing events. Each pair of numbers gives the median and
p95 in microseconds. The router includes all stages. Provider time includes
the upstream POST and Finch request. Billing includes the changeset, SQL
queue and query. Avoid adding nested times or subtracting percentiles.

## PostgreSQL billing

Postgrex is a test dependency. Use a fresh local PostgreSQL database owned
by the test role. The script requires an absolute Unix socket directory
and a database name starting with `llmbench_`. It checks for an existing
API key table before applying migrations. It leaves the database for inspection.

```sh
# Set PGHOST, PGPORT and PGUSER for a disposable local cluster first.
export PGDATABASE=llmbench_$(openssl rand -hex 6)
createdb "$PGDATABASE" && MIX_ENV=test ERL_FLAGS="+S 4:4" mix run --no-start bench/accounting.exs postgres
```

The test uses four database connections. It checks the same 3,201 charges
as the SQLite and QuackDB runs. It also forces a PostgreSQL insert failure,
checks a missing key, verifies that metadata and timing fields round-trip,
rolls back an enclosing transaction and reopens the repository. If Ecto SQL
was compiled before Postgrex became available, run
`MIX_ENV=test mix deps.compile ecto_sql --force` once.

The PostgreSQL run also checks that warm authentication and token selection
issue no SQL. It pauses the cache owner, changes credentials through SQL,
checks revocation and rotation, then checks rollback. Query counts exclude
background lease renewals.
