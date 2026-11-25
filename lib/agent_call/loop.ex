defmodule AgentCall.Loop do
  @moduledoc """
  The turn loop of design §10.

  The assistant turn carries the response content verbatim, including its tool
  calls; tool results go back in a user turn, which is `LlmCall`'s canonical
  form. The loop ends when the model asks for no more tools, pauses on a tool
  call that needs approval so `AgentCall.resume/3` can finish the turn, or stops
  at `max_steps:` before the next request or before a call at the budget runs.
  """

  alias AgentCall.{Dispatch, Error, Options, Pending, Result, Usage}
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
      tool_calls: 0,
      usages: [],
      last_usage: nil
    })
  end

  # The budget is checked before the request and again before dispatch: a turn
  # at `max_steps` still gets its answer, but its tool calls do not run.
  defp turn(%{step: step, config: %{max_steps: max_steps}} = state) when step > max_steps do
    {:exhausted, budget_result(state, nil, state.messages, step - 1)}
  end

  defp turn(state) do
    case complete(state.client, %{state.request | messages: state.messages}, state.config) do
      {:ok, %Response{} = response} ->
        assistant = %Message{role: :assistant, content: response.content}
        state = %{state | usages: [response.usage | state.usages], last_usage: response.usage}

        case Response.tool_calls(response) do
          [] ->
            {:ok, result(state, response, state.messages ++ [assistant])}

          calls ->
            dispatch(state, response, assistant, calls)
        end

      {:error, %LlmCall.Error{} = error} ->
        {:error, %Error{kind: :llm, message: error.message, cause: error}}
    end
  end

  # A turn at the budget still answers; the calls it asks for are what the
  # budget forbids.
  defp dispatch(state, response, assistant, calls) do
    if state.step == state.config.max_steps do
      {:exhausted, budget_result(state, response, state.messages ++ [assistant], state.step)}
    else
      run_calls(state, assistant, calls)
    end
  end

  defp run_calls(state, assistant, calls) do
    case Dispatch.run_serial(calls, state.tools, state.config) do
      {:ok, results} ->
        state = %{
          state
          | messages: state.messages ++ [assistant, %Message{role: :user, content: results}],
            step: state.step + 1,
            tool_calls: state.tool_calls + length(results)
        }

        turn(state)

      {:pending, approval, results, remaining} ->
        {:pending, pending(state, assistant, approval, results, remaining)}

      {:error, %Error{}} = error ->
        error
    end
  end

  # The pause hands the caller everything `resume/3` needs: the request for its
  # tools, the transcript and results so far, the calls still to dispatch, and
  # the counters so the resumed run reports totals once.
  defp pending(state, assistant, approval, results, remaining) do
    %Pending{
      request: state.request,
      approval: approval,
      transcript: state.messages ++ [assistant],
      results: results,
      remaining: remaining,
      steps: state.step,
      tool_calls: state.tool_calls + length(results),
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
      steps: state.step,
      tool_calls: state.tool_calls,
      stop_reason: stop_reason(response),
      halt_reason: nil
    }
  end

  # The pre-request guard reports the turns actually taken, which is one fewer
  # than the turn number it stopped at.
  defp budget_result(state, response, transcript, steps) do
    %{result(state, response, transcript) | steps: steps, halt_reason: :budget}
  end

  defp stop_reason(%Response{stop_reason: stop_reason}), do: stop_reason
  defp stop_reason(nil), do: nil
end
