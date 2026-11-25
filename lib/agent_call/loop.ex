defmodule AgentCall.Loop do
  @moduledoc """
  The turn loop of design §10.

  The assistant turn carries the response content verbatim, including its tool
  calls; tool results go back in a user turn, which is `LlmCall`'s canonical
  form. The loop ends when the model asks for no more tools.
  """

  alias AgentCall.{Dispatch, Error, Options, Result, Usage}
  alias LlmCall.{Client, Message, Request, Response}

  @doc """
  Runs turns until the model asks for no more tools.
  """
  @spec run(Client.t(), Request.t(), Options.t(), %{String.t() => module()}) ::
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
      usages: []
    })
  end

  defp turn(state) do
    case complete(state.client, %{state.request | messages: state.messages}, state.config) do
      {:ok, %Response{} = response} ->
        assistant = %Message{role: :assistant, content: response.content}
        state = %{state | usages: [response.usage | state.usages]}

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

      {:error, %Error{}} = error ->
        error
    end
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
