defmodule AgentCall.ResumeIntegrityTest do
  use ExUnit.Case, async: true

  alias AgentCall.{Checkpoint, Error, Pending}
  alias LlmCall.{Content, Message, Request, Usage}
  alias ToolCall.Approval

  defp message(text), do: %Message{role: :user, content: [%Content.Text{text: text}]}

  defp request(tools \\ []),
    do: %Request{model: "test", messages: [message("hi")], tools: tools}

  defp call(id, name, arguments), do: %LlmCall.ToolCall{id: id, name: name, arguments: arguments}

  defp result(call, content) do
    %LlmCall.ToolResult{call_id: call.id, name: call.name, content: content, is_error: false}
  end

  defp assistant(calls), do: %Message{role: :assistant, content: calls}

  defp approval(call) do
    %Approval.Request{
      id: "approval_1",
      module: AgentCall.TestTools.Echo,
      tool: call.name,
      args: call.arguments
    }
  end

  defp pending(overrides) do
    call = call("call_1", "echo", %{"text" => "hi"})

    Map.merge(
      %Pending{
        kind: :approval,
        request: request(),
        approval: approval(call),
        transcript: [assistant([call])],
        results: [nil],
        remaining: [call],
        steps: 0,
        tool_calls: 0,
        usage: nil,
        last_usage: nil,
        run_id: "run-1"
      },
      Map.new(overrides)
    )
  end

  defp checkpoint(overrides) do
    Map.merge(
      %Checkpoint{
        version: 1,
        run_id: "run-1",
        request: request(),
        transcript: [message("hi")],
        steps: 1,
        tool_calls: 1,
        usage: nil,
        last_usage: nil
      },
      Map.new(overrides)
    )
  end

  test "resume rejects a Pending missing its request instead of crashing" do
    pending = %{__struct__: Pending, kind: :approval}

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.resume(%LlmCall.Client{}, pending, approval: :granted)
  end

  test "resume rejects a Pending missing its kind instead of crashing" do
    pending = %{__struct__: Pending}

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.resume(%LlmCall.Client{}, pending, approval: :granted)
  end

  test "resume rejects results slots that do not match remaining" do
    call1 = call("call_1", "echo", %{"text" => "one"})
    call2 = call("call_2", "echo", %{"text" => "two"})
    result1 = result(call1, "one")

    pending = %{
      pending(request: request([AgentCall.TestTools.Echo]))
      | approval: approval(call1),
        transcript: [assistant([call1, call2])],
        results: [result1, nil],
        remaining: [call1],
        tool_calls: 1
    }

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.resume(%LlmCall.Client{}, pending, approval: :granted)
  end

  test "resume rejects a completed result slot for the wrong call" do
    call1 = call("call_1", "echo", %{"text" => "one"})
    call2 = call("call_2", "echo", %{"text" => "two"})
    result2 = result(call2, "two")

    pending = %{
      pending(request: request([AgentCall.TestTools.Echo]))
      | approval: approval(call2),
        transcript: [assistant([call1, call2])],
        results: [result2, nil],
        remaining: [call2],
        tool_calls: 1
    }

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.resume(%LlmCall.Client{}, pending, approval: :granted)
  end

  test "Checkpoint.load rejects a Usage with a non-integer field" do
    checkpoint = checkpoint(usage: %Usage{input_tokens: :bad})

    envelope =
      :erlang.term_to_binary(%{version: 1, type: :checkpoint, payload: checkpoint})

    assert {:error, :invalid} = Checkpoint.load(envelope)
  end

  test "Checkpoint.dump rejects a Usage with a non-integer field" do
    checkpoint = checkpoint(usage: %Usage{input_tokens: :bad})

    assert_raise ArgumentError, fn -> Checkpoint.dump(checkpoint) end
  end

  test "resume_checkpoint rejects a Usage with a non-integer field" do
    checkpoint = checkpoint(usage: %Usage{input_tokens: :bad})

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.resume_checkpoint(%LlmCall.Client{}, checkpoint, max_steps: 1)
  end

  test "resume rejects a Pending with a non-struct usage" do
    pending = pending(usage: :bad)

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.resume(%LlmCall.Client{}, pending, approval: :granted)
  end

  test "run rejects a request missing its messages instead of crashing" do
    request = %{__struct__: Request, tools: []}

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.run(%LlmCall.Client{}, request, [])
  end

  test "run rejects a request whose messages are not a list" do
    request = %Request{model: "test", messages: :not_a_list, tools: []}

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.run(%LlmCall.Client{}, request, [])
  end
end
