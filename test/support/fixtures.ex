defmodule AgentCall.Fixtures do
  @moduledoc """
  Canonical wire fixtures for the fixture HTTP server.

  They return encoded bodies, ready for `AgentCall.TestHTTPServer.put_response/1`,
  so a test scripts a provider response without assembling JSON by hand.
  """

  @doc """
  A canonical OpenAI Chat response carrying `text` and finishing the turn.

  `finish_reason` is the provider's own value; it defaults to `"stop"` and is
  `"length"` for a `:max_tokens` finish.
  """
  @spec openai_chat_text(String.t(), String.t()) :: String.t()
  def openai_chat_text(text, finish_reason \\ "stop") do
    JSON.encode!(%{
      "id" => "chatcmpl-test",
      "object" => "chat.completion",
      "model" => "test",
      "choices" => [
        %{
          "index" => 0,
          "message" => %{"role" => "assistant", "content" => text},
          "finish_reason" => finish_reason
        }
      ],
      "usage" => usage(10, 2)
    })
  end

  @doc """
  A canonical OpenAI Chat response carrying one tool call.

  `arguments` is encoded as the `function.arguments` JSON string.
  """
  @spec openai_chat_tool_call(String.t(), map(), String.t()) :: String.t()
  def openai_chat_tool_call(name, arguments, id \\ "call_1") do
    openai_chat_tool_calls([{name, arguments, id}])
  end

  @doc """
  A canonical OpenAI Chat response carrying several tool calls in one turn.

  Each call is `{name, arguments, id}`; `arguments` is encoded as the
  `function.arguments` JSON string, so the codec sees the same payload a
  provider sends.
  """
  @spec openai_chat_tool_calls([{String.t(), map(), String.t()}]) :: String.t()
  def openai_chat_tool_calls(calls) when is_list(calls) do
    JSON.encode!(%{
      "id" => "chatcmpl-test",
      "object" => "chat.completion",
      "model" => "test",
      "choices" => [
        %{
          "index" => 0,
          "message" => %{
            "role" => "assistant",
            "content" => nil,
            "tool_calls" => Enum.map(calls, &wire_tool_call/1)
          },
          "finish_reason" => "tool_calls"
        }
      ],
      "usage" => usage(10, 2)
    })
  end

  defp wire_tool_call({name, arguments, id}) do
    %{
      "id" => id,
      "type" => "function",
      "function" => %{"name" => name, "arguments" => JSON.encode!(arguments)}
    }
  end

  defp usage(prompt_tokens, completion_tokens) do
    %{
      "prompt_tokens" => prompt_tokens,
      "completion_tokens" => completion_tokens,
      "total_tokens" => prompt_tokens + completion_tokens
    }
  end
end
