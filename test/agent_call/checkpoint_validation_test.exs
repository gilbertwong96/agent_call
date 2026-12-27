defmodule AgentCall.CheckpointValidationTest do
  use ExUnit.Case, async: true

  alias AgentCall.{Checkpoint, Fixtures, Pending, Result, TestHTTPServer, TestProvider}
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

  defp result(overrides \\ []) do
    Map.merge(
      %Result{
        run_id: "run-1",
        response: %Response{
          id: "resp_1",
          model: "test",
          content: [%Content.Text{text: "ok"}],
          stop_reason: :end_turn,
          usage: %LlmCall.Usage{input_tokens: 1, output_tokens: 1, total_tokens: 2},
          raw: %{}
        },
        transcript: [message("hi")],
        usage: %LlmCall.Usage{input_tokens: 1, output_tokens: 1, total_tokens: 2},
        steps: 1,
        tool_calls: 0,
        stop_reason: :end_turn,
        halt_reason: nil,
        truncated?: false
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

  test "a record whose request carries one malformed field is refused" do
    # One mutation per shape the request validators name, so a clause that is
    # added or dropped shows up here rather than in a corrupted record that
    # decodes and then reaches a codec. The `make_ref/0` mutations reach the
    # branches that fire when a field's own shape walk fails, which a value of
    # the wrong type would not: that is the next clause along.
    mutations = [
      {"output", &put_in(&1.request.output, :nope)},
      {"a system of the wrong type", &put_in(&1.request.system, 42)},
      {"a system list holding something that is not a struct",
       &put_in(&1.request.system, [%{__struct__: Nope}])},
      {"tool_choice", &put_in(&1.request.tool_choice, :nope)},
      {"an allowed list holding something that is not a struct",
       &put_in(&1.request.tool_choice, {:allowed, [%{__struct__: Nope}]})},
      {"modalities", &put_in(&1.request.modalities, :nope)},
      {"a modalities list holding something that is not a struct",
       &put_in(&1.request.modalities, [%{__struct__: Nope}])},
      {"reasoning", &put_in(&1.request.reasoning, :nope)},
      {"params", &put_in(&1.request.params, :nope)},
      {"a param value that is not wire-shaped", &put_in(&1.request.params, %{"a" => :atom})},
      {"a param list holding something that is not a struct",
       &put_in(&1.request.params, %{"a" => [%{__struct__: Nope}]})},
      {"a message part that is not a content part",
       &put_in(&1.transcript, [%Message{role: :user, content: [%{}]}])},
      {"a result whose content is an improper list",
       fn record ->
         part = %LlmCall.ToolResult{
           call_id: "c",
           name: "n",
           content: [%Content.Text{text: "t"} | :tail]
         }

         %{record | results: [part], remaining: []}
       end},
      {"a result whose content carries a non-text part",
       fn record ->
         part = %LlmCall.ToolResult{
           call_id: "c",
           name: "n",
           content: [%Content.Thinking{text: "t"}]
         }

         %{record | results: [part], remaining: []}
       end}
    ]

    for {label, mutate} <- mutations do
      assert {:error, _reason} = Checkpoint.validate(mutate.(pending([]))),
             "accepted a record whose #{label} is malformed"
    end

    assert {:error, :not_a_record} = Checkpoint.validate(:not_a_record)
    assert Checkpoint.validate_term(%{}) == :ok
  end

  test "the wire shapes a request may legitimately carry are accepted" do
    # The other side of the same validators: every shape here returns true and
    # used to be reachable only from a run, never from a stored record.
    head = fn arguments_error ->
      %LlmCall.ToolCall{id: "c", name: "count", arguments: %{}, arguments_error: arguments_error}
    end

    for arguments_error <- [
          {:invalid_json, "unexpected byte"},
          {:too_large, 4_096},
          :no_json_decoder
        ] do
      record = pending(results: [nil], remaining: [head.(arguments_error)])
      assert Checkpoint.validate(record) == :ok, "refused #{inspect(arguments_error)}"
    end

    nil_param = %{pending([]) | request: %{request() | params: %{"a" => nil}}}
    assert Checkpoint.validate(nil_param) == :ok

    for part <- [
          %Content.Image{source: {:file_id, "file_1"}},
          %Content.File{source: {:url, "https://example.test/a.pdf"}},
          %Content.Video{source: {:base64, "AAAA"}}
        ] do
      record = %{pending([]) | transcript: [%Message{role: :user, content: [part]}]}

      assert Checkpoint.validate(record) == :ok, "refused #{inspect(part)}"
    end
  end

  test "a Result round-trips only when every field has the documented shape" do
    result = result()

    assert Checkpoint.validate_term(result) == :ok

    for {label, bad} <- [
          {"a transcript that is not a list", %{result | transcript: :bad}},
          {"a transcript holding a non-message", %{result | transcript: [42]}},
          {"an improper transcript", %{result | transcript: [message("hi") | :tail]}},
          {"a transcript with a fake message",
           %{result | transcript: [%{__struct__: LlmCall.Message}]}},
          {"a transcript with an invalid role",
           %{result | transcript: [%Message{role: :tool, content: []}]}},
          {"a response that is not a response", %{result | response: :bad}},
          {"a response with content that is not a list",
           %{result | response: %{result.response | content: :bad}}},
          {"a response with an invalid stop_reason",
           %{result | response: %{result.response | stop_reason: :nope}}},
          {"a response with fake usage",
           %{result | response: %{result.response | usage: %{__struct__: LlmCall.Usage}}}},
          {"a response with non-portable raw",
           %{result | response: %{result.response | raw: %{"hook" => fn -> :ok end}}}},
          {"a response with a non-map raw", %{result | response: %{result.response | raw: :bad}}},
          {"usage that is not a usage", %{result | usage: :bad}},
          {"a non-string run_id", %{result | run_id: 123}},
          {"a nil run_id", %{result | run_id: nil}},
          {"an empty run_id", %{result | run_id: ""}},
          {"negative steps", %{result | steps: -1}},
          {"negative tool_calls", %{result | tool_calls: -1}},
          {"an invalid stop_reason", %{result | stop_reason: :nope}},
          {"an invalid halt_reason", %{result | halt_reason: {:nope, :x}}},
          {"a non-boolean truncated?", %{result | truncated?: :yes}},
          {"a response whose stop_reason disagrees with the result",
           %{result | stop_reason: :max_tokens}},
          {"a nil stop_reason with a response", %{result | stop_reason: nil}},
          {"a stop_reason without a response", %{result | response: nil}},
          {"a truncated result without a cancel", %{result | truncated?: true}},
          {"a truncated result without a response",
           %{
             result
             | truncated?: true,
               response: nil,
               stop_reason: nil,
               halt_reason: {:cancelled, :x}
           }},
          {"a truncated result with a non-cancel halt",
           %{
             result
             | truncated?: true,
               response: %{result.response | stop_reason: :unknown},
               stop_reason: :unknown,
               halt_reason: :budget
           }},
          {"an extra field", Map.put(result, :extra, 1)},
          {"a missing field", Map.delete(result, :usage)}
        ] do
      assert {:error, {:result, _}} = Checkpoint.validate_term(bad), "accepted #{label}"
      assert_raise ArgumentError, fn -> Checkpoint.dump(bad) end

      envelope = :erlang.term_to_binary(%{version: 1, type: :result, payload: bad})
      assert {:error, :invalid} = Checkpoint.load(envelope)
    end
  end

  test "a non-portable Result is rejected by validate_term, dump and load" do
    for unsafe <- [fn -> :ok end, self(), make_ref()] do
      result = %{result() | halt_reason: {:cancelled, unsafe}}

      assert {:error, :not_portable} = Checkpoint.validate_term(unsafe)
      assert {:error, {:result, _}} = Checkpoint.validate_term(result)
      assert_raise ArgumentError, fn -> Checkpoint.dump(result) end

      envelope = :erlang.term_to_binary(%{version: 1, type: :result, payload: result})
      assert {:error, :invalid} = Checkpoint.load(envelope)
    end
  end

  test "validate_term accepts a Message, Request and Result and rejects a port" do
    assert Checkpoint.validate_term(message("hi")) == :ok
    assert Checkpoint.validate_term(request()) == :ok
    assert Checkpoint.validate_term(result()) == :ok

    assert executable = System.find_executable("cat")
    port = Port.open({:spawn_executable, executable}, [])

    try do
      assert {:error, :not_portable} = Checkpoint.validate_term(port)

      result = %{result() | halt_reason: {:cancelled, port}}
      assert {:error, {:result, _}} = Checkpoint.validate_term(result)
    after
      Port.close(port)
    end
  end

  test "validate_live accepts a raw content part in a system list" do
    request = %{
      request()
      | system: [
          %Content.Text{text: "sys"},
          %Content.Raw{data: %{"type" => "tool_addition"}}
        ]
    }

    assert Checkpoint.validate_live(request) == :ok
  end

  test "validate_live rejects a raw system part whose data is not a map" do
    request = %{request() | system: [%Content.Raw{data: :bad}]}

    assert {:error, {:request, _}} = Checkpoint.validate_live(request)
  end

  test "validate_live rejects a system list part that is not text or raw" do
    request = %{request() | system: [%Content.Thinking{text: "thought"}]}

    assert {:error, {:request, _}} = Checkpoint.validate_live(request)
  end

  test "a thinking part with a non-string id is refused by validate and load" do
    message = %Message{role: :assistant, content: [%Content.Thinking{text: "t", id: "rs_1"}]}
    record = checkpoint(transcript: [message])
    assert Checkpoint.validate(record) == :ok
    assert Checkpoint.validate_live(message) == :ok

    bad_message = %Message{role: :assistant, content: [%Content.Thinking{text: "t", id: 123}]}
    bad_record = checkpoint(transcript: [bad_message])
    assert {:error, _} = Checkpoint.validate(bad_record)
    assert {:error, {:message, _}} = Checkpoint.validate_live(bad_message)

    envelope = :erlang.term_to_binary(%{version: 1, type: :checkpoint, payload: bad_record})
    assert {:error, :invalid} = Checkpoint.load(envelope)
  end

  test "a checkpoint with a raw system part round-trips and refuses a fun in its data" do
    request = %{request() | system: [%Content.Raw{data: %{"type" => "tool_addition"}}]}
    record = checkpoint(request: request)

    assert {:ok, loaded} = record |> Checkpoint.dump() |> Checkpoint.load()
    assert loaded == record

    unportable =
      checkpoint(request: %{request | system: [%Content.Raw{data: %{fun: fn -> :ok end}}]})

    assert_raise ArgumentError, fn -> Checkpoint.dump(unportable) end

    envelope =
      :erlang.term_to_binary(%{version: 1, type: :checkpoint, payload: unportable})

    assert {:error, :invalid} = Checkpoint.load(envelope)
  end

  test "dump and load round-trip the compression settings a caller may choose" do
    record = pending([])

    for opts <- [[compress: true], [compress: false], [compress: 9], [compress: :auto]] do
      assert {:ok, loaded} = record |> Checkpoint.dump(opts) |> Checkpoint.load()
      assert loaded == record
    end

    # A payload holding a media source is written uncompressed under `:auto`,
    # because deflating already-compressed bytes costs more than it saves.
    for part <- [
          %Content.File{source: {:url, "https://example.test/a.pdf"}},
          %Content.Video{source: {:base64, "AAAA"}}
        ] do
      media = %{pending([]) | transcript: [%Message{role: :user, content: [part]}]}
      assert {:ok, loaded} = media |> Checkpoint.dump() |> Checkpoint.load()
      assert loaded == media
    end
  end

  test "a pending whose transcript is not a proper list is refused by name" do
    # `is_list/1` accepts an improper list, so the proper-list check is what
    # stands between a decoded record and `Enum.split_with/2` raising.
    pending = pending(transcript: [message("hi") | :tail])

    assert {:error, %AgentCall.Error{kind: :configuration, message: message}} =
             AgentCall.resume(%LlmCall.Client{}, pending, approval: :granted)

    assert message =~ "not a proper list"
  end

  test "a result slot with no call id and no name matches nothing" do
    assistant = %Message{role: :assistant, content: [head()]}
    slot = %LlmCall.ToolResult{call_id: nil, name: nil, content: "x"}

    pending =
      pending(
        transcript: [message("hi"), assistant],
        results: [slot],
        remaining: [head()]
      )

    assert {:error, %AgentCall.Error{kind: :configuration, message: message}} =
             AgentCall.resume(%LlmCall.Client{}, pending, approval: :granted)

    # A slot with neither identifier cannot be paired with the call it answers,
    # and guessing by position would attach a result to the wrong call.
    assert message =~ "does not match the assistant call"
  end

  test "resume rejects a fake head without crashing" do
    pending = pending(remaining: [%{__struct__: LlmCall.ToolCall}])

    assert {:error, %AgentCall.Error{kind: :configuration}} =
             AgentCall.resume(%LlmCall.Client{}, pending, approval: :granted)
  end

  test "a caller argument that is not the documented shape is a configuration error" do
    client = %LlmCall.Client{}

    assert {:error, %AgentCall.Error{kind: :configuration, message: message}} =
             AgentCall.resume(client, :not_a_pending, [])

    assert message =~ "resume/3 expects"

    assert {:error, %AgentCall.Error{kind: :configuration, message: checkpoint_message}} =
             AgentCall.resume_checkpoint(client, :not_a_checkpoint, [])

    assert checkpoint_message =~ "resume_checkpoint/3 expects"
  end

  test "a hand-built pending whose scalars or pause payload disagree with its kind is refused" do
    client = %LlmCall.Client{}

    # Negative counters, an input pause carrying an approval, and an approval
    # pause with no call left to dispatch are all shapes only a hand-built
    # record can have; each names the field rather than crashing.
    for {label, record, opts} <- [
          {"negative steps", pending(steps: -1), [approval: :granted]},
          {"an input pause with an approval",
           pending(kind: :input, input: nil, results: [], remaining: []),
           [input: {:answer, "a"}]},
          {"an approval pause with no remaining call", pending(remaining: []),
           [approval: :granted]}
        ] do
      assert {:error, %AgentCall.Error{kind: :configuration}} =
               AgentCall.resume(client, record, opts),
             "accepted a pending with #{label}"
    end
  end

  test "a call with neither identifier cannot be paired with its result" do
    # The mirror of the slot case: here the *call* has no id and no name, so
    # position is the only thing left and position is what these checks refuse to
    # guess from.
    call = %LlmCall.ToolCall{id: nil, name: nil, arguments: %{}}
    slot = %LlmCall.ToolResult{call_id: "call_1", name: "count", content: "x"}

    pending =
      pending(
        transcript: [message("hi"), %Message{role: :assistant, content: [call]}],
        results: [slot],
        remaining: [call]
      )

    assert {:error, %AgentCall.Error{kind: :configuration, message: message}} =
             AgentCall.resume(%LlmCall.Client{}, pending, approval: :granted)

    assert message =~ "does not match the assistant call"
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
