defmodule AgentCall.Loop do
  @moduledoc """
  The turn loop of design §10.

  The assistant turn carries the response content verbatim, including its tool
  calls; tool results go back in a user turn, which is `LlmCall`'s canonical
  form. The loop ends when the model asks for no more tools, or pauses on a
  tool call that needs approval so `AgentCall.resume/3` can finish the turn.
  """

  alias AgentCall.{Dispatch, Error, Options, Pending, Result, Usage}
  alias LlmCall.{Client, Message, Request, Response}

  @doc """
  Runs turns until the model asks for no more tools or a call needs approval.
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

  defp turn(state) do
    case complete(state.client, %{state.request | messages: state.messages}, state.config) do
      {:ok, %Response{} = response} ->
        assistant = %Message{role: :assistant, content: response.content}
        state = %{state | usages: [response.usage | state.usages], last_usage: response.usage}

        case Response.tool_calls(response) do
          [] ->
            {:ok, result(state, response, state.messages ++ [assistant])}

          calls ->
            dispatch(state, assistant, calls)
        end

      {:error, %LlmCall.Error{} = error} ->
        {:error, %Error{kind: :llm, message: error.message, cause: error}}
    end
  end

  defp dispatch(state, assistant, calls) do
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
      stop_reason: response.stop_reason,
      halt_reason: nil
    }
  end
end
