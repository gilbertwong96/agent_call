defmodule AgentCall.SupportTest do
  use ExUnit.Case, async: false

  setup do
    server = AgentCall.TestHTTPServer.start()
    on_exit(fn -> AgentCall.TestHTTPServer.stop(server) end)
    :ok
  end

  test "the fixture server answers a canonical chat request" do
    AgentCall.TestHTTPServer.put_response(
      {:ok,
       %{
         status: 200,
         headers: [{"content-type", "application/json"}],
         body: AgentCall.Fixtures.openai_chat_text("pong")
       }}
    )

    client = AgentCall.TestProvider.for_test()

    request = %LlmCall.Request{
      model: "test",
      messages: [
        %LlmCall.Message{role: :user, content: [%LlmCall.Content.Text{text: "ping"}]}
      ]
    }

    assert {:ok, response} = LlmCall.complete(client, request)
    assert LlmCall.Response.text(response) == "pong"
    assert [%{body: body}] = AgentCall.TestHTTPServer.requests()
    assert JSON.decode!(body)["model"] == "test"
  end

  test "the stub tools expose schemas and dispatch" do
    assert [%{name: "echo", parameters: parameters}] =
             ToolCall.describe(AgentCall.TestTools.Echo)

    assert parameters["properties"]["text"] == %{"type" => "string"}
    assert ToolCall.run(AgentCall.TestTools.Echo, "echo", %{"text" => "hi"}) == {:ok, "hi"}
  end

  test "the stub tools cover the dispatch edges" do
    assert ToolCall.run(AgentCall.TestTools.Fail, "fail", %{}) == {:error, :nope}

    assert_raise RuntimeError, "boom", fn -> AgentCall.TestTools.Boom.boom() end

    assert ToolCall.run(AgentCall.TestTools.Empty, "empty", %{}) == {:ok, ""}

    assert {:ok, huge} = ToolCall.run(AgentCall.TestTools.Huge, "huge", %{"text" => "x"})
    assert byte_size(huge) > 8_192

    assert ToolCall.run(AgentCall.TestTools.Slow, "slow", %{"ms" => 5}) == {:ok, "slept"}

    assert {:pending, %ToolCall.Approval.Request{reason: :human}} =
             ToolCall.run(AgentCall.TestTools.Gated, "gated", %{"text" => "hi"})

    assert [%{name: "forecast"}] = ToolCall.describe(AgentCall.TestTools.Weather)
    assert [%{name: "forecast"}] = ToolCall.describe(AgentCall.TestTools.Duplicate)
  end
end
