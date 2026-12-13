defmodule LLMProxy.Providers.CircuitBreaker do
  @moduledoc """
  Only deployments with failures need a row. The server serializes state
  changes and probes. Healthy requests check ETS directly.
  """

  use GenServer

  alias LLMProxy.Providers.Attempt
  alias LLMProxy.Telemetry

  defstruct state: :closed, failures: 0, opened_at: nil, cooldown_ms: nil

  @type state :: :closed | :open | :half_open
  @type t :: %__MODULE__{
          state: state(),
          failures: non_neg_integer(),
          opened_at: integer() | nil,
          cooldown_ms: non_neg_integer() | nil
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, %{}, Keyword.put_new(opts, :name, __MODULE__))

  @spec available?(Attempt.t()) :: boolean()
  def available?(%Attempt{} = attempt) do
    not :ets.member(__MODULE__, Attempt.key(attempt)) or
      GenServer.call(__MODULE__, {:available?, attempt})
  end

  @spec success(Attempt.t()) :: :ok
  def success(%Attempt{} = attempt) do
    if :ets.member(__MODULE__, Attempt.key(attempt)) do
      GenServer.call(__MODULE__, {:success, attempt})
    else
      :ok
    end
  end

  @spec failure(Attempt.t(), non_neg_integer() | nil) :: :ok
  def failure(%Attempt{} = attempt, cooldown_ms \\ nil) do
    # Publish a failure before the caller can try this deployment again.
    GenServer.call(__MODULE__, {:failure, attempt, cooldown_ms})
  end

  @spec status(Attempt.t()) :: t()
  def status(%Attempt{} = attempt),
    do: GenServer.call(__MODULE__, {:status, Attempt.key(attempt)})

  @spec reset() :: :ok
  def reset, do: GenServer.call(__MODULE__, :reset)

  @impl GenServer
  def init(_) do
    opts = [:set, :protected, read_concurrency: true]
    opts = if self() == Process.whereis(__MODULE__), do: [:named_table | opts], else: opts
    {:ok, :ets.new(__MODULE__, opts)}
  end

  @impl GenServer
  def handle_call({:available?, attempt}, _from, breakers) do
    key = Attempt.key(attempt)
    breaker = lookup(breakers, key)

    case breaker.state do
      :open ->
        if cooldown_elapsed?(breaker, attempt) do
          breaker = %{breaker | state: :half_open}
          Telemetry.emit([:circuit, :half_open], attempt)
          :ets.insert(breakers, {key, breaker})
          {:reply, true, breakers}
        else
          Telemetry.emit([:circuit, :skip], attempt)
          {:reply, false, breakers}
        end

      _state ->
        {:reply, true, breakers}
    end
  end

  def handle_call({:status, key}, _from, breakers) do
    {:reply, lookup(breakers, key), breakers}
  end

  def handle_call(:reset, _from, breakers) do
    :ets.delete_all_objects(breakers)
    {:reply, :ok, breakers}
  end

  def handle_call({:success, attempt}, _from, breakers) do
    key = Attempt.key(attempt)
    breaker = lookup(breakers, key)

    if breaker.state != :closed do
      Telemetry.emit([:circuit, :closed], attempt)
    end

    :ets.delete(breakers, key)
    {:reply, :ok, breakers}
  end

  def handle_call({:failure, attempt, cooldown_ms}, _from, breakers) do
    key = Attempt.key(attempt)
    breaker = lookup(breakers, key)
    failures = breaker.failures + 1

    breaker =
      if failures >= attempt.failure_threshold do
        Telemetry.emit([:circuit, :open], attempt, %{failures: failures})

        %__MODULE__{
          state: :open,
          failures: failures,
          opened_at: now_ms(),
          cooldown_ms: cooldown_ms
        }
      else
        %{breaker | failures: failures}
      end

    :ets.insert(breakers, {key, breaker})
    {:reply, :ok, breakers}
  end

  defp lookup(breakers, key) do
    case :ets.lookup(breakers, key) do
      [] -> %__MODULE__{}
      [{_, breaker}] -> breaker
    end
  end

  defp cooldown_elapsed?(
         %__MODULE__{opened_at: opened_at, cooldown_ms: breaker_cooldown},
         %Attempt{cooldown_ms: attempt_cooldown}
       )
       when is_integer(opened_at) do
    now_ms() - opened_at >= (breaker_cooldown || attempt_cooldown)
  end

  defp cooldown_elapsed?(_breaker, _attempt), do: true

  defp now_ms, do: System.monotonic_time(:millisecond)
end
