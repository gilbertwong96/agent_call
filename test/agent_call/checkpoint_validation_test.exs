defmodule AgentCall.CheckpointValidationTest do
  use ExUnit.Case, async: true

  alias AgentCall.{Checkpoint, Fixtures, Pending, TestHTTPServer, TestProvider}
  alias LlmCall.{Content, Message, Request, Response}
  alias ToolCall.Approval

  defp message(text), do: %Message{role: :user, content: [%Content.Text{text: text}]}

  defp request, do: %Request{model: "test", messages: [message("hi")], tools: []}

  defp response(fixture), do: {:ok, %{status: 200, headers: [], body: fixture}}

  defp approval,
    do: %Approval.Request{
      id: "approval_1",
      module: __MODULE__,
      tool: "count",
      args: %{},
      inserted_at: DateTime.utc_now()
    }

  defp head, do: %LlmCall.ToolCall{id: "call_1", name: "count", arguments: %{}}

  defp pending(overrides) do
    Map.merge(
      %Pending{
        kind: :approval,
        request: request(),
        approval: approval(),
        transcript: [message("hi")],
        results: [nil],
        remaining: [head()],
        steps: 1,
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

  test "resume rejects a fake head without crashing" do
    pending = pending(remaining: [%{__struct__: LlmCall.ToolCall}])

    assert {:error, %AgentCall.Error{kind: :configuration}} =
             AgentCall.resume(%LlmCall.Client{}, pending, approval: :granted)
  end

  test "resume rejects a fake usage without crashing" do
    pending = pending(usage: %{__struct__: LlmCall.Usage})

    assert {:error, %AgentCall.Error{kind: :configuration}} =
             AgentCall.resume(%LlmCall.Client{}, pending, approval: :granted)
  end

  test "resume rejects a fake result slot without crashing" do
    pending = pending(results: [%{__struct__: LlmCall.ToolResult}], remaining: [])

    assert {:error, %AgentCall.Error{kind: :configuration}} =
             AgentCall.resume(%LlmCall.Client{}, pending, approval: :granted)
  end

  test "resume rejects a fake transcript message without crashing" do
    pending = pending(transcript: [message("hi"), %{__struct__: LlmCall.Message}])

    assert {:error, %AgentCall.Error{kind: :configuration}} =
             AgentCall.resume(%LlmCall.Client{}, pending, approval: :granted)
  end

  test "resume rejects a fake nested input without crashing" do
    pending =
      pending(kind: :input, input: %{__struct__: AgentCall.Input}, remaining: [], results: [])

    assert {:error, %AgentCall.Error{kind: :configuration}} =
             AgentCall.resume(%LlmCall.Client{}, pending, input: {:answer, "yes"})
  end

  test "resume_checkpoint rejects a fake transcript without crashing" do
    checkpoint =
      checkpoint(transcript: [message("hi"), %{__struct__: LlmCall.Message}])

    assert {:error, %AgentCall.Error{kind: :configuration}} =
             AgentCall.resume_checkpoint(%LlmCall.Client{}, checkpoint, [])
  end

  test "Checkpoint.load rejects a nested fake struct" do
    checkpoint = checkpoint(transcript: [message("hi"), %{__struct__: LlmCall.Message}])

    envelope = :erlang.term_to_binary(%{version: 1, type: :checkpoint, payload: checkpoint})

    assert {:error, :invalid} = Checkpoint.load(envelope)
  end

  test "Checkpoint.load rejects a reference in a record" do
    pending = pending(transcript: [message("hi"), make_ref()])

    envelope = :erlang.term_to_binary(%{version: 1, type: :pending, payload: pending})

    assert {:error, :invalid} = Checkpoint.load(envelope)
  end

  test "Checkpoint.dump rejects a record load would reject" do
    checkpoint = checkpoint(transcript: [%{__struct__: LlmCall.Message}])

    assert_raise ArgumentError, fn -> Checkpoint.dump(checkpoint) end
  end

  test "run uses the stream option as the request stream source of truth" do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    TestHTTPServer.put_responses([response(Fixtures.openai_chat_text("ok"))])

    assert {:ok, result} =
             AgentCall.run(
               TestProvider.for_test(),
               %Request{model: "test", messages: [message("hi")], stream: true},
               stream: false
             )

    assert Response.text(result.response) == "ok"
  end
end
