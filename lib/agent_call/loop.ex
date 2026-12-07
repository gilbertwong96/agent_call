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

  A turn's calls are dispatched by `max_concurrency:`. `1` walks them in call
  order and stops at the first pause; a larger value runs waves of up to
  `max_concurrency` calls through `Task.async_stream/3` and stops after a wave
  that paused. Both paths carry positional result slots: a paused or unstarted
  call has a `nil` slot, and the final user turn is sent only when every slot is
  filled.
  """

  alias AgentCall.{
    Cancel,
    Checkpoint,
    Context,
    Dispatch,
    Error,
    Event,
    Input,
    Options,
    Pending,
    Result,
    Telemetry,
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
    loop(%{
      client: client,
      request: request,
      config: config,
      tools: tools,
      # What the caller declared, which `context:` narrowing may offer less of
      # but never adds to. Runners are carried from here, so a tool a policy
      # drops and later re-grants still runs (§11.1).
      declared: tools,
      messages: request.messages,
      step: 1,
      steps: 0,
      tool_calls: 0,
      usage: nil,
      last_usage: nil,
      last_response: nil
    })
  end

  @doc """
  Finishes the paused turn of `pending`, then continues the loop.

  An approval pause re-dispatches the head of `pending.remaining` with
  `config.approval`; a tool-target input pause renders `config.input` as the
  head call's result without running it. The rest of the turn runs under
  `tool_opts:` unchanged, and with a parallel `max_concurrency:` it runs as one
  ordered batch. The results of the whole turn go back to the model in one user
  turn, in call order; the slots a parallel batch already filled are kept, and
  the final turn is sent only when no slot is `nil`. Step numbering continues at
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
      declared: tools,
      messages: pending.transcript,
      step: pending.steps,
      steps: pending.steps,
      tool_calls: pending.tool_calls,
      usage: pending.usage,
      last_usage: pending.last_usage,
      last_response: nil
    }

    continue(resume_pending(state, pending))
  end

  @doc """
  Continues from a completed tool turn without re-running any of its tools.

  The checkpoint is the state after `checkpoint.steps` completed turns, so the
  loop starts at `checkpoint.steps + 1`. Its transcript is the next request's
  messages; its counters and usage carry forward. The budget is checked before
  that request, so a checkpoint already at `max_steps:` ends `{:exhausted,
  result}` without a request.
  """
  @spec resume_checkpoint(Client.t(), Checkpoint.t(), Options.t(), Dispatch.tools()) ::
          AgentCall.outcome()
  def resume_checkpoint(
        %Client{} = client,
        %Checkpoint{} = checkpoint,
        %Options{} = config,
        tools
      )
      when is_map(tools) do
    loop(%{
      client: client,
      request: checkpoint.request,
      config: config,
      tools: tools,
      declared: tools,
      messages: checkpoint.transcript,
      step: checkpoint.steps + 1,
      steps: checkpoint.steps,
      tool_calls: checkpoint.tool_calls,
      usage: checkpoint.usage,
      last_usage: checkpoint.last_usage,
      last_response: nil
    })
  end

  defp resume_pending(state, %Pending{kind: :approval} = pending) do
    Telemetry.turn(state.config, state.step, fn -> resume_calls(state, pending) end)
  end

  # A turn-target answer starts the next model turn, which emits its own span;
  # a tool-target answer finishes the paused turn, so it gets the turn span.
  defp resume_pending(state, %Pending{kind: :input, input: %Input{target: :turn}} = pending) do
    resume_input(state, pending)
  end

  defp resume_pending(state, %Pending{kind: :input} = pending) do
    Telemetry.turn(state.config, state.step, fn -> resume_input(state, pending) end)
  end

  # One turn at a time: `turn/1` brackets exactly one model turn, and the loop
  # starts the next turn outside that span. A turn returns `{:continue, state}`
  # when it completed and another turn follows, or the run's outcome.
  defp loop(state) do
    continue(turn(state))
  end

  defp continue({:continue, state}), do: loop(state)
  defp continue(outcome), do: outcome

  # The budget is checked before the request and again before dispatch: a turn
  # at `max_steps` still gets its answer, but its tool calls do not run.
  defp turn(state) do
    if over_budget?(state) do
      finish(state, {:exhausted, halt_result(state, nil, state.messages, :budget)})
    else
      turn_after_budget(state)
    end
  end

  # The policy runs after the budget check and before the request, on every
  # turn including the first and after a resume. It may replace the transcript
  # or stop the run; either way the loop never repairs caller code. The cancel
  # policy is checked after it and before the prompt, so a cancelled turn sends
  # no request.
  defp turn_after_budget(state) do
    Telemetry.turn(state.config, state.step, fn -> turn_unit(state) end)
  end

  # `:infinity` is a budget the caller chose to remove, so the comparison has to
  # be guarded by `is_integer/1` rather than by Erlang's term order, where
  # `step > :infinity` happens to be false and `step == :infinity` false too.
  defp over_budget?(%{step: step, config: %{max_steps: max}}),
    do: is_integer(max) and step > max

  defp at_budget?(%{step: step, config: %{max_steps: max}}),
    do: is_integer(max) and step == max

  defp turn_unit(state) do
    case Context.fit(state.config.context, state.messages, context_info(state)) do
      {:ok, messages} ->
        state = apply_context(state, messages)
        cancel_or_prompt(state)

      {:ok, messages, entries} ->
        narrow_tools(state, messages, entries)

      {:redirect, client, request} ->
        redirect(state, client, request)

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

  # The dispatch map and the request must never disagree: a tool the model was
  # not offered must not be dispatchable, and one it was offered must not come
  # back as `"no tool named ..."`.
  #
  # Writing the entries into `state.request` is also what makes a resume correct.
  # `Pending` and `Checkpoint` persist that request, so a pause after a narrowed
  # turn carries the narrowed set; rebuilding from the run's original set would
  # make a removed tool callable again.
  defp narrow_tools(state, messages, nil) do
    state = apply_context(state, messages)
    cancel_or_prompt(state)
  end

  defp narrow_tools(state, messages, entries) do
    # `Dispatch.map/1` accepts any `%ToolSpec{}` with a binary name; the request
    # shape check is what rejects bad `parameters`/`strict`/`description`. Run it
    # here too, or the same spec that is a `:configuration` error in
    # `request.tools` would reach the codec and come back as an `:llm` error
    # blamed on the provider — after `:step_started`.
    #
    # `messages: []` keeps it to the tools: the transcript was validated when
    # the state was built and is not what changed.
    #
    # The lowered entries are what the request must carry: a policy may hand back
    # a `%AgentCall.RuntimeTool{}`, which `llm_call` cannot encode and a
    # `Pending` cannot store.
    with {:ok, narrowed, lowered} <- Dispatch.map(entries),
         :ok <- validate_narrowed(state.request, lowered) do
      state
      |> apply_context(messages)
      |> apply_tool_set(lowered, Dispatch.rebind(narrowed, state.declared))
      |> cancel_or_prompt()
    else
      {:error, %Error{}} = error -> finish(state, error)
    end
  end

  defp validate_narrowed(request, lowered) do
    %{request | tools: lowered, messages: []}
    |> Checkpoint.validate_live()
    |> validation_error("tool set")
  end

  defp validation_error(:ok, _label), do: :ok

  defp validation_error({:error, reason}, label) do
    {:error, %Error{kind: :configuration, message: "#{label} is invalid: #{inspect(reason)}"}}
  end

  defp apply_tool_set(state, entries, tools) do
    %{state | tools: tools, request: %{state.request | tools: entries}}
  end

  # A redirect replaces the client and the request the run was called with, so
  # its entries have to become a dispatch map that the request agrees with — the
  # same invariant narrowing keeps. The redirected request is what `Pending` and
  # `Checkpoint` store, which is why a resume continues it and why the entries
  # are lowered first: a `%AgentCall.RuntimeTool{}` is neither encodable by
  # `llm_call` nor storable in a record.
  defp redirect(state, client, request) do
    with {:ok, tools, lowered} <- Dispatch.map(request.tools),
         :ok <- validate_redirected(request, lowered) do
      # A name the run or an earlier redirect already supplied a runner for keeps
      # it, so a redirect that names a runtime tool by its spec still runs it.
      tools = Dispatch.rebind(tools, Map.merge(state.declared, state.tools))

      state = %{
        state
        | client: client,
          request: %{request | tools: lowered},
          tools: tools,
          declared: Map.merge(state.declared, tools)
      }

      # Emitted even when the messages are unchanged: the model may have changed,
      # and that is what a renderer relabels to.
      notify_context(state, request.messages)

      cancel_or_prompt(%{state | messages: request.messages})
    else
      {:error, %Error{}} = error -> finish(state, error)
    end
  end

  defp validate_redirected(request, lowered) do
    %{request | tools: lowered}
    |> Checkpoint.validate_live()
    |> validation_error("redirected request")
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
      calls: calls,
      stream: nil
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

  # The context is built only when a `prompt:` policy exists: it carries the
  # whole transcript, and a parallel batch copies it into every worker task.
  defp tool_prompt_context(%{config: %{prompt: nil}}), do: nil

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
      notify_context(state, messages)
    end

    %{state | messages: messages}
  end

  defp notify_context(state, messages) do
    notify(state, %Event{
      type: :context_updated,
      step: state.step,
      data: %{before: length(state.messages), after: length(messages), model: state.request.model}
    })
  end

  defp request_turn(state) do
    # The names this turn's request offers, which a `context:` policy may have
    # narrowed. Not the run's original set: that is `:run_started`'s `tools:`.
    notify(state, %Event{
      type: :step_started,
      step: state.step,
      data: %{tools: state.tools |> Map.keys() |> Enum.sort()}
    })

    case response(state) do
      {:ok, %Response{} = response} ->
        notify(state, %Event{type: :step_finished, step: state.step, data: %{response: response}})

        assistant = %Message{role: :assistant, content: response.content}

        state = %{
          state
          | usage: Usage.add(state.usage, response.usage),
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

      {:cancel, %Response{} = partial, reason} ->
        finish(state, {:exhausted, truncated_result(state, partial, reason)})

      {:error, %Error{} = error} ->
        finish(state, {:error, error})
    end
  end

  # Both reading modes answer with `{:ok, response} | {:error, Error}`; a stream
  # the cancel policy halted adds `{:cancel, partial, reason}`. The request that
  # the context policy allowed is the one that is sent, and a streamed turn's
  # assembled response replaces the non-streaming one.
  defp response(state) do
    request = %{state.request | messages: state.messages, stream: state.config.stream}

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
    if at_budget?(state) do
      finish(state, {:exhausted, halt_result(state, response, state.messages, :budget)})
    else
      run_calls(state, calls)
    end
  end

  defp run_calls(state, calls) do
    case Dispatch.run_calls(
           calls,
           state.tools,
           state.config,
           state.step,
           tool_prompt_context(state),
           nil
         ) do
      {:ok, slots} ->
        complete_turn(state, slots, count_results(slots))

      {:pending, pause, slots, remaining} ->
        pause_calls(state, pause, slots, remaining, count_results(slots))

      {:error, %Error{}} = error ->
        finish(state, error)
    end
  end

  # A resumed turn re-dispatches the calls whose slots are still `nil` with the
  # caller's decision, then fills those slots. Results a parallel batch kept in
  # other slots are already counted in `pending.tool_calls`, so only the new
  # dispatch's non-`nil` slots are counted here.
  defp resume_calls(state, pending) do
    case Dispatch.run_calls(
           pending.remaining,
           state.tools,
           state.config,
           state.step,
           tool_prompt_context(state),
           state.config.approval
         ) do
      {:ok, new_slots} ->
        complete_turn(state, merge_slots(pending.results, new_slots), count_results(new_slots))

      {:pending, pause, new_slots, remaining} ->
        slots = merge_slots(pending.results, new_slots)
        pause_calls(state, pause, slots, remaining, count_results(new_slots))

      {:error, %Error{}} = error ->
        finish(state, error)
    end
  end

  defp pause_calls(state, %Input{} = input, slots, remaining, produced_count) do
    input_pause(state, input, slots, produced_count, remaining)
  end

  defp pause_calls(
         state,
         %ToolCall.Approval.Request{} = approval,
         slots,
         remaining,
         produced_count
       ) do
    pause(state, approval, slots, produced_count, remaining)
  end

  defp resume_input(state, %Pending{input: %Input{target: :turn}} = pending) do
    case state.config.input do
      {:answer, value} ->
        if over_budget?(%{state | step: state.steps + 1}) do
          finish(state, {:exhausted, halt_result(state, nil, pending.transcript, :budget)})
        else
          resume_turn(state, value)
        end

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
  defp resume_input(state, %Pending{remaining: [call | rest], results: slots} = pending) do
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

        slots = fill_head(slots, result)

        case rest do
          [] ->
            complete_turn(state, slots, 1)

          _ ->
            state = %{state | tool_calls: state.tool_calls + 1}
            resume_calls(state, %{pending | results: slots, remaining: rest})
        end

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
  # include the results a pause carried in, so counting the merged slots again
  # would double-count them. The final user turn filters the `nil` slots; a
  # completed turn must have no gaps left. The next turn starts outside this
  # turn's telemetry span, after the checkpoint event that names the completed
  # turn.
  defp complete_turn(state, slots, produced_count) do
    completed_step = state.step

    state = %{
      state
      | messages: state.messages ++ [%Message{role: :user, content: final_results(slots)}],
        step: state.step + 1,
        tool_calls: state.tool_calls + produced_count
    }

    notify_checkpoint(state, completed_step)

    {:continue, state}
  end

  # The checkpoint is the safe resume point after a completed tool turn: the
  # request, the model-visible transcript that includes the turn's results, the
  # completed counters and usage. It is emitted before the next turn entry, so a
  # policy stop there still leaves this turn resumable.
  defp notify_checkpoint(state, step) do
    checkpoint = %Checkpoint{
      version: Checkpoint.version(),
      run_id: state.config.run_id,
      request: state.request,
      transcript: state.messages,
      steps: state.steps,
      tool_calls: state.tool_calls,
      usage: state.usage,
      last_usage: state.last_usage
    }

    notify(state, %Event{
      type: :checkpoint,
      step: step,
      data: %{checkpoint: checkpoint}
    })
  end

  defp final_results(slots) do
    case Enum.split_with(slots, &is_nil/1) do
      {[], results} ->
        results

      {nils, _results} ->
        raise "a completed tool turn has #{length(nils)} nil result slot(s)"
    end
  end

  defp count_results(slots), do: Enum.count(slots, &(not is_nil(&1)))

  # The slots of a resumed dispatch cover only `pending.remaining`; each one
  # fills the next `nil` slot of the original turn, keeping the call order.
  defp merge_slots(slots, new_slots) do
    {merged, []} =
      Enum.map_reduce(slots, new_slots, fn
        nil, [result | rest] -> {result, rest}
        slot, rest -> {slot, rest}
      end)

    merged
  end

  defp fill_head([nil | rest], result), do: [result | rest]
  defp fill_head([slot | rest], result), do: [slot | fill_head(rest, result)]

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
        usage: state.usage,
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
      usage: state.usage,
      steps: state.steps,
      tool_calls: state.tool_calls,
      stop_reason: stop_reason(response),
      halt_reason: nil
    }
  end

  defp halt_result(state, response, transcript, halt_reason) do
    %{result(state, response, transcript) | halt_reason: halt_reason}
  end

  # A halted read is not a completed turn: it adds no step and no usage, and the
  # partial assistant turn joins the transcript only when it carries content. The
  # turn is replayable because `Stream` already dropped what a provider rejects.
  defp truncated_result(state, response, reason) do
    %{
      halt_result(
        state,
        response,
        state.messages ++ assistant_turn(response),
        {:cancelled, reason}
      )
      | truncated?: true
    }
  end

  defp assistant_turn(%Response{content: []}), do: []

  defp assistant_turn(%Response{content: content}) do
    [%Message{role: :assistant, content: content}]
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
