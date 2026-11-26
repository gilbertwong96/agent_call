defmodule AgentCall.AgentToolTest do
  @moduledoc """
  The agent-as-tool helper: input, request copying, outcome mapping, nested
  pauses and observation.

  These tests drive an inner `AgentCall.run/3` through the helper with the
  fixture provider. They never hit the network, and the counter proves an inner
  pause does not run the paused tool and a resume does not re-run completed
  calls.
  """

  use ExUnit.Case, async: false

  alias AgentCall.{
    AgentTool,
    Fixtures,
    Pending,
    Result,
    TestHTTPServer,
    TestProvider,
    TestTools
  }

  alias LlmCall.{Content, Message, Request, ToolResult}

  setup do
    {:ok, counter} = TestTools.Counter.start()
    on_exit(fn -> Agent.stop(counter) end)

    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "an inner text run returns its final text, appends the input and observes the result" do
    respond(Fixtures.openai_chat_text("inner answer"))
    parent = self()

    assert {:ok, "inner answer"} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")]),
               "sub question",
               run_id: "inner-run",
               on_pending: fn _pending -> {:error, :unexpected_pause} end,
               on_result: fn result -> send(parent, {:inner_result, result}) end
             )

    assert_received {:inner_result, %Result{run_id: "inner-run", response: response}}
    assert LlmCall.Response.text(response) == "inner answer"

    assert [wire_request] = TestHTTPServer.requests()

    assert %{"messages" => [first, second]} = JSON.decode!(wire_request.body)
    assert wire_text(first) == "ping"
    assert wire_text(second) == "sub question"
  end

  test "an inner one-tool run returns the final text after the inner tool ran" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "inner"}, "call_1")),
      response(Fixtures.openai_chat_text("inner done"))
    ])

    assert {:ok, "inner done"} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Counting]),
               "go",
               []
             )

    assert TestTools.Counter.calls() == 1
    assert [_, second_request] = TestHTTPServer.requests()
    assert %{"messages" => messages} = JSON.decode!(second_request.body)
    assert %{"role" => "tool", "content" => "inner"} = List.last(messages)
  end

  test "an exhausted inner run is an error with its halt reason and final text" do
    respond(Fixtures.openai_chat_tool_call("count", %{"text" => "not run"}, "call_1"))
    parent = self()

    assert {:error, {:exhausted, :budget, ""}} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Counting]),
               "go",
               max_steps: 1,
               on_result: fn result -> send(parent, {:inner_result, result}) end
             )

    assert_received {:inner_result, %Result{halt_reason: :budget, response: response}}
    assert LlmCall.Response.text(response) == ""
    assert TestTools.Counter.calls() == 0
  end

  test "an inner provider error is a tagged inner error" do
    body =
      JSON.encode!(%{
        "error" => %{"message" => "bad request", "type" => "invalid_request_error"}
      })

    respond(body, 400)

    assert {:error, {:inner, :llm, message}} =
             AgentTool.run(TestProvider.for_test(), request([user("ping")]), "go", [])

    assert is_binary(message)
    assert message =~ "bad request"
  end

  test "an unresolved inner approval is a pending error and the gated tool does not run" do
    respond(Fixtures.openai_chat_tool_call("count", %{"text" => "gated"}, "call_1"))

    assert {:error, {:pending, :approval}} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Counting]),
               "go",
               tool_opts: [approval: TestTools.GatedApproval]
             )

    assert TestTools.Counter.calls() == 0
    assert [_inner_request] = TestHTTPServer.requests()
  end

  test "an unresolved inner input is a pending error and the input tool does not run" do
    respond(ask_response())

    assert {:error, {:pending, :input}} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Ask]),
               "go",
               []
             )

    assert TestTools.Counter.calls() == 0
  end

  test "a granted approval resumes with the inner options, runs the tool and returns the text" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "gated"}, "call_1")),
      response(Fixtures.openai_chat_text("inner approved"))
    ])

    parent = self()

    context = fn messages, info ->
      send(parent, {:context, info.step})
      {:cont, messages}
    end

    on_pending = fn pending ->
      send(parent, {:on_pending, pending, self()})
      {:approval, :granted}
    end

    on_result = fn result -> send(parent, {:on_result, result}) end

    assert {:ok, "inner approved"} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Counting]),
               "go",
               run_id: "inner-run",
               tool_opts: [approval: TestTools.GatedApproval],
               context: context,
               on_pending: on_pending,
               on_result: on_result
             )

    assert_received {:on_pending, %Pending{kind: :approval, run_id: "inner-run"}, ^parent}
    assert_received {:context, 1}
    assert_received {:context, 2}
    refute_received {:context, _}

    assert_received {:on_result, %Result{run_id: "inner-run", response: response}}
    assert LlmCall.Response.text(response) == "inner approved"
    refute_received {:on_result, _}

    assert TestTools.Counter.calls() == 1
    assert [_, second] = TestHTTPServer.requests()
    assert %{"messages" => messages} = JSON.decode!(second.body)
    assert %{"role" => "tool", "content" => "gated"} = List.last(messages)
  end

  test "a denied approval is an is_error result, does not run the tool and returns the text" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "gated"}, "call_1")),
      response(Fixtures.openai_chat_text("inner denied"))
    ])

    parent = self()
    on_result = fn result -> send(parent, {:on_result, result}) end

    assert {:ok, "inner denied"} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Counting]),
               "go",
               tool_opts: [approval: TestTools.GatedApproval],
               on_pending: fn _pending -> {:approval, :denied} end,
               on_result: on_result
             )

    assert_received {:on_result, %Result{transcript: transcript}}
    assert [_, _, _, %Message{role: :user, content: [denied]}, _] = transcript
    assert %ToolResult{name: "count", is_error: true, content: content} = denied
    assert content =~ "approval_denied"

    assert TestTools.Counter.calls() == 0

    assert [_, second] = TestHTTPServer.requests()
    assert %{"messages" => messages} = JSON.decode!(second.body)

    assert %{"role" => "tool", "tool_call_id" => "call_1", "content" => wire_content} =
             List.last(messages)

    assert wire_content =~ "approval_denied"
  end

  test "an answered input becomes the call's result and the input tool does not run" do
    TestHTTPServer.put_responses([
      response(ask_response()),
      response(Fixtures.openai_chat_text("input answered"))
    ])

    parent = self()
    on_result = fn result -> send(parent, {:on_result, result}) end

    on_pending = fn pending ->
      send(parent, {:on_pending, pending})
      {:input, {:answer, "staging"}}
    end

    assert {:ok, "input answered"} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Ask]),
               "go",
               on_pending: on_pending,
               on_result: on_result
             )

    assert_received {:on_pending, %Pending{kind: :input}}

    assert_received {:on_result,
                     %Result{transcript: [_, _, _, %Message{role: :user, content: [answered]}, _]}}

    assert %ToolResult{call_id: "call_1", content: "staging", is_error: false} = answered
    assert TestTools.Counter.calls() == 0

    assert [_, second] = TestHTTPServer.requests()
    assert %{"messages" => messages} = JSON.decode!(second.body)
    assert %{"role" => "tool", "content" => "staging"} = List.last(messages)
  end

  test "a cancelled input is an is_error result and the input tool does not run" do
    TestHTTPServer.put_responses([
      response(ask_response()),
      response(Fixtures.openai_chat_text("input cancelled"))
    ])

    parent = self()
    on_result = fn result -> send(parent, {:on_result, result}) end

    assert {:ok, "input cancelled"} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Ask]),
               "go",
               on_pending: fn _pending -> {:input, {:cancel, :closed}} end,
               on_result: on_result
             )

    assert_received {:on_result,
                     %Result{
                       transcript: [_, _, _, %Message{role: :user, content: [cancelled]}, _]
                     }}

    assert %ToolResult{call_id: "call_1", is_error: true, content: content} = cancelled
    assert content =~ "input_cancelled"
    assert TestTools.Counter.calls() == 0
  end

  test "two approvals call on_pending twice and do not re-run completed calls" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "one"}, "call_1")),
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "two"}, "call_2")),
      response(Fixtures.openai_chat_text("twice done"))
    ])

    parent = self()

    on_pending = fn pending ->
      send(parent, {:on_pending, pending})
      {:approval, :granted}
    end

    assert {:ok, "twice done"} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Counting]),
               "go",
               tool_opts: [approval: TestTools.GatedApproval],
               on_pending: on_pending
             )

    assert_received {:on_pending, %Pending{kind: :approval, tool_calls: 0}}
    assert_received {:on_pending, %Pending{kind: :approval, tool_calls: 1}}
    refute_received {:on_pending, _}

    assert TestTools.Counter.calls() == 2
    assert [_, _, _] = TestHTTPServer.requests()
  end

  test "a raising, throwing or exiting on_pending is a tagged on_pending error" do
    callbacks = [
      fn _pending -> raise "callback failed" end,
      fn _pending -> throw(:callback_failed) end,
      fn _pending -> exit(:callback_failed) end
    ]

    for callback <- callbacks do
      respond(Fixtures.openai_chat_tool_call("count", %{"text" => "gated"}, "call_1"))

      assert {:error, {:on_pending, _reason}} =
               AgentTool.run(
                 TestProvider.for_test(),
                 request([user("ping")], [TestTools.Counting]),
                 "go",
                 tool_opts: [approval: TestTools.GatedApproval],
                 on_pending: callback
               )
    end

    assert TestTools.Counter.calls() == 0
    assert [_, _, _] = TestHTTPServer.requests()
  end

  test "a malformed on_pending return is a tagged on_pending error" do
    returns = [:nope, {:approval, :maybe}, {:input, :yes}, {:input, {:answer, "x"}, :extra}]

    for return <- returns do
      respond(Fixtures.openai_chat_tool_call("count", %{"text" => "gated"}, "call_1"))

      assert {:error, {:on_pending, _reason}} =
               AgentTool.run(
                 TestProvider.for_test(),
                 request([user("ping")], [TestTools.Counting]),
                 "go",
                 tool_opts: [approval: TestTools.GatedApproval],
                 on_pending: fn _pending -> return end
               )
    end

    assert TestTools.Counter.calls() == 0
    assert [_, _, _, _] = TestHTTPServer.requests()
  end

  test "an on_pending decision for the other pause kind is a kind mismatch" do
    respond(Fixtures.openai_chat_tool_call("count", %{"text" => "gated"}, "call_1"))

    assert {:error, {:on_pending, :kind_mismatch}} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Counting]),
               "go",
               tool_opts: [approval: TestTools.GatedApproval],
               on_pending: fn _pending -> {:input, {:answer, "x"}} end
             )

    respond(ask_response())

    assert {:error, {:on_pending, :kind_mismatch}} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Ask]),
               "go",
               on_pending: fn _pending -> {:approval, :granted} end
             )

    assert TestTools.Counter.calls() == 0
    assert [_, _] = TestHTTPServer.requests()
  end

  test "an on_pending error decision is returned as-is" do
    respond(Fixtures.openai_chat_tool_call("count", %{"text" => "gated"}, "call_1"))

    assert {:error, :needs_human} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Counting]),
               "go",
               tool_opts: [approval: TestTools.GatedApproval],
               on_pending: fn _pending -> {:error, :needs_human} end
             )

    assert TestTools.Counter.calls() == 0
  end

  test "a malformed helper callback option is an inner configuration error" do
    cases = [
      {[on_pending: :bad], "on_pending"},
      {[on_pending: fn _a, _b -> :ok end], "on_pending"},
      {[on_result: :bad], "on_result"}
    ]

    for {opts, name} <- cases do
      assert {:error, {:inner, :configuration, message}} =
               AgentTool.run(TestProvider.for_test(), request([user("ping")]), "go", opts)

      assert message =~ name
    end

    assert TestHTTPServer.requests() == []
  end

  test "a non-keyword options argument is an inner configuration error" do
    cases = [:not_a_list, %{run_id: "inner-run"}, [1, 2]]

    for opts <- cases do
      assert {:error, {:inner, :configuration, message}} =
               AgentTool.run(TestProvider.for_test(), request([user("ping")]), "go", opts)

      assert message =~ "keyword list"
    end

    assert TestHTTPServer.requests() == []
  end

  test "a value that is not a %LlmCall.Request{} is an inner configuration error" do
    assert {:error, {:inner, :configuration, message}} =
             AgentTool.run(TestProvider.for_test(), %{model: "test"}, "go", [])

    assert message =~ "%LlmCall.Request{}"
    assert TestHTTPServer.requests() == []
  end

  test "on_event observes the inner run and its resume with one run_id in the caller's process" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "gated"}, "call_1")),
      response(Fixtures.openai_chat_text("observed"))
    ])

    parent = self()
    on_event = fn event -> send(parent, {:event, event, self()}) end

    on_pending = fn _pending ->
      send(parent, {:on_pending_pid, self()})
      {:approval, :granted}
    end

    on_result = fn result -> send(parent, {:on_result, result}) end

    assert {:ok, "observed"} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Counting]),
               "go",
               run_id: "inner-run",
               tool_opts: [approval: TestTools.GatedApproval],
               on_event: on_event,
               on_pending: on_pending,
               on_result: on_result
             )

    events = collect_events()

    assert Enum.all?(events, fn {event, pid} -> event.run_id == "inner-run" and pid == parent end)

    assert [%{data: %{resumed?: false}}, %{data: %{resumed?: true}}] =
             for({event, _pid} <- events, event.type == :run_started, do: event)

    assert Enum.any?(events, fn {event, _pid} -> event.type == :approval_required end)
    assert_received {:on_pending_pid, ^parent}
    assert_received {:on_result, %Result{run_id: "inner-run"}}
    refute_received {:on_result, _}
  end

  test "on_result is not called for an unresolved pending or an inner error" do
    body =
      JSON.encode!(%{
        "error" => %{"message" => "bad request", "type" => "invalid_request_error"}
      })

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "gated"}, "call_1")),
      response(body, 400)
    ])

    parent = self()
    on_result = fn result -> send(parent, {:on_result, result}) end

    assert {:error, {:pending, :approval}} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Counting]),
               "go",
               tool_opts: [approval: TestTools.GatedApproval],
               on_result: on_result
             )

    assert {:error, {:inner, :llm, _message}} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")]),
               "go",
               on_result: on_result
             )

    refute_received {:on_result, _}
  end

  test "an exhausted resume with no response returns empty text and is observed" do
    respond(Fixtures.openai_chat_tool_call("count", %{"text" => "gated"}, "call_1"))

    parent = self()

    context = fn messages, info ->
      if info.step == 1, do: {:cont, messages}, else: {:stop, :after_resume}
    end

    on_result = fn result -> send(parent, {:on_result, result}) end

    assert {:error, {:exhausted, {:context, :after_resume}, ""}} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Counting]),
               "go",
               tool_opts: [approval: TestTools.GatedApproval],
               context: context,
               on_pending: fn _pending -> {:approval, :granted} end,
               on_result: on_result
             )

    assert_received {:on_result, %Result{response: nil, halt_reason: {:context, :after_resume}}}
    assert [_] = TestHTTPServer.requests()
  end

  test "max_steps is re-supplied on resume" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "one"}, "call_1")),
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "two"}, "call_2"))
    ])

    assert {:error, {:exhausted, :budget, ""}} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Counting]),
               "go",
               max_steps: 2,
               tool_opts: [approval: TestTools.GatedApproval],
               on_pending: fn _pending -> {:approval, :granted} end
             )

    assert TestTools.Counter.calls() == 1
    assert [_, _] = TestHTTPServer.requests()
  end

  test "stream is re-supplied on resume" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call_stream("count", %{"text" => "gated"}, "call_1")),
      response(Fixtures.openai_chat_text_stream(["streamed ", "done"]))
    ])

    parent = self()

    on_event = fn event ->
      if event.type == :text_delta, do: send(parent, {:text_delta, event.data})
    end

    assert {:ok, "streamed done"} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Counting]),
               "go",
               stream: true,
               tool_opts: [approval: TestTools.GatedApproval],
               on_event: on_event,
               on_pending: fn _pending -> {:approval, :granted} end
             )

    assert_received {:text_delta, _data}
    assert TestTools.Counter.calls() == 1
    assert [_, _] = TestHTTPServer.requests()
  end

  test "format_result is re-supplied on resume" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "gated"}, "call_1")),
      response(Fixtures.openai_chat_text("formatted"))
    ])

    parent = self()

    format_result = fn value ->
      send(parent, {:formatted, value})
      "result: " <> value
    end

    assert {:ok, "formatted"} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Counting]),
               "go",
               tool_opts: [approval: TestTools.GatedApproval],
               format_result: format_result,
               on_pending: fn _pending -> {:approval, :granted} end
             )

    assert_received {:formatted, "gated"}
    assert TestTools.Counter.calls() == 1

    assert [_, second] = TestHTTPServer.requests()
    assert %{"messages" => messages} = JSON.decode!(second.body)
    assert %{"role" => "tool", "content" => "result: gated"} = List.last(messages)
  end

  test "prompt is re-supplied on resume and a turn-target input pause is answered" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "gated"}, "call_1")),
      response(Fixtures.openai_chat_text("prompt resumed"))
    ])

    parent = self()

    prompt = fn
      %{phase: :turn, step: 2, messages: messages} ->
        case List.last(messages) do
          %Message{role: :user, content: [%ToolResult{} | _rest]} -> {:ask, :after_resume}
          _message -> :cont
        end

      _info ->
        :cont
    end

    on_pending = fn pending ->
      send(parent, {:on_pending, pending})

      case pending.kind do
        :approval -> {:approval, :granted}
        :input -> {:input, {:answer, "staging"}}
      end
    end

    assert {:ok, "prompt resumed"} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Counting]),
               "go",
               tool_opts: [approval: TestTools.GatedApproval],
               prompt: prompt,
               on_pending: on_pending
             )

    assert_received {:on_pending, %Pending{kind: :approval}}
    assert_received {:on_pending, %Pending{kind: :input, input: %AgentCall.Input{target: :turn}}}
    assert TestTools.Counter.calls() == 1

    assert [_, second] = TestHTTPServer.requests()
    assert %{"messages" => messages} = JSON.decode!(second.body)
    assert wire_text(List.last(messages)) == "staging"
  end

  test "a string input becomes one user message and the caller's request is unchanged" do
    respond(Fixtures.openai_chat_text("answer"))
    request = request([user("ping")])

    assert {:ok, "answer"} = AgentTool.run(TestProvider.for_test(), request, "sub question", [])

    assert request.messages == [user("ping")]
    assert [wire_request] = TestHTTPServer.requests()
    assert %{"messages" => messages} = JSON.decode!(wire_request.body)
    assert Enum.map(messages, & &1["role"]) == ["user", "user"]
    assert Enum.map(messages, &wire_text/1) == ["ping", "sub question"]
  end

  test "a message-list input is appended once and the caller's request is unchanged" do
    respond(Fixtures.openai_chat_text("answer"))
    request = request([user("ping")])
    input = [user("first"), user("second")]

    assert {:ok, "answer"} = AgentTool.run(TestProvider.for_test(), request, input, [])

    assert request.messages == [user("ping")]
    assert [wire_request] = TestHTTPServer.requests()
    assert %{"messages" => messages} = JSON.decode!(wire_request.body)
    assert Enum.map(messages, &wire_text/1) == ["ping", "first", "second"]
  end

  test "a bad input is an input error and sends no request" do
    inputs = [
      :not_an_input,
      123,
      [user("ok"), :bad],
      [user("ok") | :bad]
    ]

    for input <- inputs do
      assert {:error, {:input, _reason}} =
               AgentTool.run(TestProvider.for_test(), request([user("ping")]), input, [])
    end

    assert TestHTTPServer.requests() == []
  end

  test "an empty final text is the empty string" do
    respond(Fixtures.openai_chat_text(""))

    assert {:ok, ""} = AgentTool.run(TestProvider.for_test(), request([user("ping")]), "go", [])
  end

  test "a raising, throwing or exiting on_result is ignored" do
    callbacks = [
      fn _result -> raise "observer failed" end,
      fn _result -> throw(:observer_failed) end,
      fn _result -> exit(:observer_failed) end
    ]

    TestHTTPServer.put_responses(
      for _ <- callbacks, do: response(Fixtures.openai_chat_text("answer"))
    )

    for callback <- callbacks do
      assert {:ok, "answer"} =
               AgentTool.run(TestProvider.for_test(), request([user("ping")]), "go",
                 on_result: callback
               )
    end
  end

  defp request(messages, tools \\ []) do
    %Request{model: "test", messages: messages, tools: tools}
  end

  defp user(text) do
    %Message{role: :user, content: [%Content.Text{text: text}]}
  end

  defp ask_response do
    Fixtures.openai_chat_tool_call(
      "ask",
      %{"question" => "Which one?", "options" => ["a", "b"]},
      "call_1"
    )
  end

  defp collect_events(acc \\ []) do
    receive do
      {:event, event, pid} -> collect_events([{event, pid} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp wire_text(%{"content" => [%{"text" => text} | _rest]}), do: text

  defp respond(body, status \\ 200), do: TestHTTPServer.put_response(response(body, status))

  defp response(body, status \\ 200) do
    {:ok, %{status: status, headers: [{"content-type", "application/json"}], body: body}}
  end
end
