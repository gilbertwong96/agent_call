defmodule AgentCall.CheckpointTest do
  @moduledoc """
  The versioned envelope around a pause and a completed tool turn: design §25.3.

  The envelope is a data format, not a store: these tests dump and load the
  records a caller would persist, and check that an unknown envelope version,
  a mismatched type and a non-portable payload are refused instead of half-read.
  """

  use ExUnit.Case, async: true

  alias AgentCall.{Checkpoint, Input, Pending, Result}

  alias Elixir.ToolCall.Approval
  alias LlmCall.{Content, Message, Request, Response, ToolCall, ToolResult, Usage}

  @inserted_at ~U[2026-11-25 10:00:00Z]

  test "a Pending round-trips through the envelope with every field intact" do
    pending = approval_pending()

    assert is_binary(Checkpoint.dump(pending))
    assert {:ok, %Pending{} = loaded} = Checkpoint.load(Checkpoint.dump(pending))
    assert loaded == pending
  end

  test "an input Pending round-trips with its caller payload" do
    pending = input_pending()

    assert {:ok, %Pending{} = loaded} = Checkpoint.load(Checkpoint.dump(pending))
    assert loaded == pending
    assert loaded.input.prompt == %{question: "Which region?", options: ["eu", "us"]}
  end

  test "a Checkpoint round-trips as itself at version 1" do
    checkpoint = checkpoint()

    assert Checkpoint.version() == 1
    assert checkpoint.version == 1
    assert is_binary(Checkpoint.dump(checkpoint))
    assert {:ok, %Checkpoint{version: 1} = loaded} = Checkpoint.load(Checkpoint.dump(checkpoint))
    assert loaded == checkpoint
  end

  test "a Result round-trips through the envelope with halt_reason and truncated?" do
    response = %{result().response | stop_reason: :unknown}

    result = %{
      result()
      | response: response,
        halt_reason: {:cancelled, :stream_aborted},
        truncated?: true,
        stop_reason: :unknown
    }

    assert {:ok, %Result{} = loaded} = Checkpoint.load(Checkpoint.dump(result))
    assert loaded == result
    assert loaded.halt_reason == {:cancelled, :stream_aborted}
    assert loaded.truncated?
  end

  test "a halted Result with no response round-trips" do
    result = %{result() | response: nil, stop_reason: nil, halt_reason: :budget}

    assert {:ok, ^result} = Checkpoint.load(Checkpoint.dump(result))
  end

  test "a Result round-trips every documented halt_reason" do
    for halt_reason <- [
          nil,
          :budget,
          {:context, :too_long},
          {:input, :closed},
          {:cancelled, :user}
        ] do
      result = %{result() | halt_reason: halt_reason}

      assert {:ok, ^result} = Checkpoint.load(Checkpoint.dump(result))
    end
  end

  test "dump stamps the current version on a checkpoint record" do
    checkpoint = checkpoint()

    for version <- [nil, 2] do
      hand_built = %{checkpoint | version: version}

      assert {:ok, %Checkpoint{version: 1} = loaded} =
               Checkpoint.load(Checkpoint.dump(hand_built))

      assert loaded == %{checkpoint | version: 1}
    end
  end

  describe "compression" do
    test "a text-only record is written compressed" do
      binary = Checkpoint.dump(checkpoint())
      plain = :erlang.term_to_binary(envelope_for(:checkpoint, checkpoint()))

      assert byte_size(binary) < div(byte_size(plain), 2)
      assert {:ok, %Checkpoint{} = loaded} = Checkpoint.load(binary)
      assert loaded == checkpoint()
    end

    test "a record carrying a base64 media source is written without compression" do
      checkpoint = checkpoint_with_image()
      binary = Checkpoint.dump(checkpoint)
      plain = :erlang.term_to_binary(envelope_for(:checkpoint, checkpoint))

      # Compressing an already-transparent base64 payload spends seconds to save
      # a fraction; the record is written as-is instead.
      assert byte_size(binary) == byte_size(plain)
      assert {:ok, %Checkpoint{} = loaded} = Checkpoint.load(binary)
      assert loaded == checkpoint
    end

    test "a Result carrying a base64 media source is written without compression" do
      image = %Content.Image{source: {:base64, Base.encode64(:binary.copy(<<7>>, 1_000))}}
      message = %Message{role: :user, content: [%Content.Text{text: "look"}, image]}
      result = %{result() | transcript: [message]}

      binary = Checkpoint.dump(result)
      plain = :erlang.term_to_binary(envelope_for(:result, result))

      assert byte_size(binary) == byte_size(plain)
      assert {:ok, ^result} = Checkpoint.load(binary)
    end

    test "a Result carrying media only in its response is written without compression" do
      image = %Content.Image{source: {:base64, Base.encode64(:binary.copy(<<7>>, 1_000))}}
      response = %{result().response | content: [%Content.Text{text: "look"}, image]}
      result = %{result() | response: response}

      binary = Checkpoint.dump(result)
      plain = :erlang.term_to_binary(envelope_for(:result, result))

      assert byte_size(binary) == byte_size(plain)
      assert {:ok, ^result} = Checkpoint.load(binary)
    end

    test "dump/2 takes an explicit compression level" do
      checkpoint = checkpoint()

      plain = Checkpoint.dump(checkpoint, compress: false)
      best = Checkpoint.dump(checkpoint, compress: 9)

      assert byte_size(plain) > byte_size(best)
      assert {:ok, ^checkpoint} = Checkpoint.load(plain)
      assert {:ok, ^checkpoint} = Checkpoint.load(best)
    end

    test "dump/2 says what it accepts instead of failing a clause match" do
      record = checkpoint()

      # `dump/2`'s own validation is `ArgumentError` (a caller bug, not data), so
      # a caller passing the wrong shape gets a message that names the option
      # rather than a bare `FunctionClauseError` from the private clause.
      for opts <- [:nope, %{}, nil, [compress: :nope], [unknown: true]] do
        assert_raise ArgumentError, fn -> Checkpoint.dump(record, opts) end
      end
    end

    test "both encodings load as the same record" do
      for record <- [checkpoint(), approval_pending(), input_pending(), result()] do
        for opts <- [[], [compress: false], [compress: 1]] do
          assert {:ok, loaded} = Checkpoint.load(Checkpoint.dump(record, opts))
          assert loaded == record
        end
      end
    end
  end

  test "an envelope version the release does not know is unsupported" do
    assert Checkpoint.load(envelope(version: 99, type: :pending, payload: approval_pending())) ==
             {:error, :unsupported_version}

    assert Checkpoint.load(envelope(version: 99, type: :checkpoint, payload: checkpoint())) ==
             {:error, :unsupported_version}

    assert Checkpoint.load(envelope(version: 99, type: :result, payload: result())) ==
             {:error, :unsupported_version}
  end

  test "a malformed envelope is invalid" do
    pending = approval_pending()
    checkpoint = checkpoint()

    assert Checkpoint.load(envelope(type: :other, payload: pending)) == {:error, :invalid}
    assert Checkpoint.load(envelope(type: :pending, payload: checkpoint)) == {:error, :invalid}
    assert Checkpoint.load(envelope(type: :checkpoint, payload: pending)) == {:error, :invalid}

    assert Checkpoint.load(envelope(type: :result, payload: pending)) == {:error, :invalid}
    assert Checkpoint.load(envelope(type: :result, payload: checkpoint)) == {:error, :invalid}
    assert Checkpoint.load(envelope(type: :pending, payload: result())) == {:error, :invalid}
    assert Checkpoint.load(envelope(type: :checkpoint, payload: result())) == {:error, :invalid}

    assert Checkpoint.load(envelope(type: :checkpoint, payload: %{checkpoint | version: 2})) ==
             {:error, :invalid}

    assert Checkpoint.load(:erlang.term_to_binary(:not_an_envelope)) == {:error, :invalid}
    assert Checkpoint.load(<<131, 0, 1, 2, 3, 255>>) == {:error, :invalid}
    assert Checkpoint.load(:not_a_binary) == {:error, :invalid}
  end

  describe "exact field sets" do
    test "a record with an extra field is not the record it claims to be" do
      # Every `shape/2` clause pins the exact field set, so a struct carrying
      # one more field is refused rather than read with the extra ignored.
      checkpoint = checkpoint()
      extra = Map.put(checkpoint, :hidden, :state)

      assert Checkpoint.validate(extra) == {:error, {:shape, Checkpoint}}
      assert_raise ArgumentError, ~r/invalid checkpoint record/, fn -> Checkpoint.dump(extra) end
    end

    test "a record missing one field is not the record it claims to be" do
      checkpoint = checkpoint()
      missing = Map.delete(checkpoint, :usage)

      assert Checkpoint.validate(missing) == {:error, {:shape, Checkpoint}}
    end

    test "a nested content part with an extra field is refused" do
      image = %Content.Image{source: {:url, "https://example.test/a.png"}}
      patched = Map.put(image, :alpha, 1)

      messages = [%Message{role: :user, content: [patched]}]
      record = checkpoint(messages: messages)

      assert Checkpoint.validate(record) == {:error, {:shape, Checkpoint}}
    end

    test "a nested content part missing a field is refused" do
      text = %Content.Text{text: "hello"}
      patched = Map.delete(text, :text)

      messages = [%Message{role: :user, content: [patched]}]
      record = checkpoint(messages: messages)

      assert Checkpoint.validate(record) == {:error, {:shape, Checkpoint}}
    end

    test "the field set is matched, not the field order or the keys' naming" do
      # A struct whose keys happen to be the same count but a different set must
      # still be refused: this is what separates a field-set check from a
      # `map_size/1` shortcut.
      text = %Content.Text{text: "hello"}
      renamed = text |> Map.delete(:text) |> Map.put(:value, "hello")

      messages = [%Message{role: :user, content: [renamed]}]
      record = checkpoint(messages: messages)

      assert Checkpoint.validate(record) == {:error, {:shape, Checkpoint}}
    end
  end

  test "a top-level fake struct is not a record" do
    fake_pending = %{__struct__: Pending}
    fake_checkpoint = %{__struct__: Checkpoint, version: 1}

    assert Checkpoint.load(envelope(type: :pending, payload: fake_pending)) == {:error, :invalid}

    assert Checkpoint.load(envelope(type: :checkpoint, payload: fake_checkpoint)) ==
             {:error, :invalid}
  end

  test "a non-portable payload is invalid" do
    # `[:safe]` refuses new atoms, not a fun or pid whose atoms already exist.
    for unsafe <- [fn -> :ok end, self(), %{__struct__: "not_a_module", hook: fn -> :ok end}] do
      pending = unsafe_pending(unsafe)

      assert Checkpoint.load(envelope(type: :pending, payload: pending)) == {:error, :invalid}
    end
  end

  test "a port payload is invalid" do
    assert executable = System.find_executable("cat")
    port = Port.open({:spawn_executable, executable}, [])

    try do
      pending = unsafe_pending(port)

      assert Checkpoint.load(envelope(type: :pending, payload: pending)) == {:error, :invalid}
    after
      Port.close(port)
    end
  end

  test "the Pending struct fields and defaults are unchanged" do
    assert fields(%Pending{}) == [
             :approval,
             :input,
             :kind,
             :last_usage,
             :remaining,
             :request,
             :results,
             :run_id,
             :steps,
             :tool_calls,
             :transcript,
             :usage
           ]

    assert %Pending{
             kind: nil,
             request: nil,
             approval: nil,
             input: nil,
             run_id: nil,
             transcript: [],
             results: [],
             remaining: [],
             steps: 0,
             tool_calls: 0,
             usage: nil,
             last_usage: nil
           } = %Pending{}
  end

  test "the Checkpoint struct has exactly the eight public fields" do
    assert fields(%Checkpoint{}) == [
             :last_usage,
             :request,
             :run_id,
             :steps,
             :tool_calls,
             :transcript,
             :usage,
             :version
           ]
  end

  defp approval_pending do
    call = %ToolCall{id: "call_2", name: "gated", arguments: %{"text" => "two"}}

    %Pending{
      kind: :approval,
      request: request(),
      approval: %Approval.Request{
        id: "approval_1",
        module: AgentCall.TestTools.Gated,
        tool: "gated",
        args: %{"text" => "two"},
        reason: "needs a human",
        context: %{ticket: "T-1", labels: ["review", "ops"]},
        inserted_at: @inserted_at
      },
      transcript: [
        %Message{role: :user, content: [%Content.Text{text: "ping"}]},
        %Message{role: :assistant, content: [call]}
      ],
      results: [
        %ToolResult{call_id: "call_1", name: "count", content: "one"},
        nil
      ],
      remaining: [call],
      steps: 1,
      tool_calls: 1,
      usage: %Usage{input_tokens: 20, output_tokens: 4, total_tokens: 24},
      last_usage: %Usage{input_tokens: 10, output_tokens: 2, total_tokens: 12},
      run_id: "run_pending"
    }
  end

  defp input_pending do
    %Pending{
      kind: :input,
      request: request(),
      input: %Input{
        source: :policy,
        target: :turn,
        prompt: %{question: "Which region?", options: ["eu", "us"]},
        inserted_at: @inserted_at
      },
      transcript: [%Message{role: :user, content: [%Content.Text{text: "ping"}]}],
      steps: 2,
      tool_calls: 0,
      run_id: "run_input"
    }
  end

  defp checkpoint(opts \\ []) do
    call = %ToolCall{id: "call_3", name: "echo", arguments: %{"text" => "three"}}

    %Checkpoint{
      version: 1,
      run_id: "run_checkpoint",
      request: request(),
      transcript:
        Keyword.get(opts, :messages, [
          %Message{role: :user, content: [%Content.Text{text: "ping"}]},
          %Message{role: :assistant, content: [call]},
          %Message{
            role: :user,
            content: [%ToolResult{call_id: "call_3", name: "echo", content: "three"}]
          }
        ]),
      steps: 2,
      tool_calls: 3,
      usage: %Usage{input_tokens: 20, output_tokens: 4, total_tokens: 24},
      last_usage: %Usage{input_tokens: 10, output_tokens: 2, total_tokens: 12}
    }
  end

  defp result do
    call = %ToolCall{id: "call_4", name: "echo", arguments: %{"text" => "four"}}

    %Result{
      run_id: "run_result",
      response: %Response{
        id: "resp_1",
        model: "test",
        content: [%Content.Text{text: "done"}],
        stop_reason: :end_turn,
        usage: %Usage{input_tokens: 10, output_tokens: 2, total_tokens: 12},
        raw: %{"id" => "resp_1"}
      },
      transcript: [
        %Message{role: :user, content: [%Content.Text{text: "ping"}]},
        %Message{role: :assistant, content: [call]},
        %Message{
          role: :user,
          content: [%ToolResult{call_id: "call_4", name: "echo", content: "four"}]
        },
        %Message{role: :assistant, content: [%Content.Text{text: "done"}]}
      ],
      usage: %Usage{input_tokens: 20, output_tokens: 4, total_tokens: 24},
      steps: 2,
      tool_calls: 1,
      stop_reason: :end_turn,
      halt_reason: nil,
      truncated?: false
    }
  end

  defp checkpoint_with_image do
    image = %Content.Image{source: {:base64, Base.encode64(:binary.copy(<<7>>, 1_000))}}
    messages = [%Message{role: :user, content: [%Content.Text{text: "look"}, image]}]

    %Checkpoint{
      version: 1,
      run_id: "run_image",
      request: request(messages: messages),
      transcript: messages,
      steps: 1,
      tool_calls: 0
    }
  end

  defp envelope_for(type, payload) do
    payload =
      if type == :checkpoint, do: %{payload | version: Checkpoint.version()}, else: payload

    %{version: Checkpoint.version(), type: type, payload: payload}
  end

  defp request(opts \\ []) do
    %Request{
      model: "test",
      system: "be concise",
      messages:
        Keyword.get(opts, :messages, [
          %Message{role: :user, content: [%Content.Text{text: "ping"}]}
        ]),
      tools: [AgentCall.TestTools.Echo],
      params: Keyword.get(opts, :params, %{})
    }
  end

  defp unsafe_pending(value) do
    %Pending{
      kind: :approval,
      request: request(params: %{hook: value}),
      run_id: "run_unsafe"
    }
  end

  defp envelope(fields) do
    :erlang.term_to_binary(Map.merge(%{version: 1}, Map.new(fields)))
  end

  defp fields(struct) do
    struct |> Map.from_struct() |> Map.keys() |> Enum.sort()
  end
end
