defmodule AgentCall.ResumeIntegrityTest do
  use ExUnit.Case, async: true

  alias AgentCall.{Checkpoint, Error, Pending}
  alias LlmCall.{Content, Message, Request, Usage}
  alias ToolCall.Approval

  defp message(text), do: %Message{role: :user, content: [%Content.Text{text: text}]}

  defp request(tools \\ []),
    do: %Request{model: "test", messages: [message("hi")], tools: tools}

  defp call(id, name, arguments), do: %LlmCall.ToolCall{id: id, name: name, arguments: arguments}

  defp tool_spec(name \\ "echo"),
    do: %LlmCall.ToolSpec{name: name, description: "x", parameters: %{}}

  defp result(call, content) do
    %LlmCall.ToolResult{call_id: call.id, name: call.name, content: content, is_error: false}
  end

  defp assistant(calls), do: %Message{role: :assistant, content: calls}

  defp approval(call) do
    %Approval.Request{
      id: "approval_1",
      module: AgentCall.TestTools.Echo,
      tool: call.name,
      args: call.arguments,
      inserted_at: DateTime.utc_now()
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

  defp tool_input(source, overrides \\ []) do
    call = call("call_1", "echo", %{"text" => "hi"})

    input = %AgentCall.Input{
      source: source,
      target: {:tool, call},
      call: call,
      spec: nil,
      prompt: nil,
      inserted_at: DateTime.utc_now()
    }

    Map.merge(
      %Pending{
        kind: :input,
        request: request([AgentCall.TestTools.Echo]),
        input: input,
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

  defp turn_input(overrides) do
    input = %AgentCall.Input{
      source: :policy,
      target: :turn,
      call: nil,
      spec: nil,
      prompt: %{},
      inserted_at: DateTime.utc_now()
    }

    Map.merge(
      %Pending{
        kind: :input,
        request: request(),
        input: input,
        transcript: [message("hi")],
        results: [],
        remaining: [],
        steps: 1,
        tool_calls: 0,
        usage: nil,
        last_usage: nil,
        run_id: "run-1"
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

  test "run rejects an improper tools list instead of crashing" do
    request = %Request{
      model: "test",
      messages: [message("hi")],
      tools: [AgentCall.TestTools.Echo | :tail]
    }

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.run(%LlmCall.Client{}, request, [])
  end

  test "run rejects an improper messages list instead of crashing" do
    request = %Request{
      model: "test",
      messages: [message("hi") | :tail],
      tools: []
    }

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.run(%LlmCall.Client{}, request, [])
  end

  test "run rejects a fake nested Message instead of misreporting a provider error" do
    request = %Request{model: "test", messages: [%{__struct__: Message}], tools: []}

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.run(%LlmCall.Client{}, request, [])
  end

  test "turn-input resume checks the budget before formatting the answer" do
    parent = self()
    pending = turn_input(steps: 1)

    assert {:exhausted, %AgentCall.Result{halt_reason: :budget} = result} =
             AgentCall.resume(%LlmCall.Client{}, pending,
               input: {:answer, "x"},
               max_steps: 1,
               format_result: fn _ ->
                 send(parent, :formatted)
                 "x"
               end
             )

    refute_received :formatted
    assert result.transcript == pending.transcript
  end

  test "Checkpoint.load rejects a ToolResult with non-text content" do
    bad_result = %LlmCall.ToolResult{
      call_id: "call_1",
      name: "echo",
      content: :bad,
      is_error: false
    }

    pending = pending(results: [bad_result], remaining: [])

    envelope =
      :erlang.term_to_binary(%{version: 1, type: :pending, payload: pending})

    assert {:error, :invalid} = Checkpoint.load(envelope)
  end

  test "Checkpoint round-trips a Gemini-style ToolResult with a nil call_id" do
    gemini_result = %LlmCall.ToolResult{
      call_id: nil,
      name: "echo",
      content: "one",
      is_error: false
    }

    checkpoint =
      checkpoint(
        transcript: [
          message("hi"),
          %Message{role: :user, content: [gemini_result]}
        ]
      )

    assert {:ok, ^checkpoint} = Checkpoint.load(Checkpoint.dump(checkpoint))
  end

  test "Checkpoint round-trips an OpenAI-style ToolResult with a nil name" do
    openai_result = %LlmCall.ToolResult{
      call_id: "call_1",
      name: nil,
      content: "one",
      is_error: false
    }

    checkpoint =
      checkpoint(
        transcript: [
          message("hi"),
          %Message{role: :user, content: [openai_result]}
        ]
      )

    assert {:ok, ^checkpoint} = Checkpoint.load(Checkpoint.dump(checkpoint))
  end

  test "resume accepts a ToolResult whose name is absent when call_id matches" do
    call1 = call("call_1", "echo", %{"text" => "one"})
    call2 = call("call_2", "echo", %{"text" => "two"})

    openai_result = %LlmCall.ToolResult{
      call_id: "call_1",
      name: nil,
      content: "one",
      is_error: false
    }

    pending = %{
      pending(request: request([AgentCall.TestTools.Echo]))
      | approval: approval(call2),
        transcript: [assistant([call1, call2])],
        results: [openai_result, nil],
        remaining: [call2],
        tool_calls: 1
    }

    assert {:exhausted, %AgentCall.Result{halt_reason: {:context, :after_slot}}} =
             AgentCall.resume(%LlmCall.Client{}, pending,
               approval: :granted,
               context: fn _messages, _info -> {:stop, :after_slot} end
             )
  end

  test "run accepts a request containing a nullable ToolResult" do
    openai_result = %LlmCall.ToolResult{
      call_id: "call_1",
      name: nil,
      content: "one",
      is_error: false
    }

    request = %Request{
      model: "test",
      messages: [%Message{role: :user, content: [openai_result]}],
      tools: []
    }

    assert {:exhausted, %AgentCall.Result{halt_reason: {:context, :request_ok}}} =
             AgentCall.run(%LlmCall.Client{}, request,
               context: fn _messages, _info -> {:stop, :request_ok} end
             )
  end

  test "run accepts a live request with an opaque provider option" do
    request = %Request{
      model: "test",
      messages: [],
      tools: [],
      provider_options: %{custom: fn -> :ok end}
    }

    assert {:exhausted, %AgentCall.Result{halt_reason: {:context, :live_request}}} =
             AgentCall.run(%LlmCall.Client{}, request,
               context: fn _messages, _info -> {:stop, :live_request} end
             )
  end

  test "run rejects a non-Message transcript entry" do
    request = %Request{model: "test", messages: [:not_a_message], tools: []}

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.run(%LlmCall.Client{}, request,
               context: fn _messages, _info -> {:stop, :accepted} end
             )
  end

  test "run rejects a Message with non-list content" do
    request = %Request{
      model: "test",
      messages: [%Message{role: :user, content: :bad}],
      tools: []
    }

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.run(%LlmCall.Client{}, request,
               context: fn _messages, _info -> {:stop, :accepted} end
             )
  end

  test "resume rejects a Pending transcript with a non-Message entry" do
    call = call("call_1", "echo", %{"text" => "hi"})

    pending = pending(transcript: [nil, assistant([call])])

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.resume(%LlmCall.Client{}, pending, approval: :granted)
  end

  test "resume rejects a Pending transcript Message with non-list content" do
    call = call("call_1", "echo", %{"text" => "hi"})

    pending =
      pending(
        transcript: [
          %Message{role: :user, content: :bad},
          assistant([call])
        ]
      )

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.resume(%LlmCall.Client{}, pending, approval: :granted)
  end

  test "Checkpoint.load rejects a Message with non-list content" do
    checkpoint =
      checkpoint(transcript: [%Message{role: :user, content: :bad}])

    envelope =
      :erlang.term_to_binary(%{version: 1, type: :checkpoint, payload: checkpoint})

    assert {:error, :invalid} = Checkpoint.load(envelope)
  end

  test "Checkpoint.load rejects Content.Text with non-string text" do
    checkpoint =
      checkpoint(
        transcript: [
          %Message{role: :user, content: [%Content.Text{text: :bad}]}
        ]
      )

    envelope =
      :erlang.term_to_binary(%{version: 1, type: :checkpoint, payload: checkpoint})

    assert {:error, :invalid} = Checkpoint.load(envelope)
  end

  test "run rejects Content.Text with non-string text" do
    request = %Request{
      model: "test",
      messages: [%Message{role: :user, content: [%Content.Text{text: :bad}]}],
      tools: []
    }

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.run(%LlmCall.Client{}, request,
               context: fn _messages, _info -> {:stop, :accepted} end
             )
  end

  test "Checkpoint.load rejects invalid Request.model and Request.provider_options" do
    base = request()

    bad_requests = [
      %{base | model: :bad},
      %{base | provider_options: :bad}
    ]

    for request <- bad_requests do
      checkpoint = checkpoint(request: request)

      envelope =
        :erlang.term_to_binary(%{version: 1, type: :checkpoint, payload: checkpoint})

      assert {:error, :invalid} = Checkpoint.load(envelope)
    end
  end

  test "run rejects invalid Request.model and Request.provider_options" do
    base = request()

    bad_requests = [
      %{base | model: :bad},
      %{base | provider_options: :bad}
    ]

    for request <- bad_requests do
      assert {:error, %Error{kind: :configuration}} =
               AgentCall.run(%LlmCall.Client{}, request,
                 context: fn _messages, _info -> {:stop, :accepted} end
               )
    end
  end

  test "Checkpoint.load rejects Approval.Request with nil tool/args" do
    call = call("call_1", nil, nil)

    approval = %Approval.Request{
      id: "approval_1",
      module: AgentCall.TestTools.Echo,
      tool: nil,
      args: nil,
      inserted_at: DateTime.utc_now()
    }

    pending =
      pending(
        approval: approval,
        transcript: [assistant([call])],
        results: [nil],
        remaining: [call]
      )

    envelope =
      :erlang.term_to_binary(%{version: 1, type: :pending, payload: pending})

    assert {:error, :invalid} = Checkpoint.load(envelope)
  end

  test "resume rejects Approval.Request with nil tool/args" do
    call = call("call_1", nil, nil)

    approval = %Approval.Request{
      id: "approval_1",
      module: AgentCall.TestTools.Echo,
      tool: nil,
      args: nil,
      inserted_at: DateTime.utc_now()
    }

    pending =
      pending(
        approval: approval,
        transcript: [assistant([call])],
        results: [nil],
        remaining: [call]
      )

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.resume(%LlmCall.Client{}, pending,
               approval: :granted,
               context: fn _messages, _info -> {:stop, :accepted} end
             )
  end

  test "Checkpoint.load rejects invalid Approval.Request id/module/inserted_at" do
    bad_approvals = [
      %{approval(call("call_1", "echo", %{"text" => "hi"})) | id: :bad},
      %{approval(call("call_1", "echo", %{"text" => "hi"})) | module: "bad"},
      %{approval(call("call_1", "echo", %{"text" => "hi"})) | inserted_at: :bad}
    ]

    for approval <- bad_approvals do
      pending = pending(approval: approval)

      envelope =
        :erlang.term_to_binary(%{version: 1, type: :pending, payload: pending})

      assert {:error, :invalid} = Checkpoint.load(envelope)
    end
  end

  test "resume rejects invalid Approval.Request id/module/inserted_at" do
    bad_approvals = [
      %{approval(call("call_1", "echo", %{"text" => "hi"})) | id: :bad},
      %{approval(call("call_1", "echo", %{"text" => "hi"})) | module: "bad"},
      %{approval(call("call_1", "echo", %{"text" => "hi"})) | inserted_at: :bad}
    ]

    for approval <- bad_approvals do
      pending = pending(approval: approval)

      assert {:error, %Error{kind: :configuration}} =
               AgentCall.resume(%LlmCall.Client{}, pending,
                 approval: :granted,
                 context: fn _messages, _info -> {:stop, :accepted} end
               )
    end
  end

  test "resume rejects a tool input spec that names another call" do
    pending = tool_input(:model)

    pending = %{
      pending
      | input: %{
          pending.input
          | spec: tool_spec("other")
        }
    }

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.resume(%LlmCall.Client{}, pending,
               input: {:answer, "x"},
               context: fn _messages, _info -> {:stop, :accepted} end
             )
  end

  test "resume rejects a tool input with invalid spec or inserted_at" do
    base = tool_input(:model)

    bad_pending = [
      %{base | input: %{base.input | spec: :bad}},
      %{base | input: %{base.input | spec: tool_spec(), inserted_at: :bad}}
    ]

    for pending <- bad_pending do
      assert {:error, %Error{kind: :configuration}} =
               AgentCall.resume(%LlmCall.Client{}, pending,
                 input: {:answer, "x"},
                 context: fn _messages, _info -> {:stop, :accepted} end
               )
    end
  end

  test "resume rejects a turn input with invalid inserted_at" do
    pending = turn_input([])
    pending = %{pending | input: %{pending.input | inserted_at: :bad}}

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.resume(%LlmCall.Client{}, pending,
               input: {:answer, "x"},
               context: fn _messages, _info -> {:stop, :accepted} end
             )
  end

  test "resume accepts a tool input with a valid spec and inserted_at" do
    pending = tool_input(:model)

    pending = %{
      pending
      | input: %{
          pending.input
          | spec: tool_spec()
        }
    }

    assert {:exhausted, %AgentCall.Result{halt_reason: {:context, :accepted}}} =
             AgentCall.resume(%LlmCall.Client{}, pending,
               input: {:answer, "x"},
               context: fn _messages, _info -> {:stop, :accepted} end
             )
  end

  test "Checkpoint.load rejects Request.stream with a non-boolean value" do
    request = %{request() | stream: :bad}
    checkpoint = checkpoint(request: request)

    envelope =
      :erlang.term_to_binary(%{version: 1, type: :checkpoint, payload: checkpoint})

    assert {:error, :invalid} = Checkpoint.load(envelope)
  end

  test "run rejects Request.stream with a non-boolean value" do
    request = %{request() | stream: :bad}

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.run(%LlmCall.Client{}, request,
               context: fn _messages, _info -> {:stop, :accepted} end
             )
  end

  test "resume rejects a tool input with an invalid source" do
    pending = tool_input(:bad)

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.resume(%LlmCall.Client{}, pending,
               input: {:answer, "x"},
               context: fn _messages, _info -> {:stop, :accepted} end
             )
  end

  test "resume accepts a tool input source :model" do
    pending = tool_input(:model)
    pending = %{pending | input: %{pending.input | spec: tool_spec()}}

    assert {:exhausted, %AgentCall.Result{halt_reason: {:context, :accepted}}} =
             AgentCall.resume(%LlmCall.Client{}, pending,
               input: {:answer, "x"},
               context: fn _messages, _info -> {:stop, :accepted} end
             )
  end

  test "resume rejects a model input without spec" do
    pending = tool_input(:model)

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.resume(%LlmCall.Client{}, pending,
               input: {:answer, "x"},
               context: fn _messages, _info -> {:stop, :accepted} end
             )
  end

  test "resume rejects a model input with a prompt payload" do
    pending = tool_input(:model)

    pending = %{
      pending
      | input: %{pending.input | spec: tool_spec(), prompt: %{question: "why?"}}
    }

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.resume(%LlmCall.Client{}, pending,
               input: {:answer, "x"},
               context: fn _messages, _info -> {:stop, :accepted} end
             )
  end

  test "resume accepts a policy input with nil spec and prompt" do
    pending = tool_input(:policy)

    assert {:exhausted, %AgentCall.Result{halt_reason: {:context, :accepted}}} =
             AgentCall.resume(%LlmCall.Client{}, pending,
               input: {:answer, "x"},
               context: fn _messages, _info -> {:stop, :accepted} end
             )
  end

  test "Checkpoint.load rejects invalid Request output, modalities, reasoning and params" do
    base = request()

    bad_requests = [
      %{base | output: :bad},
      %{base | output: {:json_schema, "x", %{}, :bad}},
      %{base | modalities: [:text, :bad]},
      %{base | reasoning: %LlmCall.Reasoning{effort: :bad}},
      %{base | reasoning: %LlmCall.Reasoning{budget_tokens: 0}},
      %{base | params: %{temperature: :bad}},
      %{base | params: %{stop: [:bad]}}
    ]

    for request <- bad_requests do
      checkpoint = checkpoint(request: request)

      envelope =
        :erlang.term_to_binary(%{version: 1, type: :checkpoint, payload: checkpoint})

      assert {:error, :invalid} = Checkpoint.load(envelope)
    end
  end

  test "Checkpoint.load rejects invalid ToolSpec kind, name, description and strict" do
    base = request()

    bad_requests = [
      %{base | tools: [%LlmCall.ToolSpec{name: :bad}]},
      %{base | tools: [%LlmCall.ToolSpec{name: "x", kind: :bad}]},
      %{base | tools: [%LlmCall.ToolSpec{name: "x", description: :bad}]},
      %{base | tools: [%LlmCall.ToolSpec{name: "x", strict: :bad}]}
    ]

    for request <- bad_requests do
      checkpoint = checkpoint(request: request)

      envelope =
        :erlang.term_to_binary(%{version: 1, type: :checkpoint, payload: checkpoint})

      assert {:error, :invalid} = Checkpoint.load(envelope)
    end
  end

  test "run rejects invalid Request output, modalities, reasoning, params and ToolSpec fields" do
    base = request()

    bad_requests = [
      %{base | output: :bad},
      %{base | modalities: [:text, :bad]},
      %{base | reasoning: %LlmCall.Reasoning{effort: :bad}},
      %{base | params: %{temperature: :bad}},
      %{base | tools: [%LlmCall.ToolSpec{name: "x", kind: :bad}]},
      %{base | tools: [%LlmCall.ToolSpec{name: "x", description: :bad}]},
      %{base | tools: [%LlmCall.ToolSpec{name: "x", strict: :bad}]}
    ]

    for request <- bad_requests do
      assert {:error, %Error{kind: :configuration}} =
               AgentCall.run(%LlmCall.Client{}, request,
                 context: fn _messages, _info -> {:stop, :accepted} end
               )
    end
  end

  test "Checkpoint.load accepts valid Request output, modalities, reasoning, params and ToolSpec fields" do
    base = request()

    valid_requests = [
      %{base | output: :json_object},
      %{base | output: {:json_schema, "x", %{}, true}},
      %{base | modalities: [:text, :image]},
      %{base | reasoning: %LlmCall.Reasoning{effort: :low, budget_tokens: 100, summary: :auto}},
      %{base | params: %{temperature: 0.7, stop: ["x"], top_p: 1}},
      %{
        base
        | tools: [
            %LlmCall.ToolSpec{
              kind: :builtin,
              name: "x",
              description: "x",
              parameters: %{},
              strict: true
            }
          ]
      }
    ]

    for request <- valid_requests do
      checkpoint = checkpoint(request: request)

      envelope =
        :erlang.term_to_binary(%{version: 1, type: :checkpoint, payload: checkpoint})

      assert {:ok, ^checkpoint} = Checkpoint.load(envelope)
    end
  end

  test "Checkpoint.load rejects invalid Request.system, Request.tool_choice and ToolSpec.parameters" do
    bad_requests = [
      %{request() | system: :bad},
      %{request() | tool_choice: :bad},
      %{request() | tools: [%LlmCall.ToolSpec{name: "x", description: "x", parameters: :bad}]}
    ]

    for request <- bad_requests do
      checkpoint = checkpoint(request: request)

      envelope =
        :erlang.term_to_binary(%{version: 1, type: :checkpoint, payload: checkpoint})

      assert {:error, :invalid} = Checkpoint.load(envelope)
    end
  end

  test "run rejects invalid Request.system, Request.tool_choice and ToolSpec.parameters" do
    bad_requests = [
      %{request() | system: :bad},
      %{request() | tool_choice: :bad},
      %{request() | tools: [%LlmCall.ToolSpec{name: "x", description: "x", parameters: :bad}]}
    ]

    for request <- bad_requests do
      assert {:error, %Error{kind: :configuration}} =
               AgentCall.run(%LlmCall.Client{}, request,
                 context: fn _messages, _info -> {:stop, :accepted} end
               )
    end
  end

  test "Checkpoint.load accepts valid Request.system, Request.tool_choice and ToolSpec.parameters" do
    valid_requests = [
      %{request() | system: "system"},
      %{request() | system: [%Content.Text{text: "system"}]},
      %{request() | tool_choice: {:tool, "x"}},
      %{request() | tool_choice: {:allowed, ["x", "y"]}},
      %{request() | tools: [%LlmCall.ToolSpec{name: "x", description: "x", parameters: %{}}]}
    ]

    for request <- valid_requests do
      checkpoint = checkpoint(request: request)

      envelope =
        :erlang.term_to_binary(%{version: 1, type: :checkpoint, payload: checkpoint})

      assert {:ok, ^checkpoint} = Checkpoint.load(envelope)
    end
  end

  test "Checkpoint.load rejects invalid Image/File/Video fields" do
    bad_parts = [
      %Content.Image{source: :bad},
      %Content.Image{source: "https://example.test/image.png", media_type: :bad},
      %Content.File{source: "https://example.test/file.pdf", filename: :bad},
      %Content.File{source: :bad},
      %Content.Video{source: :bad},
      %Content.Video{source: "https://example.test/video.mp4", media_type: :bad}
    ]

    for part <- bad_parts do
      checkpoint =
        checkpoint(transcript: [%Message{role: :user, content: [part]}])

      envelope =
        :erlang.term_to_binary(%{version: 1, type: :checkpoint, payload: checkpoint})

      assert {:error, :invalid} = Checkpoint.load(envelope)
    end
  end

  test "Checkpoint.load accepts valid Image/File/Video/Raw/Thinking parts" do
    valid_parts = [
      %Content.Image{source: {:url, "https://example.test/image.png"}, media_type: "image/png"},
      %Content.File{
        source: "https://example.test/file.pdf",
        media_type: "application/pdf",
        filename: "file.pdf"
      },
      %Content.Video{source: {:uri, "s3://example.test/video.mp4"}},
      %Content.Raw{type: "provider_block", data: %{"type" => "provider_block"}},
      %Content.Thinking{text: "think", signature: "sig"}
    ]

    for part <- valid_parts do
      checkpoint =
        checkpoint(transcript: [%Message{role: :user, content: [part]}])

      envelope =
        :erlang.term_to_binary(%{version: 1, type: :checkpoint, payload: checkpoint})

      assert {:ok, ^checkpoint} = Checkpoint.load(envelope)
    end
  end

  test "Checkpoint.load rejects invalid Raw fields" do
    bad_parts = [
      %Content.Raw{data: :bad},
      %Content.Raw{type: :bad, data: %{}},
      %Content.Raw{data: %{fun: fn -> :ok end}}
    ]

    for part <- bad_parts do
      checkpoint =
        checkpoint(transcript: [%Message{role: :user, content: [part]}])

      envelope =
        :erlang.term_to_binary(%{version: 1, type: :checkpoint, payload: checkpoint})

      assert {:error, :invalid} = Checkpoint.load(envelope)
    end
  end

  test "Checkpoint.load rejects invalid Thinking fields" do
    bad_parts = [
      %Content.Thinking{text: :bad},
      %Content.Thinking{text: "think", signature: :bad}
    ]

    for part <- bad_parts do
      checkpoint =
        checkpoint(transcript: [%Message{role: :user, content: [part]}])

      envelope =
        :erlang.term_to_binary(%{version: 1, type: :checkpoint, payload: checkpoint})

      assert {:error, :invalid} = Checkpoint.load(envelope)
    end
  end

  test "run rejects an Image with a non-source value" do
    request = %Request{
      model: "test",
      messages: [
        %Message{role: :user, content: [%Content.Image{source: :bad}]}
      ],
      tools: []
    }

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.run(%LlmCall.Client{}, request,
               context: fn _messages, _info -> {:stop, :accepted} end
             )
  end

  test "Checkpoint.load rejects ToolCall fields with invalid types" do
    bad_calls = [
      %LlmCall.ToolCall{id: :bad},
      %LlmCall.ToolCall{name: :bad},
      %LlmCall.ToolCall{arguments: :bad},
      %LlmCall.ToolCall{raw_arguments: :bad},
      %LlmCall.ToolCall{arguments_error: :bad},
      %LlmCall.ToolCall{index: -1}
    ]

    for call <- bad_calls do
      checkpoint =
        checkpoint(transcript: [%Message{role: :assistant, content: [call]}])

      envelope =
        :erlang.term_to_binary(%{version: 1, type: :checkpoint, payload: checkpoint})

      assert {:error, :invalid} = Checkpoint.load(envelope)
    end
  end

  test "Checkpoint.load rejects a ToolCall with a non-portable argument" do
    call = %LlmCall.ToolCall{
      id: "call_1",
      name: "echo",
      arguments: %{callback: fn -> :ok end}
    }

    checkpoint =
      checkpoint(transcript: [%Message{role: :assistant, content: [call]}])

    envelope =
      :erlang.term_to_binary(%{version: 1, type: :checkpoint, payload: checkpoint})

    assert {:error, :invalid} = Checkpoint.load(envelope)
  end

  test "run rejects a ToolCall with invalid fields" do
    request = %Request{
      model: "test",
      messages: [
        %Message{
          role: :assistant,
          content: [%LlmCall.ToolCall{id: :bad}]
        }
      ],
      tools: []
    }

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.run(%LlmCall.Client{}, request,
               context: fn _messages, _info -> {:stop, :accepted} end
             )
  end

  test "Checkpoint.load rejects a Message with an invalid role" do
    checkpoint =
      checkpoint(transcript: [%Message{role: :system, content: []}])

    envelope =
      :erlang.term_to_binary(%{version: 1, type: :checkpoint, payload: checkpoint})

    assert {:error, :invalid} = Checkpoint.load(envelope)
  end

  test "resume rejects a ToolResult with a non-boolean is_error" do
    call1 = call("call_1", "echo", %{"text" => "one"})
    call2 = call("call_2", "echo", %{"text" => "two"})

    bad_result = %LlmCall.ToolResult{
      call_id: call1.id,
      name: call1.name,
      content: "one",
      is_error: :bad
    }

    pending = %{
      pending(request: request([AgentCall.TestTools.Echo]))
      | approval: approval(call2),
        transcript: [assistant([call1, call2])],
        results: [bad_result, nil],
        remaining: [call2],
        tool_calls: 1
    }

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.resume(%LlmCall.Client{}, pending, approval: :granted)
  end
end
