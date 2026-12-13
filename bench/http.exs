# MIX_ENV=test mix run --no-start bench/http.exs
true = Mix.env() == :test

defmodule HTTPBench do
  alias LLMProxy.Plugs.JSONBodyParser
  alias LLMProxy.Providers.HTTPResult

  # Exercise Req's normal steps and stop at the transport boundary.
  def run(%{method: :post} = req) do
    {req, Req.Response.new(status: 200, body: %{bytes: IO.iodata_length(req.body)})}
  end

  def measure(label, n, f) do
    for _ <- 1..30, do: f.()

    samples =
      for _ <- 1..11 do
        {us, _} = :timer.tc(fn -> Enum.each(1..n, fn _ -> f.() end) end)
        us / n
      end

    IO.puts("#{label} #{Float.round(Enum.at(Enum.sort(samples), 5), 3)} us")
  end

  def check(size, n) do
    body = %{
      "model" => "local",
      "messages" => [%{"role" => "user", "content" => String.duplicate("x", size)}]
    }

    raw = Jason.encode!(body)

    conn =
      Plug.Test.conn(:post, "/", raw)
      |> Plug.Conn.put_req_header("content-type", "application/json")

    parse = fn -> JSONBodyParser.call(conn, []).body_params end
    ^body = parse.()
    req = request()
    bytes = byte_size(raw)
    post = fn -> HTTPResult.post(req, body, nil) end
    {:ok, %{response: %{bytes: ^bytes}}} = post.()
    measure("parse #{size}", n, parse)
    measure("prepare POST #{size}", n, post)
  end

  def request do
    LLMProxy.HTTP.new(
      url: "https://example.org/v1/chat/completions",
      adapter: __MODULE__,
      headers: [{"authorization", "Bearer local"}, {"content-type", "application/json"}],
      receive_timeout: 60_000
    )
  end
end

Application.put_env(:llm_proxy, :outbound_proxy, false)

Application.put_env(:llm_proxy, :outbound_no_proxy, [
  "localhost",
  "internal.io",
  "example.org",
  "proxy.internal"
])

LLMProxy.HTTP.init_client()
HTTPBench.measure("request setup", 5000, &HTTPBench.request/0)
HTTPBench.check(128, 3000)
HTTPBench.check(65_536, 150)
