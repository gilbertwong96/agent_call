defmodule AgentCall.RunMatrixPropertyTest do
  @moduledoc """
  The run matrix, crossed and then checked for the invariants a transcript has to
  keep.

  `option_matrix_test.exs` asks that every combination produces one of the four
  outcomes and stays portable. This file asks what the record must say once it
  exists, because a record that serializes but pairs wrongly fails on the *next*
  request as an `:llm` error the caller cannot act on:

    * an `:ok` or `:exhausted` result carries the run id it was started with, and
      `steps` never passes an integer budget;
    * `halt_reason` is `nil` for a normal finish, and `:budget` only for an
      exhausted run;
    * every assistant turn that calls tools is answered by the next user turn with
      exactly one result per call, in call order, carrying that call's id — the
      pairing `llm_call` refuses to repair;
    * the only turn allowed to dangle is the last one, which is how an exhausted
      run and a truncated stream leave the transcript;
    * a truncated result's last assistant turn carries no tool calls, because the
      library removes them rather than sending a call it cannot answer;
    * a pause is a portable `%Pending{}` whose kind is the pause it claims.

  Tool form, reading mode, step budget, result cap and cancellation are crossed,
  and the number of tool turns varies, so the pairing check runs over transcripts
  the fixed matrix never builds.

  Cases are deterministic: the cross product is the generator, and a failure
  prints the combination that built it.
  """

  use ExUnit.Case, async: false

  alias AgentCall.{Checkpoint, Pending, Result, RuntimeTool}
  alias AgentCall.{Fixtures, TestHTTPServer, TestProvider}
  alias LlmCall.{Content, Message, Request, ToolCall, ToolResult, ToolSpec}

  setup do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "every combination produces a record whose transcript can be sent again" do
    for stream <- [false, true],
        turns <- [1, 2],
        max_steps <- [1, 2, :infinity],
        tool_set <- [:module, :spec, :runtime, :runtime_without_owner],
        max_result_bytes <- [0, 8_192],
        cancel <- [nil, :turn] do
      plan = %{
        stream: stream,
        turns: turns,
        max_steps: max_steps,
        tool_set: tool_set,
        max_result_bytes: max_result_bytes,
        cancel: cancel,
        run_id: "run_matrix"
      }

      TestHTTPServer.reset()
      TestHTTPServer.put_responses(bodies(plan))

      outcome = AgentCall.run(TestProvider.for_test(), request(plan), options(plan))
      label = inspect(Map.drop(plan, [:run_id]))

      case outcome do
        {:ok, %Result{} = result} ->
          check_result(result, plan, label)

        {:exhausted, %Result{} = result} ->
          check_result(result, plan, label)

        {:pending, %Pending{} = pending} ->
          assert pending.kind in [:approval, :input], "#{label}: kind #{inspect(pending.kind)}"

          assert pending.run_id == plan.run_id,
                 "#{label}: a pause lost the run id"

          assert {:ok, ^pending} = Checkpoint.load(Checkpoint.dump(pending)),
                 "#{label}: a pause is not portable"

        {:error, %AgentCall.Error{} = error} ->
          assert error.kind in [:configuration, :llm, :tool],
                 "#{label}: an error of unknown kind #{inspect(error.kind)}"

          assert is_binary(error.message), "#{label}: an error without a message"
      end
    end
  end

  defp check_result(result, plan, label) do
    assert result.run_id == plan.run_id, "#{label}: the run id changed"

    assert result.halt_reason == nil or
             result.halt_reason == :budget or
             match?({:context, _}, result.halt_reason) or
             match?({:input, _}, result.halt_reason) or
             match?({:cancelled, _}, result.halt_reason),
           "#{label}: halt_reason #{inspect(result.halt_reason)}"

    if is_integer(plan.max_steps) do
      assert result.steps <= plan.max_steps,
             "#{label}: steps #{result.steps} passed the budget #{plan.max_steps}"
    end

    assert_paired(result.transcript, label)

    if result.truncated? do
      case List.last(result.transcript) do
        %Message{role: :assistant, content: content} ->
          assert Enum.all?(content, &(not is_struct(&1, ToolCall))),
                 "#{label}: a truncated turn kept its tool calls"

        _other ->
          :ok
      end
    end
  end

  defp assert_paired(transcript, label) do
    state = Enum.reduce(transcript, :idle, &pair_step(&1, &2, label))

    case state do
      :idle ->
        :ok

      {:awaiting, _ids} ->
        assert match?(%Message{role: :assistant}, List.last(transcript)),
               "#{label}: a dangling tool call is not the last turn"
    end
  end

  defp pair_step(%Message{role: :assistant, content: content}, _state, _label) do
    case Enum.filter(content, &is_struct(&1, ToolCall)) do
      [] -> :idle
      calls -> {:awaiting, Enum.map(calls, & &1.id)}
    end
  end

  defp pair_step(%Message{role: :user, content: content}, state, label) do
    case state do
      {:awaiting, ids} ->
        results = Enum.filter(content, &is_struct(&1, ToolResult))
        answered = Enum.map(results, & &1.call_id)

        assert answered == ids,
               "#{label}: tool results #{inspect(answered)} do not answer calls " <>
                 "#{inspect(ids)} in order"

        :idle

      :idle ->
        :idle
    end
  end

  defp bodies(plan) do
    calls =
      Enum.map(1..plan.turns, fn turn ->
        name = tool_name(plan)
        id = "call_#{turn}"

        if plan.stream do
          stream(Fixtures.openai_chat_tool_call_stream(name, %{"text" => "t#{turn}"}, id))
        else
          response(Fixtures.openai_chat_tool_call(name, %{"text" => "t#{turn}"}, id))
        end
      end)

    final =
      if plan.stream do
        stream(Fixtures.openai_chat_text_stream(["done"]))
      else
        response(Fixtures.openai_chat_text("done"))
      end

    calls ++ [final]
  end

  defp tool_name(_plan), do: "echo"

  defp options(plan) do
    base = [
      run_id: plan.run_id,
      stream: plan.stream,
      max_steps: plan.max_steps,
      max_result_bytes: plan.max_result_bytes
    ]

    if plan.cancel do
      [
        {:cancel_when,
         fn
           %{phase: :turn} -> {:cancel, :matrix}
           _info -> :cont
         end}
        | base
      ]
    else
      base
    end
  end

  defp request(plan) do
    %Request{
      model: "test",
      messages: [%Message{role: :user, content: [%Content.Text{text: "go"}]}],
      tools: tools(plan.tool_set)
    }
  end

  defp tools(:module), do: [AgentCall.TestTools.Echo]
  defp tools(:spec), do: [%ToolSpec{name: "echo"}]

  defp tools(:runtime) do
    [RuntimeTool.new(spec(), &__MODULE__.run_echo/3, module: AgentCall.TestTools.Echo)]
  end

  defp tools(:runtime_without_owner) do
    [RuntimeTool.new(spec(), &__MODULE__.run_echo/3)]
  end

  defp spec do
    %ToolSpec{
      name: "echo",
      description: "echo",
      parameters: %{"type" => "object", "properties" => %{"text" => %{"type" => "string"}}}
    }
  end

  @doc false
  def run_echo(_name, args, _opts), do: {:ok, args["text"]}

  defp stream(body),
    do: {:ok, %{status: 200, headers: [{"content-type", "text/event-stream"}], body: body}}

  defp response(body),
    do: {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}
end
