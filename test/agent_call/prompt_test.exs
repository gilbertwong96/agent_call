defmodule AgentCall.PromptTest do
  @moduledoc """
  Caller-initiated prompts at the turn boundary: design §22.4, §22.5 (turn
  target), §22.6, §22.7 and §22.9.

  A turn `prompt:` runs after the budget and context checks and before
  `:step_started`. A policy that wants one ask inspects `info.messages` and
  returns `:cont` after the answer; the library keeps no already-asked state, so
  a policy may ask again.
  """

  use ExUnit.Case, async: false

  alias AgentCall.{
    Error,
    Event,
    Fixtures,
    Input,
    Pending,
    Result,
    TestHTTPServer,
    TestProvider,
    TestTools
  }

  alias LlmCall.{Content, Message, Request, Response, ToolResult, Usage}

  setup do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "a turn prompt asks before the first request and the answer continues the turn" do
    TestHTTPServer.put_response(text("done"))

    request = request([])
    on_event = observer()
    parent = self()

    prompt = fn info ->
      send(parent, {:prompt, info})
      if match?([_], info.messages), do: {:ask, %{question: "which env?"}}, else: :cont
    end

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request,
               prompt: prompt,
               on_event: on_event
             )

    assert TestHTTPServer.requests() == []

    assert_received {:prompt, first_info}

    assert first_info == %{
             phase: :turn,
             step: 1,
             max_steps: 8,
             usage: nil,
             request: %{request | messages: request.messages},
             messages: request.messages,
             module: nil,
             spec: nil
           }

    assert pending.kind == :input
    assert pending.request == request
    assert pending.approval == nil
    assert pending.transcript == request.messages
    assert pending.results == []
    assert pending.remaining == []
    assert pending.steps == 0
    assert pending.tool_calls == 0
    assert pending.usage == nil
    assert pending.last_usage == nil

    assert %Input{source: :policy, target: :turn, call: nil, spec: nil} = pending.input
    assert pending.input.prompt == %{question: "which env?"}
    assert %DateTime{} = pending.input.inserted_at

    paused_events = events()
    assert Enum.map(paused_events, & &1.type) == [:run_started, :input_required, :finished]

    assert [%Event{step: nil} = run_started, input_required, finished] = paused_events
    assert run_started.data.prompt? == true
    assert run_started.data.input_tools == []
    assert %Event{step: 1, data: %{pending: ^pending}} = input_required
    assert %Event{step: nil, data: %{status: :pending, steps: 0, tool_calls: 0}} = finished

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               input: {:answer, "staging"},
               prompt: prompt,
               on_event: on_event
             )

    answer = %Message{role: :user, content: [%Content.Text{text: "staging"}]}
    assert_received {:prompt, second_info}
    assert second_info.messages == request.messages ++ [answer]
    assert second_info.request.messages == second_info.messages
    assert second_info.step == 1
    assert second_info.usage == nil
    assert second_info.phase == :turn

    assert [http_request] = TestHTTPServer.requests()
    assert %{"messages" => [wire_initial, wire_answer]} = JSON.decode!(http_request.body)
    assert wire_initial["role"] == "user"

    assert wire_answer == %{
             "role" => "user",
             "content" => [%{"type" => "text", "text" => "staging"}]
           }

    assert result.transcript ==
             request.messages ++
               [answer, %Message{role: :assistant, content: result.response.content}]

    assert result.steps == 1
    assert result.tool_calls == 0
    assert result.usage.input_tokens == 10
    assert result.halt_reason == nil

    resumed_events = events()

    assert Enum.map(resumed_events, & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :finished
           ]

    assert [%Event{step: nil} = resumed_started | _] = resumed_events
    assert resumed_started.data.resumed? == true
    assert resumed_started.data.prompt? == true
  end

  test "a policy that keeps asking pauses again with the earlier answer in the transcript" do
    TestHTTPServer.put_response(text("done"))
    request = request([])
    parent = self()

    prompt = fn info ->
      send(parent, {:prompt, info})

      case info.messages do
        [_] -> {:ask, :first}
        [_, _] -> {:ask, :second}
        _ -> :cont
      end
    end

    assert {:pending, %Pending{} = first} =
             AgentCall.run(TestProvider.for_test(), request, prompt: prompt)

    assert first.input.prompt == :first
    assert first.transcript == request.messages
    assert first.steps == 0

    assert {:pending, %Pending{} = second} =
             AgentCall.resume(TestProvider.for_test(), first,
               input: {:answer, "one"},
               prompt: prompt
             )

    assert second.input.prompt == :second
    assert second.kind == :input
    assert second.input.target == :turn
    assert second.steps == 0

    assert second.transcript ==
             request.messages ++
               [%Message{role: :user, content: [%Content.Text{text: "one"}]}]

    assert TestHTTPServer.requests() == []

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), second,
               input: {:answer, "two"},
               prompt: prompt
             )

    assert result.steps == 1
    assert [_] = TestHTTPServer.requests()

    assert Enum.map(result.transcript, & &1.role) == [:user, :user, :user, :assistant]

    assert Enum.map(Enum.slice(result.transcript, 1, 2), fn %Message{content: [text]} ->
             text.text
           end) == ["one", "two"]
  end

  test "a prompt after one completed turn pauses at the next step and continues it" do
    TestHTTPServer.put_responses([
      tool_calls([{"echo", %{"text" => "hi"}, "call_1"}]),
      text("done")
    ])

    request = request([TestTools.Echo])
    on_event = observer()
    parent = self()

    prompt = fn info ->
      send(parent, {:prompt, info})

      if info.step == 2 and match?([_, _, _], info.messages) do
        {:ask, "why"}
      else
        :cont
      end
    end

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request,
               prompt: prompt,
               max_steps: 4,
               on_event: on_event
             )

    assert [_] = TestHTTPServer.requests()
    assert pending.steps == 1
    assert pending.tool_calls == 1
    assert Enum.map(pending.transcript, & &1.role) == [:user, :assistant, :user]

    assert %Message{role: :user, content: [%ToolResult{name: "echo"}]} =
             List.last(pending.transcript)

    assert %Usage{input_tokens: 10, output_tokens: 2} = pending.usage
    assert pending.last_usage == pending.usage
    assert pending.input.prompt == "why"

    assert_received {:prompt, first_info}
    assert first_info.step == 1
    assert first_info.max_steps == 4
    assert first_info.usage == nil
    assert first_info.messages == request.messages

    assert_received {:prompt, ask_info}
    assert ask_info.step == 2
    assert ask_info.max_steps == 4
    assert ask_info.usage == pending.last_usage
    assert ask_info.messages == pending.transcript
    assert ask_info.request.messages == pending.transcript
    assert ask_info.module == nil
    assert ask_info.spec == nil

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               input: {:answer, "because"},
               prompt: prompt,
               on_event: on_event
             )

    answer = %Message{role: :user, content: [%Content.Text{text: "because"}]}
    assert_received {:prompt, resumed_info}
    assert resumed_info.step == 2
    assert resumed_info.messages == pending.transcript ++ [answer]
    assert resumed_info.usage == pending.last_usage

    assert [_, _] = TestHTTPServer.requests()
    assert result.steps == 2
    assert result.tool_calls == 1
    assert Enum.map(result.transcript, & &1.role) == [:user, :assistant, :user, :user, :assistant]
    assert Enum.at(result.transcript, 3) == answer
    assert Response.text(result.response) == "done"
    assert result.usage.input_tokens == 20
    assert result.usage.output_tokens == 4
  end

  test "a cancelled turn prompt is exhausted with {:input, reason} and sends no request" do
    TestHTTPServer.put_response(tool_calls([{"echo", %{"text" => "hi"}, "call_1"}]))

    request = request([TestTools.Echo])
    on_event = observer()

    prompt = fn info ->
      if info.step == 2 and match?([_, _, _], info.messages), do: {:ask, "stop?"}, else: :cont
    end

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request, prompt: prompt, on_event: on_event)

    assert pending.steps == 1
    assert [_] = TestHTTPServer.requests()
    _ = events()

    assert {:exhausted, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               input: {:cancel, :closed},
               prompt: prompt,
               on_event: on_event
             )

    assert [_] = TestHTTPServer.requests()
    assert result.halt_reason == {:input, :closed}
    assert result.response == nil
    assert result.stop_reason == nil
    assert result.transcript == pending.transcript
    assert result.steps == pending.steps
    assert result.tool_calls == pending.tool_calls
    assert result.usage == pending.usage

    resumed_events = events()
    assert Enum.map(resumed_events, & &1.type) == [:run_started, :finished]

    assert %Event{
             data: %{
               status: :exhausted,
               halt_reason: {:input, :closed},
               steps: 1,
               stop_reason: nil
             }
           } = List.last(resumed_events)
  end

  test "a policy that raises, throws, exits or returns malformed is a configuration error" do
    request = request([])
    on_event = observer()

    policies = [
      fn _info -> raise "prompt boom" end,
      fn _info -> throw(:prompt_boom) end,
      fn _info -> exit(:prompt_boom) end,
      fn _info -> :nope end,
      fn _info -> {:ask} end,
      fn _info -> {:ask, 1, 2} end
    ]

    for policy <- policies do
      TestHTTPServer.reset()

      assert {:error, %Error{kind: :configuration, message: message}} =
               AgentCall.run(TestProvider.for_test(), request,
                 prompt: policy,
                 on_event: on_event
               )

      assert message =~ "prompt:"
      assert TestHTTPServer.requests() == []

      events = events()
      assert Enum.map(events, & &1.type) == [:run_started, :finished]

      assert %Event{data: %{status: :error, error: %Error{kind: :configuration}}} =
               List.last(events)
    end
  end

  test "a policy that breaks on resume is a configuration error before a request" do
    request = request([])
    on_event = observer()
    parent = self()

    prompt = fn info ->
      send(parent, {:prompt, info})
      if match?([_], info.messages), do: {:ask, "question"}, else: raise("resume boom")
    end

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request, prompt: prompt, on_event: on_event)

    assert TestHTTPServer.requests() == []
    _mailbox = mailbox()

    assert {:error, %Error{kind: :configuration, message: message}} =
             AgentCall.resume(TestProvider.for_test(), pending,
               input: {:answer, "x"},
               prompt: prompt,
               on_event: on_event
             )

    assert message =~ "prompt:"
    assert TestHTTPServer.requests() == []

    resumed_events = events()
    assert Enum.map(resumed_events, & &1.type) == [:run_started, :finished]
    assert hd(resumed_events).data.resumed? == true

    assert %Event{data: %{status: :error, error: %Error{kind: :configuration}}} =
             List.last(resumed_events)
  end

  test "a turn answer is rendered with format_result, capped, and blank becomes (no output)" do
    cases = [
      {[input: {:answer, "staging"}, format_result: fn value -> "[" <> value <> "]" end],
       "[staging]"},
      {[input: {:answer, " \n\t"}], "(no output)"},
      {[input: {:answer, "abcdefgh"}, max_result_bytes: 4], "abcd\n[truncated]"}
    ]

    for {opts, expected} <- cases do
      TestHTTPServer.reset()
      TestHTTPServer.put_response(text("done"))

      assert {:pending, %Pending{} = pending} =
               AgentCall.run(TestProvider.for_test(), request([]), prompt: ask_once())

      assert {:ok, %Result{transcript: transcript}} =
               AgentCall.resume(TestProvider.for_test(), pending, [prompt: ask_once()] ++ opts)

      assert [_, %Message{role: :user, content: [%Content.Text{text: ^expected}]}, _] = transcript
      assert [_] = TestHTTPServer.requests()
    end
  end

  test "a renderer that raises on the answer is a :tool error with no request" do
    on_event = observer()

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request([]), prompt: ask_once())

    _ = events()

    assert {:error, %Error{kind: :tool, message: message}} =
             AgentCall.resume(TestProvider.for_test(), pending,
               input: {:answer, "x"},
               prompt: ask_once(),
               format_result: fn _value -> raise "render boom" end,
               on_event: on_event
             )

    assert message =~ "format_result/1 raised"
    assert TestHTTPServer.requests() == []

    resumed_events = events()
    assert Enum.map(resumed_events, & &1.type) == [:run_started, :finished]

    assert %Event{data: %{status: :error, error: %Error{kind: :tool}}} =
             List.last(resumed_events)
  end

  test "stream: true is orthogonal to a turn prompt" do
    TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["do", "ne"])))

    request = request([])
    on_event = observer()

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request,
               prompt: ask_once(),
               stream: true,
               on_event: on_event
             )

    assert TestHTTPServer.requests() == []
    assert Enum.map(events(), & &1.type) == [:run_started, :input_required, :finished]

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               input: {:answer, "go"},
               prompt: ask_once(),
               stream: true,
               on_event: on_event
             )

    assert Response.text(result.response) == "done"
    assert result.steps == 1

    assert Enum.map(events(), & &1.type) == [
             :run_started,
             :step_started,
             :text_delta,
             :text_delta,
             :step_finished,
             :finished
           ]
  end

  test "the budget check stops before the prompt policy" do
    TestHTTPServer.put_response(tool_calls([{"echo", %{"text" => "hi"}, "call_1"}]))

    request = request([TestTools.Echo])
    on_event = observer()

    prompt = fn info ->
      if info.step == 2 and match?([_, _, _], info.messages), do: {:ask, "q"}, else: :cont
    end

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request, prompt: prompt, on_event: on_event)

    assert pending.steps == 1
    _ = events()

    assert {:exhausted, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               input: {:answer, "x"},
               prompt: prompt,
               max_steps: 1,
               on_event: on_event
             )

    assert result.halt_reason == :budget
    assert result.response == nil
    assert [_] = TestHTTPServer.requests()
    assert Enum.map(events(), & &1.type) == [:run_started, :finished]
  end

  test "the context policy runs before the prompt policy on resume" do
    request = request([])
    on_event = observer()
    parent = self()

    prompt = fn info ->
      send(parent, {:prompt, info})
      if match?([_], info.messages), do: {:ask, "q"}, else: :cont
    end

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request, prompt: prompt, on_event: on_event)

    _ = events()

    resume_prompt = fn info ->
      send(parent, {:prompt, info})
      :cont
    end

    context = fn _messages, _info -> {:stop, :too_long} end

    assert {:exhausted, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               input: {:answer, "x"},
               prompt: resume_prompt,
               context: context,
               on_event: on_event
             )

    refute_received {:prompt, _}
    assert result.halt_reason == {:context, :too_long}
    assert TestHTTPServer.requests() == []
  end

  test "a turn pending resumed with approval: is a configuration error before anything runs" do
    on_event = observer()

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request([]),
               prompt: ask_once(),
               on_event: on_event
             )

    _ = events()

    assert {:error, %Error{kind: :configuration, message: message}} =
             AgentCall.resume(TestProvider.for_test(), pending,
               approval: :granted,
               on_event: on_event
             )

    assert message =~ "input:"
    assert TestHTTPServer.requests() == []
    assert events() == []
  end

  defp ask_once do
    fn info ->
      if match?([_], info.messages), do: {:ask, "question"}, else: :cont
    end
  end

  defp request(tools) do
    %Request{
      model: "test",
      messages: [%Message{role: :user, content: [%Content.Text{text: "ping"}]}],
      tools: tools
    }
  end

  defp tool_calls(calls), do: respond(Fixtures.openai_chat_tool_calls(calls))
  defp text(text), do: respond(Fixtures.openai_chat_text(text))

  defp stream(body) do
    {:ok, %{status: 200, headers: [{"content-type", "text/event-stream"}], body: body}}
  end

  defp respond(body) do
    {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}
  end

  defp observer, do: fn event -> send(self(), {:event, event}) end

  defp events do
    for {:event, %Event{} = event} <- mailbox(), do: event
  end

  defp mailbox do
    receive do
      message -> [message | mailbox()]
    after
      0 -> []
    end
  end
end
