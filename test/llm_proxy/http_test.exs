defmodule LLMProxy.HTTPTest do
  use ExUnit.Case, async: true

  import Plug.Test

  alias LLMProxy.HTTP

  defmodule Echo do
    def run(%{url: %{path: "/error"}} = request),
      do: {request, %Req.TransportError{reason: :closed}}

    def run(request) do
      assert request.method == :post
      assert Req.Request.get_header(request, "x-id") == ["test"]
      assert Req.Request.get_header(request, "content-type") == ["application/json"]

      {request,
       Req.Response.new(status: 201, body: Jason.decode!(IO.iodata_to_binary(request.body)))}
    end
  end

  test "post_json runs the configured steps and adapter with a fresh body" do
    req = Req.new(adapter: Echo, headers: [{"x-id", "test"}], json: %{"old" => true})

    for n <- 1..2 do
      assert {:ok, %{status: 201, body: %{"id" => ^n}}} = HTTP.post_json(req, %{id: n})
    end
  end

  test "post_json returns the adapter error" do
    error = %Req.TransportError{reason: :closed}
    req = Req.new(url: "/error", adapter: Echo, retry: false)
    assert {:error, ^error} = HTTP.post_json(req, %{})
  end

  test "send_json/3 writes JSON responses" do
    conn = HTTP.send_json(conn(:get, "/"), 201, %{ok: true})

    assert conn.status == 201
    assert Plug.Conn.get_resp_header(conn, "content-type") == ["application/json; charset=utf-8"]
    assert Jason.decode!(conn.resp_body) == %{"ok" => true}
  end
end
