defmodule AgentCall.ToolsNarrowingTest do
  @moduledoc """
  A `context:` policy replacing `request.tools` per turn, design §9.7.

  The set a policy returns is the set the model is offered **and** the set the
  loop can dispatch. The two must never disagree: a tool that is not offered
  must come back as `"no tool named ..."`, and one that is offered must run.
  `Pending` and `Checkpoint` persist `state.request`, so the narrowed set is
  what a resume dispatches under.
  """

  use ExUnit.Case, async: false

  alias AgentCall.{Error, Event, Fixtures, TestHTTPServer, TestProvider, TestTools}
  alias LlmCall.{Content, Message, Request, ToolResult, ToolSpec}

  setup do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "a narrowed set is the one the model is offered" do
    respond(Fixtures.openai_chat_text("done"))

    context = fn messages, _info -> {:cont, messages, [TestTools.Echo]} end

    assert {:ok, _result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo, TestTools.Weather]),
               context: context
             )

    assert offered_names() == ["echo"]
  end

  test "a removed tool is not callable" do
    TestHTTPServer.put_responses([
      respond_tuple(Fixtures.openai_chat_tool_call("forecast", %{"city" => "Oslo"})),
      respond_tuple(Fixtures.openai_chat_text("done"))
    ])

    context = fn messages, _info -> {:cont, messages, [TestTools.Echo]} end

    assert {:ok, result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo, TestTools.Weather]),
               context: context
             )

    assert [tool_result] = tool_results(result)
    assert tool_result.is_error
    assert tool_result.content =~ ~s(no tool named "forecast")
  end

  test "an entry introduced later can be called" do
    TestHTTPServer.put_responses([
      respond_tuple(Fixtures.openai_chat_tool_call("forecast", %{"city" => "Oslo"})),
      respond_tuple(Fixtures.openai_chat_text("done"))
    ])

    # `Weather` is not in the original request at all.
    context = fn messages, _info -> {:cont, messages, [TestTools.Weather]} end

    assert {:ok, result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo]), context: context)

    assert [tool_result] = tool_results(result)
    refute tool_result.is_error
    assert result.tool_calls == 1
  end

  test "an empty list means no tools, not an error" do
    respond(Fixtures.openai_chat_text("done"))

    context = fn messages, _info -> {:cont, messages, []} end

    assert {:ok, _result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo]), context: context)

    assert [%{body: body}] = TestHTTPServer.requests()
    assert body |> JSON.decode!() |> Map.get("tools") |> then(&(&1 in [nil, []]))
  end

  test "a malformed entry is a configuration error before any request" do
    context = fn messages, _info -> {:cont, messages, [:not_a_tool]} end

    assert {:error, %AgentCall.Error{kind: :configuration}} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo]), context: context)

    assert TestHTTPServer.requests() == []
  end

  test "a malformed %ToolSpec{} is a :configuration error, like the same spec in request.tools" do
    # `Dispatch.map/1` accepts any spec with a binary name; the request check is
    # what rejects bad `parameters`. Without it here the failure surfaces as an
    # `:llm` error attributed to the provider, after `:step_started`.
    bad = %ToolSpec{name: "deploy", parameters: "not a map"}

    respond(Fixtures.openai_chat_text("done"))

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo]),
               context: fn messages, _info -> {:cont, messages, [bad]} end
             )

    assert TestHTTPServer.requests() == []

    # The same spec in `request.tools` already behaves this way, so the two
    # paths agree.
    TestHTTPServer.reset()
    respond(Fixtures.openai_chat_text("done"))

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.run(TestProvider.for_test(), %{request([]) | tools: [bad]}, [])
  end

  test "a nil third element leaves the tool set alone" do
    respond(Fixtures.openai_chat_text("done"))

    context = fn messages, _info -> {:cont, messages, nil} end

    assert {:ok, _result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo]), context: context)

    assert offered_names() == ["echo"]
  end

  test "a resume dispatches the remaining calls under the narrowed set" do
    TestHTTPServer.put_responses([
      respond_tuple(
        Fixtures.openai_chat_tool_calls([
          {"gated", %{"text" => "one"}, "call_1"},
          {"echo", %{"text" => "two"}, "call_2"}
        ])
      ),
      respond_tuple(Fixtures.openai_chat_text("done"))
    ])

    context = fn messages, _info -> {:cont, messages, [TestTools.Gated]} end

    # Serial on purpose: with `max_concurrency: 2` the plain `echo` call finishes
    # inside the same wave and would be in `pending.results`, so it would never
    # be dispatched on resume and the test would prove nothing.
    assert {:pending, pending} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Gated, TestTools.Echo]),
               context: context,
               max_concurrency: 1
             )

    assert Enum.map(pending.remaining, & &1.name) == ["gated", "echo"]

    assert {:ok, result} =
             AgentCall.resume(TestProvider.for_test(), pending, approval: :granted)

    # `echo` was narrowed away, so re-dispatching it under the run's original set
    # would have run the tool. It must read as an unknown name instead — this is
    # the behavior, and it is asserted before the record's shape so a resume that
    # restores the original set fails here and not on a field comparison.
    assert Enum.any?(tool_results(result), &(&1.content =~ ~s(no tool named "echo")))

    # And the record carries the narrowed set, which is what makes the above true.
    assert Enum.map(pending.request.tools, &entry_module/1) == [TestTools.Gated]
  end

  test "a checkpoint carries the narrowed set into resume_checkpoint/3" do
    TestHTTPServer.put_responses([
      respond_tuple(Fixtures.openai_chat_tool_call("echo", %{"text" => "one"})),
      respond_tuple(Fixtures.openai_chat_text("done"))
    ])

    parent = self()

    context = fn messages, _info -> {:cont, messages, [TestTools.Echo]} end

    assert {:ok, _result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo, TestTools.Weather]),
               context: context,
               on_event: fn
                 %Event{type: :checkpoint, data: %{checkpoint: checkpoint}} ->
                   send(parent, {:checkpoint, checkpoint})

                 _event ->
                   :ok
               end
             )

    assert_received {:checkpoint, checkpoint}
    assert Enum.map(checkpoint.request.tools, &entry_module/1) == [TestTools.Echo]

    TestHTTPServer.reset()
    respond(Fixtures.openai_chat_text("done"))

    assert {:ok, _result} =
             AgentCall.resume_checkpoint(TestProvider.for_test(), checkpoint, context: context)

    assert offered_names() == ["echo"]
  end

  test ":step_started reports the tool set for that turn" do
    # Turn 1 must ask for a tool, otherwise the run finishes after one turn and
    # there is no second `:step_started` to observe.
    TestHTTPServer.put_responses([
      respond_tuple(Fixtures.openai_chat_tool_call("echo", %{"text" => "x"})),
      respond_tuple(Fixtures.openai_chat_text("second"))
    ])

    parent = self()

    # Pass the messages through untouched: replacing them would drop the history
    # the next request builds on, and this test is about the tool set.
    context = fn messages, %{step: step} ->
      tools = if step == 1, do: [TestTools.Echo], else: [TestTools.Weather]
      {:cont, messages, tools}
    end

    assert {:ok, _result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo, TestTools.Weather]),
               context: context,
               on_event: fn
                 %Event{type: :step_started} = event -> send(parent, {:step, event})
                 _event -> :ok
               end
             )

    assert_received {:step, %Event{step: 1, data: %{tools: ["echo"]}}}
    assert_received {:step, %Event{step: 2, data: %{tools: ["forecast"]}}}
  end

  test "a narrowed set survives a streamed turn" do
    TestHTTPServer.put_response(stream_response(Fixtures.openai_chat_text_stream(["done"])))

    context = fn messages, _info -> {:cont, messages, [TestTools.Weather]} end

    assert {:ok, _result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo]),
               context: context,
               stream: true
             )

    assert offered_names() == ["forecast"]
  end

  test "a narrowed set applies to a parallel batch" do
    TestHTTPServer.put_responses([
      respond_tuple(
        Fixtures.openai_chat_tool_calls([
          {"echo", %{"text" => "a"}, "call_1"},
          {"echo", %{"text" => "b"}, "call_2"}
        ])
      ),
      respond_tuple(Fixtures.openai_chat_text("done"))
    ])

    # `Weather` is narrowed away; both `echo` calls must still run in the wave.
    context = fn messages, _info -> {:cont, messages, [TestTools.Echo]} end

    assert {:ok, result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo, TestTools.Weather]),
               context: context,
               max_concurrency: 2
             )

    assert result.tool_calls == 2
    refute Enum.any?(tool_results(result), & &1.is_error)
  end

  test "a resumed turn-phase prompt keeps the narrowed set without re-supplying context" do
    # Turn 1 narrows to Echo and asks for input; the resume supplies no
    # `context:`, so the narrowed set has to come from the record.
    parent = self()

    prompt = fn
      %{phase: :turn, step: 1} -> {:ask, :who}
      _info -> :cont
    end

    context = fn messages, _info -> {:cont, messages, [TestTools.Echo]} end

    respond(Fixtures.openai_chat_text("done"))

    assert {:pending, pending} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo, TestTools.Weather]),
               context: context,
               prompt: prompt,
               on_event: fn
                 %Event{type: :input_required} = event -> send(parent, {:pending, event})
                 _event -> :ok
               end
             )

    assert_received {:pending, _event}
    assert Enum.map(pending.request.tools, &entry_module/1) == [TestTools.Echo]

    TestHTTPServer.reset()
    respond(Fixtures.openai_chat_text("done"))

    assert {:ok, _result} =
             AgentCall.resume(TestProvider.for_test(), pending, input: {:answer, "gilbert"})

    assert offered_names() == ["echo"]
  end

  test "resume_checkpoint dispatches under the narrowed set, not just offers it" do
    TestHTTPServer.put_responses([
      respond_tuple(Fixtures.openai_chat_tool_call("echo", %{"text" => "one"})),
      respond_tuple(Fixtures.openai_chat_text("done"))
    ])

    parent = self()
    context = fn messages, _info -> {:cont, messages, [TestTools.Echo]} end

    assert {:ok, _result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo, TestTools.Weather]),
               context: context,
               on_event: fn
                 %Event{type: :checkpoint, data: %{checkpoint: checkpoint}} ->
                   send(parent, {:checkpoint, checkpoint})

                 _event ->
                   :ok
               end
             )

    assert_received {:checkpoint, checkpoint}

    # The model asks for the narrowed-away name; it must not run.
    TestHTTPServer.reset()

    TestHTTPServer.put_responses([
      respond_tuple(Fixtures.openai_chat_tool_call("forecast", %{"city" => "Oslo"})),
      respond_tuple(Fixtures.openai_chat_text("done"))
    ])

    assert {:ok, result} =
             AgentCall.resume_checkpoint(TestProvider.for_test(), checkpoint, context: context)

    assert Enum.any?(tool_results(result), &(&1.content =~ ~s(no tool named "forecast")))
  end

  defp offered_names do
    [%{body: body} | _rest] = TestHTTPServer.requests()
    body |> JSON.decode!() |> Map.get("tools", []) |> Enum.map(& &1["function"]["name"])
  end

  defp tool_results(%AgentCall.Result{transcript: transcript}) do
    for %Message{content: content} <- transcript,
        %ToolResult{} = result <- content,
        do: result
  end

  defp entry_module(module) when is_atom(module), do: module
  defp entry_module({module, _opts}), do: module
  defp entry_module(%ToolSpec{}), do: nil

  defp request(tools) do
    %Request{
      model: "test",
      messages: [%Message{role: :user, content: [%Content.Text{text: "ping"}]}],
      tools: tools
    }
  end

  defp respond(body), do: TestHTTPServer.put_response(respond_tuple(body))

  defp stream_response(body) do
    {:ok, %{status: 200, headers: [{"content-type", "text/event-stream"}], body: body}}
  end

  defp respond_tuple(body) do
    {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}
  end
end
