defmodule AgentCall.Loop do
  @moduledoc """
  The turn loop of design §10.

  The assistant turn carries the response content verbatim, including its tool
  calls; tool results go back in a user turn, which is `LlmCall`'s canonical
  form. The loop ends when the model asks for no more tools, pauses on a tool
  call that needs approval, on a marked input tool, or on the caller's prompt
  policy so `AgentCall.resume/3` can finish the turn, stops at `max_steps:`
  before the next request or before a call at the budget runs, stops when the
  caller's context policy refuses the next request, or stops when the caller's
  cancellation policy asks it to at a safe boundary.

  A `cancel_when:` policy is checked before a model turn (after the budget and
  context policy, before `prompt:` and the request) and after an assistant
  response before any call of that turn is dispatched. A `:tools` cancel runs no
  call; a cancel set while calls are already running is seen at the next turn.

  A `prompt:` policy runs at two phase boundaries: before a model turn, and
  before each dispatched call, after the input-tool marker check and
  `:tool_call_started`. A tool-phase ask pauses the turn before
  `ToolCall.run/4`, so it wins over approval.
  """

  alias AgentCall.{
    Cancel,
    Context,
    Dispatch,
    Error,
    Event,
    Input,
    Options,
    Pending,
    Result,
    Usage
  }

  alias LlmCall.{Client, Content, Message, Request, Response}

  @doc """
  Runs turns until the model asks for no more tools, a call needs approval, or
  the step budget is spent.
  """
  @spec run(Client.t(), Request.t(), Options.t(), Dispatch.tools()) ::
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
      last_usage: nil,
      last_response: nil
    })
  end

  @doc """
  Finishes the paused turn of `pending`, then continues the loop.

  An approval pause re-dispatches the head of `pending.remaining` with
  `config.approval`; a tool-target input pause renders `config.input` as the
  head call's result without running it. The rest of the turn runs under
  `tool_opts:` unchanged. The results of the whole turn go back to the model in
  one user turn, in call order, and step numbering continues at
  `pending.steps + 1`.

  A turn-target input pause happened before the request: its answer becomes one
  user message and the same model turn continues at `pending.steps + 1`; a
  cancel ends the run with `{:exhausted, result}` and no request.
  """
  @spec resume(Client.t(), Pending.t(), Options.t(), Dispatch.tools()) ::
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
      last_usage: pending.last_usage,
      last_response: nil
    }

    case pending.kind do
      :approval -> resume_calls(state, pending.remaining, pending.results)
      :input -> resume_input(state, pending)
    end
  end

  # The budget is checked before the request and again before dispatch: a turn
  # at `max_steps` still gets its answer, but its tool calls do not run.
  defp turn(%{step: step, config: %{max_steps: max_steps}} = state) when step > max_steps do
    finish(state, {:exhausted, halt_result(state, nil, state.messages, :budget)})
  end

  # The policy runs after the budget check and before the request, on every
  # turn including the first and after a resume. It may replace the transcript
  # or stop the run; either way the loop never repairs caller code. The cancel
  # policy is checked after it and before the prompt, so a cancelled turn sends
  # no request.
  defp turn(state) do
    case Context.fit(state.config.context, state.messages, context_info(state)) do
      {:ok, messages} ->
        state = apply_context(state, messages)
        cancel_or_prompt(state)

      {:stop, reason} ->
        finish(
          state,
          {:exhausted,
           halt_result(state, state.last_response, state.messages, {:context, reason})}
        )

      {:error, %Error{}} = error ->
        finish(state, error)
    end
  end

  defp cancel_or_prompt(state) do
    case Cancel.decide(state.config.cancel_when, cancel_info(:turn, state, nil)) do
      :cont ->
        prompt_turn(state)

      {:cancel, reason} ->
        finish(
          state,
          {:exhausted,
           halt_result(state, state.last_response, state.messages, {:cancelled, reason})}
        )

      {:error, %Error{}} = error ->
        finish(state, error)
    end
  end

  defp prompt_turn(state) do
    case Input.decide(state.config.prompt, prompt_info(state)) do
      :cont -> request_turn(state)
      {:ask, payload} -> turn_pause(state, payload)
      {:error, %Error{}} = error -> finish(state, error)
    end
  end

  defp cancel_info(phase, state, calls) do
    %{
      phase: phase,
      step: state.step,
      max_steps: state.config.max_steps,
      usage: state.last_usage,
      request: %{state.request | messages: state.messages},
      messages: state.messages,
      calls: calls
    }
  end

  defp context_info(state) do
    %{
      step: state.step,
      max_steps: state.config.max_steps,
      usage: state.last_usage,
      request: %{state.request | messages: state.messages}
    }
  end

  defp prompt_info(state) do
    %{
      phase: :turn,
      step: state.step,
      max_steps: state.config.max_steps,
      usage: state.last_usage,
      request: %{state.request | messages: state.messages},
      messages: state.messages,
      module: nil,
      spec: nil
    }
  end

  defp tool_prompt_context(state) do
    %{
      step: state.step,
      max_steps: state.config.max_steps,
      usage: state.last_usage,
      request: %{state.request | messages: state.messages},
      messages: state.messages
    }
  end

  defp apply_context(state, messages) do
    if messages != state.messages do
      notify(state, %Event{
        type: :context_updated,
        step: state.step,
        data: %{before: length(state.messages), after: length(messages)}
      })
    end

    %{state | messages: messages}
  end

  defp request_turn(state) do
    notify(state, %Event{type: :step_started, step: state.step, data: %{}})

    case response(state) do
      {:ok, %Response{} = response} ->
        notify(state, %Event{type: :step_finished, step: state.step, data: %{response: response}})

        assistant = %Message{role: :assistant, content: response.content}

        state = %{
          state
          | usages: [response.usage | state.usages],
            last_usage: response.usage,
            last_response: response,
            steps: state.steps + 1
        }

        case Response.tool_calls(response) do
          [] ->
            finish(state, {:ok, result(state, response, state.messages ++ [assistant])})

          calls ->
            dispatch(%{state | messages: state.messages ++ [assistant]}, response, calls)
        end

      {:error, %Error{} = error} ->
        finish(state, {:error, error})
    end
  end

  # Both reading modes answer with `{:ok, response} | {:error, Error}`: the
  # request that the context policy allowed is the one that is sent, and a
  # streamed turn's assembled response replaces the non-streaming one.
  defp response(state) do
    request = %{state.request | messages: state.messages}

    if state.config.stream do
      AgentCall.Stream.run(state.client, request, state.config, state.step)
    else
      complete(state.client, request, state.config)
    end
  end

  # A turn at the budget still answers; the calls it asks for are what the
  # budget forbids. The cancel policy is checked first: it is the caller's stop
  # for exactly this boundary, and neither stopping path runs a call.
  defp dispatch(state, response, calls) do
    case Cancel.decide(state.config.cancel_when, cancel_info(:tools, state, calls)) do
      :cont ->
        dispatch_calls(state, response, calls)

      {:cancel, reason} ->
        finish(
          state,
          {:exhausted, halt_result(state, response, state.messages, {:cancelled, reason})}
        )

      {:error, %Error{}} = error ->
        finish(state, error)
    end
  end

  defp dispatch_calls(state, response, calls) do
    if state.step == state.config.max_steps do
      finish(state, {:exhausted, halt_result(state, response, state.messages, :budget)})
    else
      run_calls(state, calls)
    end
  end

  defp run_calls(state, calls) do
    case Dispatch.run_serial(
           calls,
           state.tools,
           state.config,
           state.step,
           tool_prompt_context(state),
           nil
         ) do
      {:ok, results} ->
        complete_turn(state, results, length(results))

      {:pending, approval, results, remaining} ->
        pause(state, approval, results, length(results), remaining)

      {:input, input, results, remaining} ->
        input_pause(state, input, results, length(results), remaining)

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
           tool_prompt_context(state),
           state.config.approval
         ) do
      {:ok, results} ->
        complete_turn(state, results_so_far ++ results, length(results))

      {:pending, approval, results, remaining} ->
        pause(state, approval, results_so_far ++ results, length(results), remaining)

      {:input, input, results, remaining} ->
        input_pause(state, input, results_so_far ++ results, length(results), remaining)

      {:error, %Error{}} = error ->
        finish(state, error)
    end
  end

  defp resume_input(state, %Pending{input: %Input{target: :turn}} = pending) do
    case state.config.input do
      {:answer, value} ->
        resume_turn(state, value)

      {:cancel, reason} ->
        finish(
          state,
          {:exhausted, halt_result(state, nil, pending.transcript, {:input, reason})}
        )
    end
  end

  # The answer replaces the paused call: the function never runs. The head is
  # announced again, as an approval resume announces it, and answered with the
  # caller's decision; the rest of the turn then runs unchanged. The answer is a
  # tool result of this turn, so it is counted before the rest is dispatched.
  defp resume_input(state, %Pending{remaining: [call | rest], results: results}) do
    notify(state, %Event{
      type: :tool_call_started,
      step: state.step,
      data: %{call: call, module: Dispatch.module(state.tools, call.name)}
    })

    case input_result(call, state.config) do
      {:ok, result} ->
        notify(state, %Event{
          type: :tool_result,
          step: state.step,
          data: %{call: call, result: result}
        })

        resume_calls(%{state | tool_calls: state.tool_calls + 1}, rest, results ++ [result])

      {:error, %Error{}} = error ->
        finish(state, error)
    end
  end

  defp input_result(%LlmCall.ToolCall{} = call, %Options{input: {:answer, value}} = config) do
    Dispatch.render(call, {:ok, value}, config)
  end

  defp input_result(%LlmCall.ToolCall{} = call, %Options{input: {:cancel, reason}} = config) do
    {:ok, Dispatch.render_cancel(call, reason, config)}
  end

  # A turn answer continues the same model turn: one user message is appended
  # and the next iteration runs the context and prompt policies again before
  # the request. The answer is rendered like a tool result, but it is not a
  # result.
  defp resume_turn(state, value) do
    case Dispatch.render_value(value, state.config) do
      {:ok, content} ->
        answer = %Message{role: :user, content: [%Content.Text{text: content}]}

        turn(%{state | messages: state.messages ++ [answer], step: state.steps + 1})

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
    pending =
      pending(
        state,
        %Pending{kind: :approval, approval: approval},
        results,
        produced_count,
        remaining
      )

    notify(state, %Event{
      type: :approval_required,
      step: state.step,
      data: %{pending: pending}
    })

    finish(state, {:pending, pending})
  end

  defp input_pause(state, input, results, produced_count, remaining) do
    pending =
      pending(state, %Pending{kind: :input, input: input}, results, produced_count, remaining)

    notify(state, %Event{type: :input_required, step: state.step, data: %{pending: pending}})

    finish(state, {:pending, pending})
  end

  # A turn prompt pauses before the request: the transcript is the messages the
  # request would carry, no call is left to dispatch, and `steps` counts the
  # completed turns only.
  defp turn_pause(state, payload) do
    input = %Input{
      source: :policy,
      target: :turn,
      call: nil,
      spec: nil,
      prompt: payload,
      inserted_at: DateTime.utc_now()
    }

    input_pause(state, input, [], 0, [])
  end

  # The pause hands the caller everything `resume/3` needs: the request for its
  # tools, the transcript and results so far, the calls still to dispatch, and
  # the counters so the resumed run reports totals once. `state.messages`
  # already includes the assistant turn of the paused step; `pause` names the
  # kind and its payload through the `%Pending{}` it passes in.
  defp pending(state, %Pending{} = pause, results, produced_count, remaining) do
    %{
      pause
      | request: state.request,
        transcript: state.messages,
        results: results,
        remaining: remaining,
        run_id: state.config.run_id,
        steps: state.steps,
        tool_calls: state.tool_calls + produced_count,
        usage: Usage.sum(state.usages),
        last_usage: state.last_usage
    }
  end

  defp complete(client, request, config) do
    case LlmCall.complete(client, request, Options.call_options(config)) do
      {:ok, %Response{} = response} ->
        {:ok, response}

      {:error, %LlmCall.Error{} = error} ->
        {:error, %Error{kind: :llm, message: error.message, cause: error}}
    end
  end

  defp result(state, response, transcript) do
    %Result{
      run_id: state.config.run_id,
      response: response,
      transcript: transcript,
      usage: Usage.sum(state.usages),
      steps: state.steps,
      tool_calls: state.tool_calls,
      stop_reason: stop_reason(response),
      halt_reason: nil
    }
  end

  defp halt_result(state, response, transcript, halt_reason) do
    %{result(state, response, transcript) | halt_reason: halt_reason}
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

  defp notify(state, %Event{} = event) do
    Event.notify(state.config.on_event, %Event{event | run_id: state.config.run_id})
  end

  defp stop_reason(%Response{stop_reason: stop_reason}), do: stop_reason
  defp stop_reason(nil), do: nil
end
