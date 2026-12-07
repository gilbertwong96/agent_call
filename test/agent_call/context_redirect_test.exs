defmodule AgentCall.ContextRedirectTest do
  @moduledoc """
  A `context:` policy replacing the client and the request from a turn onward,
  design §9.7.

  A run is given one client and one request, and a harness that routes per turn
  — a smaller window for one request, a fallback provider, a different endpoint
  for a turn — had no way to say so without stopping the run and starting
  another one, which splits `run_id`, `usage`, `tool_calls` and `steps` and
  re-establishes every boundary by hand. `{:redirect, client, request}` keeps one
  run: the request is the one the run carries from then on, so `Pending` and
  `Checkpoint` store it and a resume continues it.
  """

  use ExUnit.Case, async: false

  alias AgentCall.{
    Error,
    Event,
    Fixtures,
    Pending,
    Result,
    RuntimeTool,
    TestHTTPServer,
    TestProvider,
    TestTools
  }

  alias LlmCall.{Client, Content, Message, Request, ToolResult, ToolSpec}

  setup do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "the second request goes to the redirected client, with the redirected model" do
    {first, _first_url} = start_server(Fixtures.openai_chat_tool_call("echo", %{"text" => "hi"}))

    # The client the run was called with points at the first server; every
    # client built now points at the second one, so a request that arrives here
    # was sent with the redirect's client.
    client = TestProvider.for_test()

    {second, second_url} = start_server(Fixtures.openai_chat_text("done"))

    parent = self()

    context = fn messages, %{step: step, request: request} ->
      if step == 1 do
        {:cont, messages}
      else
        {:redirect, TestProvider.for_test(base_url: second_url),
         %{request | model: "smaller", messages: messages}}
      end
    end

    assert {:ok, %Result{} = result} =
             AgentCall.run(client, request([TestTools.Echo]),
               context: context,
               on_event: fn event -> send(parent, {:event, event}) end
             )

    assert [first_request] = TestHTTPServer.requests(first)
    assert [second_request] = TestHTTPServer.requests(second)

    assert model(first_request) == "test"
    assert model(second_request) == "smaller"

    # One run: the transcript continued across the redirect instead of restarting.
    assert [user, assistant, tool_turn] = messages(second_request)
    assert user["role"] == "user"
    assert assistant["role"] == "assistant"
    assert tool_turn["role"] == "tool"
    assert tool_turn["content"] =~ "hi"

    assert result.steps == 2
    assert result.tool_calls == 1

    events = event_messages()

    # Turn 1's policy passed the messages through, so it emits no
    # `:context_updated`; only the redirect does, and it names the model a
    # renderer has to relabel to.
    assert Enum.map(events, & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :tool_result,
             :checkpoint,
             :context_updated,
             :step_started,
             :step_finished,
             :finished
           ]

    assert %Event{step: 2, data: %{before: 3, after: 3, model: "smaller"}} =
             Enum.find(events, &(&1.type == :context_updated))
  end

  test "a redirect keeps the tool set it names, and its runners" do
    {_first, _url} = start_server(Fixtures.openai_chat_tool_call("echo", %{"text" => "hi"}))
    client = TestProvider.for_test()
    {_second, second_url} = start_server(Fixtures.openai_chat_text("done"))

    context = fn messages, %{step: step, request: request} ->
      if step == 1 do
        {:cont, messages}
      else
        {:redirect, TestProvider.for_test(base_url: second_url),
         %{request | messages: messages, tools: [TestTools.Weather]}}
      end
    end

    assert {:ok, %Result{}} =
             AgentCall.run(client, request([TestTools.Echo]),
               context: context,
               on_event: fn %Event{type: :step_started, data: data} ->
                 send(self(), {:offered, data.tools})
               end
             )

    assert_received {:offered, ["echo"]}
    assert_received {:offered, ["forecast"]}
  end

  test "a redirect survives an approval pause: resume/3 continues the redirected request" do
    {first, _first_url} = start_server(Fixtures.openai_chat_tool_call("echo", %{"text" => "one"}))
    client = TestProvider.for_test()

    {second, second_url} =
      start_server([
        Fixtures.openai_chat_tool_call("gated", %{"text" => "approve?"}),
        Fixtures.openai_chat_text("done")
      ])

    context = fn messages, %{step: step, request: request} ->
      if step == 1 do
        {:cont, messages}
      else
        {:redirect, TestProvider.for_test(base_url: second_url),
         %{request | model: "smaller", messages: messages}}
      end
    end

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(client, request([TestTools.Echo, TestTools.Gated]), context: context)

    # The record carries the redirected request, which is what resume/3 rebuilds
    # from; the client is not stored, so the caller passes the one the redirect
    # chose.
    assert pending.request.model == "smaller"
    assert [_turn_one] = TestHTTPServer.requests(first)

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(base_url: second_url), pending,
               approval: :granted
             )

    assert [paused_request, resumed_request] = TestHTTPServer.requests(second)
    assert model(paused_request) == "smaller"
    assert model(resumed_request) == "smaller"

    assert Enum.any?(
             tool_results(result),
             &(&1.name == "gated" and &1.content == "approve?")
           )
  end

  test "a redirect that names a runtime tool by its spec still runs the runner" do
    parent = self()

    spec = %ToolSpec{
      name: "weather",
      description: "forecast",
      parameters: %{"type" => "object", "properties" => %{"city" => %{"type" => "string"}}}
    }

    tool =
      RuntimeTool.new(spec, fn "weather", %{"city" => city}, _opts ->
        send(parent, {:ran, city})
        {:ok, 21.5}
      end)

    # Turn 1 runs the module tool, then the run redirects to the bare spec, so
    # the runner the run declared is the only one left to dispatch turn 2's call.
    TestHTTPServer.put_responses([
      respond_tuple(Fixtures.openai_chat_tool_call("echo", %{"text" => "hi"})),
      respond_tuple(Fixtures.openai_chat_tool_call("weather", %{"city" => "Oslo"})),
      respond_tuple(Fixtures.openai_chat_text("done"))
    ])

    context = fn messages, %{step: step, request: request} ->
      if step == 1,
        do: {:cont, messages},
        else: {:redirect, TestProvider.for_test(), %{request | messages: messages, tools: [spec]}}
    end

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo, tool]),
               context: context
             )

    assert_received {:ran, "Oslo"}
    assert result.tool_calls == 2

    assert Enum.any?(
             tool_results(result),
             &(&1.name == "weather" and not &1.is_error and &1.content =~ "21.5")
           )
  end

  test "a runner an earlier redirect supplied still runs after a second redirect" do
    parent = self()

    spec = %ToolSpec{
      name: "weather",
      description: "forecast",
      parameters: %{"type" => "object", "properties" => %{"city" => %{"type" => "string"}}}
    }

    tool =
      RuntimeTool.new(spec, fn "weather", %{"city" => city}, _opts ->
        send(parent, {:ran, city})
        {:ok, 21.5}
      end)

    TestHTTPServer.put_responses([
      respond_tuple(Fixtures.openai_chat_tool_call("echo", %{"text" => "hi"})),
      respond_tuple(Fixtures.openai_chat_tool_call("weather", %{"city" => "Oslo"})),
      respond_tuple(Fixtures.openai_chat_tool_call("weather", %{"city" => "Rome"})),
      respond_tuple(Fixtures.openai_chat_text("done"))
    ])

    # Turn 2 redirects to the runtime tool, turn 3 to its bare spec: the runner
    # the first redirect supplied is the only one left to dispatch turn 3's call.
    context = fn messages, %{step: step, request: request} ->
      cond do
        step == 1 ->
          {:cont, messages}

        step == 2 ->
          {:redirect, TestProvider.for_test(), %{request | messages: messages, tools: [tool]}}

        true ->
          {:redirect, TestProvider.for_test(), %{request | messages: messages, tools: [spec]}}
      end
    end

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo]), context: context)

    assert_received {:ran, "Oslo"}
    assert_received {:ran, "Rome"}
    assert result.tool_calls == 3
  end

  test "a redirect-added runtime tool needs its runner again on a resume" do
    parent = self()

    spec = %ToolSpec{
      name: "weather",
      description: "forecast",
      parameters: %{"type" => "object", "properties" => %{"city" => %{"type" => "string"}}}
    }

    tool =
      RuntimeTool.new(spec, fn "weather", %{"city" => city}, _opts ->
        send(parent, {:ran, city})
        {:ok, 21.5}
      end)

    TestHTTPServer.put_responses([
      respond_tuple(Fixtures.openai_chat_tool_call("echo", %{"text" => "hi"})),
      respond_tuple(Fixtures.openai_chat_tool_call("weather", %{"city" => "Oslo"})),
      respond_tuple(Fixtures.openai_chat_text("done"))
    ])

    context = fn messages, %{step: step, request: request} ->
      if step == 1 do
        {:cont, messages}
      else
        {:redirect, TestProvider.for_test(), %{request | messages: messages, tools: [tool]}}
      end
    end

    assert {:ok, %Result{}} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo]),
               context: context,
               on_event: fn
                 %Event{type: :checkpoint, data: %{checkpoint: checkpoint}} ->
                   send(parent, {:checkpoint, checkpoint})

                 _event ->
                   :ok
               end
             )

    assert_received {:ran, "Oslo"}

    # The checkpoint after the redirected tool turn is the one that carries the
    # redirect's tool set; the earlier one still has the run's original request.
    checkpoints = collect_checkpoints()
    checkpoint = List.last(checkpoints)

    assert Enum.map(checkpoint.request.tools, & &1.name) == ["weather"]

    TestHTTPServer.reset()

    TestHTTPServer.put_responses([
      respond_tuple(Fixtures.openai_chat_tool_call("weather", %{"city" => "Rome"})),
      respond_tuple(Fixtures.openai_chat_text("done"))
    ])

    # The checkpoint stores the lowered entry, so the resumed run offers the tool
    # and cannot dispatch it: the readable missing-runner result, not a crash.
    assert {:ok, %Result{} = resumed} =
             AgentCall.resume_checkpoint(TestProvider.for_test(), checkpoint, [])

    refute_received {:ran, "Rome"}

    assert Enum.any?(
             tool_results(resumed),
             &(&1.name == "weather" and &1.is_error and &1.content =~ "no runner")
           )
  end

  test "a checkpoint taken before the redirect resumes on the old model" do
    parent = self()

    TestHTTPServer.put_responses([
      respond_tuple(Fixtures.openai_chat_tool_call("echo", %{"text" => "hi"})),
      respond_tuple(Fixtures.openai_chat_text("done"))
    ])

    context = fn messages, %{step: step, request: request} ->
      if step == 1,
        do: {:cont, messages},
        else:
          {:redirect, TestProvider.for_test(), %{request | model: "smaller", messages: messages}}
    end

    assert {:ok, %Result{}} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo]),
               context: context,
               on_event: fn
                 %Event{type: :checkpoint, data: %{checkpoint: checkpoint}} ->
                   send(parent, {:checkpoint, checkpoint})

                 _event ->
                   :ok
               end
             )

    assert_received {:checkpoint, checkpoint}
    assert checkpoint.request.model == "test"

    TestHTTPServer.reset()
    respond(Fixtures.openai_chat_text("done"))

    assert {:ok, %Result{}} =
             AgentCall.resume_checkpoint(TestProvider.for_test(), checkpoint, [])

    # The redirect only ever applied to the requests after it, so this checkpoint
    # resumes on the model that wrote it.
    assert [request] = TestHTTPServer.requests()
    assert model(request) == "test"
  end

  test "a checkpoint emitted after a redirected turn carries the redirected request" do
    parent = self()

    TestHTTPServer.put_responses([
      respond_tuple(Fixtures.openai_chat_tool_call("echo", %{"text" => "one"})),
      respond_tuple(Fixtures.openai_chat_tool_call("echo", %{"text" => "two"})),
      respond_tuple(Fixtures.openai_chat_text("done"))
    ])

    context = fn messages, %{step: step, request: request} ->
      if step == 1,
        do: {:cont, messages},
        else:
          {:redirect, TestProvider.for_test(), %{request | model: "smaller", messages: messages}}
    end

    assert {:ok, %Result{}} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo]),
               context: context,
               on_event: fn
                 %Event{type: :checkpoint, data: %{checkpoint: checkpoint}} ->
                   send(parent, {:checkpoint, checkpoint})

                 _event ->
                   :ok
               end
             )

    assert_received {:checkpoint, first}
    assert_received {:checkpoint, second}
    assert first.request.model == "test"
    assert second.request.model == "smaller"
  end

  test "a malformed redirect is a configuration error before any request" do
    respond(Fixtures.openai_chat_tool_call("echo", %{"text" => "hi"}))

    valid = request([TestTools.Echo])
    message = hd(valid.messages)

    answers = [
      {:redirect, :not_a_client, valid},
      {:redirect, %Client{}, :not_a_request},
      {:redirect, %Client{}, %{valid | messages: []}},
      {:redirect, %Client{}, %{valid | messages: [message, :not_a_message]}},
      {:redirect, %Client{}, %{valid | tools: [:not_a_tool]}},
      {:redirect, %Client{}, %{valid | tools: [%ToolSpec{name: "deploy", parameters: "no"}]}}
    ]

    for answer <- answers do
      assert {:error, %Error{kind: :configuration}} =
               AgentCall.run(TestProvider.for_test(), valid, context: fn _, _ -> answer end),
             "#{inspect(answer)} was not refused as a configuration error"

      assert TestHTTPServer.requests() == []
    end
  end

  test "a hand-built redirect record is refused rather than crashing the run" do
    respond(Fixtures.openai_chat_tool_call("echo", %{"text" => "hi"}))

    request = request([TestTools.Echo])

    answers = [
      # A struct tag without the record's fields: the loop must not read
      # `request.tools` off it and raise.
      {:redirect, %{__struct__: Client}, request},
      {:redirect, %Client{}, %{__struct__: Request, model: "test", messages: request.messages}}
    ]

    for answer <- answers do
      assert {:error, %Error{kind: :configuration}} =
               AgentCall.run(TestProvider.for_test(), request, context: fn _, _ -> answer end)

      assert TestHTTPServer.requests() == []
    end
  end

  test "{:cont, messages, entries} still narrows without redirecting" do
    TestHTTPServer.put_responses([
      respond_tuple(Fixtures.openai_chat_tool_call("echo", %{"text" => "hi"})),
      respond_tuple(Fixtures.openai_chat_text("done"))
    ])

    context = fn messages, _info -> {:cont, messages, [TestTools.Echo]} end

    assert {:ok, %Result{}} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Echo, TestTools.Weather]),
               context: context
             )

    assert [first, second] = TestHTTPServer.requests()
    assert model(first) == "test"
    assert model(second) == "test"
    assert offered_names(second) == ["echo"]
  end

  defp start_server(body) when is_binary(body), do: start_server([body])

  defp start_server(bodies) when is_list(bodies) do
    # `start/0` publishes the newest server as the one the helpers target, so
    # each server's response is queued before the next one is started.
    pid = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(pid) end)

    TestHTTPServer.put_responses(Enum.map(bodies, &respond_tuple/1))

    {pid, TestHTTPServer.url()}
  end

  defp model(%{body: body}), do: body |> JSON.decode!() |> Map.fetch!("model")

  defp messages(%{body: body}), do: body |> JSON.decode!() |> Map.fetch!("messages")

  defp offered_names(%{body: body}) do
    body
    |> JSON.decode!()
    |> Map.get("tools", [])
    |> Enum.map(& &1["function"]["name"])
  end

  defp tool_results(%Result{transcript: transcript}) do
    for %Message{content: content} <- transcript,
        %ToolResult{} = result <- content,
        do: result
  end

  defp request(tools) do
    %Request{
      model: "test",
      messages: [%Message{role: :user, content: [%Content.Text{text: "ping"}]}],
      tools: tools
    }
  end

  defp respond(body), do: TestHTTPServer.put_response(respond_tuple(body))

  defp respond_tuple(body) do
    {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}
  end

  defp event_messages(acc \\ []) do
    receive do
      {:event, %Event{} = event} -> event_messages([event | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp collect_checkpoints(acc \\ []) do
    receive do
      {:checkpoint, checkpoint} -> collect_checkpoints([checkpoint | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
