defmodule LLMProxy.Providers.CircuitBreakerTest do
  use ExUnit.Case, async: false

  alias LLMProxy.Providers.{Attempt, CircuitBreaker}

  @attempt %Attempt{
    provider_name: "mock",
    model: "chat",
    failure_threshold: 2,
    cooldown_ms: 60_000
  }

  setup do
    CircuitBreaker.reset()
    on_exit(fn -> CircuitBreaker.reset() end)
    :ok
  end

  test "healthy requests need no server reply or stored row" do
    :sys.suspend(CircuitBreaker)

    try do
      assert CircuitBreaker.available?(@attempt)
      assert :ok = CircuitBreaker.success(@attempt)
      refute :ets.member(CircuitBreaker, Attempt.key(@attempt))
    after
      :sys.resume(CircuitBreaker)
    end
  end

  test "success clears a partial failure and a recovered probe" do
    CircuitBreaker.failure(@attempt)
    assert CircuitBreaker.available?(@attempt)
    assert :ok = CircuitBreaker.success(@attempt)
    assert CircuitBreaker.status(@attempt).failures == 0
    CircuitBreaker.failure(@attempt)
    CircuitBreaker.failure(@attempt, 0)
    assert CircuitBreaker.status(@attempt).state == :open
    assert CircuitBreaker.available?(@attempt)
    assert CircuitBreaker.status(@attempt).state == :half_open
    CircuitBreaker.success(@attempt)
    assert CircuitBreaker.status(@attempt) == %CircuitBreaker{}
  end

  test "concurrent failures open only the matching deployment until reset" do
    1..2
    |> Task.async_stream(fn _ -> CircuitBreaker.failure(@attempt) end)
    |> Enum.each(fn result -> assert result == {:ok, :ok} end)

    refute CircuitBreaker.available?(@attempt)
    assert CircuitBreaker.available?(%{@attempt | model: "other"})
    assert :ok = CircuitBreaker.reset()
    assert CircuitBreaker.available?(@attempt)
  end
end
