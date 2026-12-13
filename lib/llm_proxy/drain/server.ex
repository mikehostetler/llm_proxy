defmodule LLMProxy.Drain.Server do
  @moduledoc false

  use GenServer

  @type work_kind :: :request | :stream | :agent
  @sweep_ms 30_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, [], Keyword.put_new(opts, :name, __MODULE__))
  end

  @spec start(keyword()) :: map()
  def start(opts \\ []), do: GenServer.call(__MODULE__, {:start, opts})

  @spec cancel() :: map()
  def cancel, do: GenServer.call(__MODULE__, :cancel)

  @spec draining?() :: boolean()
  def draining? do
    is_nil(Process.whereis(__MODULE__)) or :persistent_term.get({__MODULE__, :draining}, true)
  end

  @spec status() :: map()
  def status, do: GenServer.call(__MODULE__, :status)

  @spec enter(work_kind(), map()) :: {:ok, reference()} | {:error, :draining}
  def enter(kind, _meta \\ %{}) do
    ref = make_ref()
    # Register first. Either the drain sees this lease, or we see its closed
    # gate and remove the lease before the caller can start work.
    :ets.insert(__MODULE__, {ref, self(), normalize_kind(kind)})

    if draining?() do
      leave(ref)
      {:error, :draining}
    else
      {:ok, ref}
    end
  end

  @spec leave(reference()) :: :ok
  def leave(ref) do
    :ets.delete(__MODULE__, ref)
    :ok
  end

  @spec await_empty(timeout()) :: :ok | {:error, :timeout}
  def await_empty(timeout \\ 30_000)
  def await_empty(:infinity), do: wait(:infinity)

  def await_empty(timeout) when is_integer(timeout) and timeout >= 0 do
    wait(System.monotonic_time(:millisecond) + timeout)
  end

  # Only shutdown callers wait. The request path never needs to notify them.
  defp wait(deadline) do
    if status().serving do
      remaining =
        if deadline == :infinity, do: 10, else: deadline - System.monotonic_time(:millisecond)

      if remaining > 0 do
        Process.sleep(min(10, remaining))
        wait(deadline)
      else
        {:error, :timeout}
      end
    else
      :ok
    end
  end

  @impl true
  def init(_) do
    opts = [:set, :public, write_concurrency: true]
    opts = if self() == Process.whereis(__MODULE__), do: [:named_table | opts], else: opts
    table = :ets.new(__MODULE__, opts)
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, set_draining(%{table: table}, false)}
  end

  defp set_draining(state, value) do
    if state.table == __MODULE__, do: :persistent_term.put({__MODULE__, :draining}, value)
    Map.put(state, :draining, value)
  end

  @impl true
  def handle_call({:start, _opts}, _from, state) do
    state = set_draining(state, true)
    {:reply, status(state), state}
  end

  def handle_call(:cancel, _from, state) do
    state = set_draining(state, false)
    {:reply, status(state), state}
  end

  def handle_call(:status, _from, state), do: {:reply, status(state), state}

  @impl true
  def handle_info(:sweep, state) do
    live_kinds(state.table)
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  # A killed owner can skip its after block. Ignore and reap those leases
  # on every status check and periodically when nobody checks status.
  defp live_kinds(table) do
    Enum.reduce(:ets.tab2list(table), [], fn {ref, owner, kind}, kinds ->
      if Process.alive?(owner) do
        [kind | kinds]
      else
        :ets.delete(table, ref)
        kinds
      end
    end)
  end

  defp status(state) do
    kinds = live_kinds(state.table)
    counts = Enum.frequencies(kinds)

    %{
      draining: state.draining,
      ready: not state.draining,
      serving: kinds != [],
      active: %{
        total: length(kinds),
        requests: Map.get(counts, :request, 0),
        streams: Map.get(counts, :stream, 0),
        agents: Map.get(counts, :agent, 0)
      }
    }
  end

  defp normalize_kind(kind) when kind in [:request, :stream, :agent], do: kind
  defp normalize_kind(_kind), do: :request
end
