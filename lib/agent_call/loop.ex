defmodule AgentCall.Loop do
  @moduledoc """
  The turn loop of design §10.

  The assistant turn carries the response content verbatim, including its tool
  calls; tool results go back in a user turn, which is `LlmCall`'s canonical
  form. The loop ends when the model asks for no more tools, pauses on a tool
  call that needs approval so `AgentCall.resume/3` can finish the turn, or stops
  at `max_steps:` before the next request or before a call at the budget runs.
  """

  alias AgentCall.{Dispatch, Error, Event, Options, Pending, Result, Usage}
  alias LlmCall.{Client, Message, Request, Response}

  @doc """
  Runs turns until the model asks for no more tools, a call needs approval, or
  the step budget is spent.
  """
  @spec run(Client.t(), Request.t(), Options.t(), %{String.t() => module() | nil}) ::
          AgentCall.outcome()
  def run(%Client{} = client, %Request{} = request, %Options{} = config, tools)
      when is_map(tools) do
    turn(%{
      client: client,
      request: request,
      config: config,
      tools: tools,
      messages: request.messages,
      step: 1,
      steps: 0,
      tool_calls: 0,
      usages: [],
      last_usage: nil
    })
  end

  @doc """
  Finishes the paused turn of `pending`, then continues the loop.

  The head of `pending.remaining` is announced and re-dispatched with
  `config.approval`; the rest of the turn runs under `tool_opts:` unchanged.
  The results of the whole turn go back to the model in one user turn, in call
  order, and step numbering continues at `pending.steps + 1`.
  """
  @spec resume(Client.t(), Pending.t(), Options.t(), %{String.t() => module() | nil}) ::
          AgentCall.outcome()
  def resume(%Client{} = client, %Pending{} = pending, %Options{} = config, tools)
      when is_map(tools) do
    state = %{
      client: client,
      request: pending.request,
      config: config,
      tools: tools,
      messages: pending.transcript,
      step: pending.steps,
      steps: pending.steps,
      tool_calls: pending.tool_calls,
      usages: [pending.usage],
      last_usage: pending.last_usage
    }

    resume_calls(state, pending.remaining, pending.results)
  end

  # The budget is checked before the request and again before dispatch: a turn
  # at `max_steps` still gets its answer, but its tool calls do not run.
  defp turn(%{step: step, config: %{max_steps: max_steps}} = state) when step > max_steps do
    finish(state, {:exhausted, budget_result(state, nil, state.messages)})
  end

  defp turn(state) do
    notify(state, %Event{type: :step_started, step: state.step, data: %{}})

    case complete(state.client, %{state.request | messages: state.messages}, state.config) do
      {:ok, %Response{} = response} ->
        notify(state, %Event{type: :step_finished, step: state.step, data: %{response: response}})

        assistant = %Message{role: :assistant, content: response.content}

        state = %{
          state
          | usages: [response.usage | state.usages],
            last_usage: response.usage,
            steps: state.steps + 1
        }

        case Response.tool_calls(response) do
          [] ->
            finish(state, {:ok, result(state, response, state.messages ++ [assistant])})

          calls ->
            dispatch(%{state | messages: state.messages ++ [assistant]}, response, calls)
        end

      {:error, %LlmCall.Error{} = error} ->
        finish(state, {:error, %Error{kind: :llm, message: error.message, cause: error}})
    end
  end

  # A turn at the budget still answers; the calls it asks for are what the
  # budget forbids.
  defp dispatch(state, response, calls) do
    if state.step == state.config.max_steps do
      finish(state, {:exhausted, budget_result(state, response, state.messages)})
    else
      run_calls(state, calls)
    end
  end

  defp run_calls(state, calls) do
    case Dispatch.run_serial(calls, state.tools, state.config, state.step) do
      {:ok, results} ->
        complete_turn(state, results, length(results))

      {:pending, approval, results, remaining} ->
        pause(state, approval, results, length(results), remaining)

      {:error, %Error{}} = error ->
        finish(state, error)
    end
  end

  # A resumed turn re-dispatches the paused call with the caller's decision and
  # then runs the rest of the turn. The results already produced before the
  # pause are kept in front, so the model receives one user turn in call order.
  defp resume_calls(state, calls, results_so_far) do
    case Dispatch.run_serial(
           calls,
           state.tools,
           state.config,
           state.step,
           state.config.approval
         ) do
      {:ok, results} ->
        complete_turn(state, results_so_far ++ results, length(results))

      {:pending, approval, results, remaining} ->
        pause(state, approval, results_so_far ++ results, length(results), remaining)

      {:error, %Error{}} = error ->
        finish(state, error)
    end
  end

  # `produced_count` is what this dispatch added: `state.tool_calls` may already
  # include the results a pause carried in, so counting `results` again would
  # double-count them.
  defp complete_turn(state, results, produced_count) do
    state = %{
      state
      | messages: state.messages ++ [%Message{role: :user, content: results}],
        step: state.step + 1,
        tool_calls: state.tool_calls + produced_count
    }

    turn(state)
  end

  defp pause(state, approval, results, produced_count, remaining) do
    pending = pending(state, approval, results, produced_count, remaining)

    notify(state, %Event{
      type: :approval_required,
      step: state.step,
      data: %{pending: pending}
    })

    finish(state, {:pending, pending})
  end

  # The pause hands the caller everything `resume/3` needs: the request for its
  # tools, the transcript and results so far, the calls still to dispatch, and
  # the counters so the resumed run reports totals once. `state.messages`
  # already includes the assistant turn of the paused step.
  defp pending(state, approval, results, produced_count, remaining) do
    %Pending{
      request: state.request,
      approval: approval,
      transcript: state.messages,
      results: results,
      remaining: remaining,
      steps: state.steps,
      tool_calls: state.tool_calls + produced_count,
      usage: Usage.sum(state.usages),
      last_usage: state.last_usage
    }
  end

  defp complete(client, request, config) do
    LlmCall.complete(client, request, call_options(config))
  end

  # `LlmCall.complete/3` accepts only these two options; the rest of `Options` is
  # the loop's own and would be rejected as a provider validation error.
  defp call_options(%Options{codec: codec, headers: headers}) do
    Enum.reject([codec: codec, headers: headers], fn {_key, value} -> is_nil(value) end)
  end

  defp result(state, response, transcript) do
    %Result{
      response: response,
      transcript: transcript,
      usage: Usage.sum(state.usages),
      steps: state.steps,
      tool_calls: state.tool_calls,
      stop_reason: stop_reason(response),
      halt_reason: nil
    }
  end

  defp budget_result(state, response, transcript) do
    %{result(state, response, transcript) | halt_reason: :budget}
  end

  # The four endings share one terminal event, built from the outcome the
  # caller receives. It is the last event of the run.
  defp finish(state, outcome) do
    notify(state, %Event{type: :finished, step: nil, data: finished_data(outcome, state)})
    outcome
  end

  defp finished_data({status, %Result{} = result}, _state) when status in [:ok, :exhausted] do
    %{
      status: status,
      stop_reason: result.stop_reason,
      steps: result.steps,
      tool_calls: result.tool_calls,
      halt_reason: result.halt_reason
    }
  end

  defp finished_data({:pending, %Pending{} = pending}, _state) do
    %{
      status: :pending,
      stop_reason: nil,
      steps: pending.steps,
      tool_calls: pending.tool_calls,
      halt_reason: nil
    }
  end

  defp finished_data({:error, %Error{} = error}, state) do
    %{
      status: :error,
      stop_reason: nil,
      steps: state.steps,
      tool_calls: state.tool_calls,
      halt_reason: nil,
      error: error
    }
  end

  defp notify(state, %Event{} = event), do: Event.notify(state.config.on_event, event)

  defp stop_reason(%Response{stop_reason: stop_reason}), do: stop_reason
  defp stop_reason(nil), do: nil
end
