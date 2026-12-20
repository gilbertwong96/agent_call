defmodule AgentCall.Fixtures do
  @moduledoc """
  Canonical wire fixtures for the fixture HTTP server.

  They return encoded bodies, ready for `AgentCall.TestHTTPServer.put_response/1`,
  so a test scripts a provider response without assembling JSON by hand. The
  `*_stream` builders return provider-shaped `text/event-stream` bodies, encoded
  chunk by chunk, so the stream tests run the protocol layer for real.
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
  A canonical OpenAI Chat response carrying one tool call whose arguments do
  not decode.

  The codec records an `arguments_error` on the call instead of a parsed
  argument map, so the tool is never invoked. `id` is the call id the result
  answers.
  """
  @spec openai_chat_invalid_arguments(String.t(), String.t()) :: String.t()
  def openai_chat_invalid_arguments(name, id \\ "call_1") do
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
            "tool_calls" => [
              %{
                "id" => id,
                "type" => "function",
                "function" => %{"name" => name, "arguments" => "{not json"}
              }
            ]
          },
          "finish_reason" => "tool_calls"
        }
      ],
      "usage" => usage(10, 2)
    })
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

  @doc """
  An OpenAI Chat `text/event-stream` body for `put_response/1`.

  `chunks` are the provider's wire chunks in order; `:done` writes the `[DONE]`
  terminator. A stream that leaves it out is a truncated body, which is an
  `:llm` error rather than a synthesized stop.
  """
  @spec openai_chat_stream([map() | :done]) :: String.t()
  def openai_chat_stream(chunks) when is_list(chunks) do
    Enum.map_join(chunks, fn
      :done -> "data: [DONE]\n\n"
      chunk -> "data: " <> JSON.encode!(chunk) <> "\n\n"
    end)
  end

  @doc """
  A streamed OpenAI Chat text answer.

  `deltas` are the text fragments in order, followed by the finish reason, the
  usage and the terminator, so the assembled response matches
  `openai_chat_text/2`'s content and counters.
  """
  @spec openai_chat_text_stream([String.t()]) :: String.t()
  def openai_chat_text_stream(deltas) when is_list(deltas) do
    openai_chat_stream(
      Enum.map(deltas, &openai_chat_delta_chunk(%{"content" => &1})) ++
        [finish_chunk("stop"), usage_chunk(10, 2), :done]
    )
  end

  @doc """
  A streamed OpenAI Chat tool call whose arguments arrive as two fragments.

  `arguments` is encoded as the `function.arguments` JSON string, as
  `openai_chat_tool_call/3` receives it; splitting the encoding proves the
  assembler joins fragments instead of reading one chunk.
  """
  @spec openai_chat_tool_call_stream(String.t(), map(), String.t()) :: String.t()
  def openai_chat_tool_call_stream(name, arguments, id \\ "call_1") do
    {head, tail} = split_arguments(JSON.encode!(arguments))

    openai_chat_stream([
      openai_chat_delta_chunk(%{
        "tool_calls" => [
          %{
            "index" => 0,
            "id" => id,
            "type" => "function",
            "function" => %{"name" => name, "arguments" => head}
          }
        ]
      }),
      openai_chat_delta_chunk(%{
        "tool_calls" => [%{"index" => 0, "function" => %{"arguments" => tail}}]
      }),
      finish_chunk("tool_calls"),
      usage_chunk(10, 2),
      :done
    ])
  end

  @doc """
  One OpenAI Chat `delta` chunk, for a stream a test scripts itself.
  """
  @spec openai_chat_delta_chunk(map()) :: map()
  def openai_chat_delta_chunk(delta) when is_map(delta) do
    %{
      "id" => "chatcmpl-stream",
      "model" => "test",
      "choices" => [%{"index" => 0, "delta" => delta, "finish_reason" => nil}]
    }
  end

  @doc """
  A canonical Anthropic Messages response carrying `text` and finishing the turn.
  """
  @spec anthropic_text(String.t()) :: String.t()
  def anthropic_text(text) do
    JSON.encode!(%{
      "id" => "msg_test",
      "type" => "message",
      "role" => "assistant",
      "model" => "test",
      "content" => [%{"type" => "text", "text" => text}],
      "stop_reason" => "end_turn",
      "stop_sequence" => nil,
      "usage" => anthropic_usage()
    })
  end

  @doc """
  A canonical Anthropic Messages response carrying one `tool_use` block.

  `id` is the `tool_use` id the result names as its `tool_use_id`.
  """
  @spec anthropic_tool_use(String.t(), map(), String.t()) :: String.t()
  def anthropic_tool_use(name, arguments, id \\ "toolu_1") do
    JSON.encode!(%{
      "id" => "msg_test",
      "type" => "message",
      "role" => "assistant",
      "model" => "test",
      "content" => [%{"type" => "tool_use", "id" => id, "name" => name, "input" => arguments}],
      "stop_reason" => "tool_use",
      "stop_sequence" => nil,
      "usage" => anthropic_usage()
    })
  end

  @doc """
  A canonical Gemini `generateContent` response carrying `text` and finishing
  the turn.
  """
  @spec gemini_text(String.t()) :: String.t()
  def gemini_text(text) do
    gemini_response([%{"text" => text}])
  end

  @doc """
  A canonical Gemini `generateContent` response carrying one `functionCall`.

  Gemini identifies the call by function `name`, so no call id is sent.
  """
  @spec gemini_function_call(String.t(), map()) :: String.t()
  def gemini_function_call(name, arguments) do
    gemini_response([%{"functionCall" => %{"name" => name, "args" => arguments}}])
  end

  @doc """
  A Gemini `generateContent` `text/event-stream` body for `put_response/1`.

  `chunks` are the provider's wire chunks in order.
  """
  @spec gemini_stream([map()]) :: String.t()
  def gemini_stream(chunks) when is_list(chunks), do: sse_stream(chunks)

  @doc """
  A streamed Gemini `generateContent` turn with an unsigned thought followed by
  `text`.
  """
  @spec gemini_thinking_stream(String.t(), String.t()) :: String.t()
  def gemini_thinking_stream(thought, text) do
    gemini_stream([
      %{
        "candidates" => [
          %{
            "content" => %{
              "role" => "model",
              "parts" => [%{"text" => thought, "thought" => true}]
            }
          }
        ]
      },
      %{
        "candidates" => [
          %{
            "content" => %{"role" => "model", "parts" => [%{"text" => text}]},
            "finishReason" => "STOP",
            "index" => 0
          }
        ],
        "usageMetadata" => %{
          "promptTokenCount" => 10,
          "candidatesTokenCount" => 2,
          "totalTokenCount" => 12
        }
      }
    ])
  end

  @doc """
  A streamed Gemini Interactions turn with an unsigned thought followed by `text`.
  """
  @spec gemini_interactions_thinking_stream(String.t(), String.t()) :: String.t()
  def gemini_interactions_thinking_stream(thought, text) do
    sse_stream([
      %{"event_type" => "step.start", "index" => 0, "step" => %{"type" => "thought"}},
      %{
        "event_type" => "step.delta",
        "index" => 0,
        "delta" => %{
          "type" => "thought_summary",
          "content" => %{"type" => "text", "text" => thought}
        }
      },
      %{"event_type" => "step.stop", "index" => 0},
      %{"event_type" => "step.start", "index" => 1, "step" => %{"type" => "model_output"}},
      %{
        "event_type" => "step.delta",
        "index" => 1,
        "delta" => %{"type" => "text", "text" => text}
      },
      %{"event_type" => "interaction.completed", "interaction" => %{"status" => "completed"}}
    ])
  end

  @doc """
  A Bedrock `ConverseStream` `application/vnd.amazon.eventstream` body for
  `put_response/1`.

  `events` are `{event_type, payload}` pairs in order.
  """
  @spec bedrock_stream([{String.t(), map()}]) :: binary()
  def bedrock_stream(events) when is_list(events) do
    IO.iodata_to_binary(Enum.map(events, &bedrock_frame/1))
  end

  @doc """
  A streamed Bedrock Converse reasoning block followed by `text`.
  """
  @spec bedrock_reasoning_stream(String.t(), String.t()) :: binary()
  def bedrock_reasoning_stream(thought, text) do
    bedrock_stream([
      {"contentBlockDelta",
       %{"contentBlockIndex" => 0, "delta" => %{"reasoningContent" => %{"text" => thought}}}},
      {"contentBlockDelta", %{"contentBlockIndex" => 0, "delta" => %{"text" => text}}}
    ])
  end

  @doc """
  A canonical OpenAI Responses response carrying `text` and finishing the turn.
  """
  @spec responses_text(String.t()) :: String.t()
  def responses_text(text) do
    responses_response([
      responses_message([%{"type" => "output_text", "text" => text, "annotations" => []}])
    ])
  end

  @doc """
  A canonical OpenAI Responses response carrying one `function_call` item.

  `arguments` is encoded as the item's arguments JSON string, and `call_id` is
  what the `function_call_output` item answers.
  """
  @spec responses_function_call(String.t(), map(), String.t()) :: String.t()
  def responses_function_call(name, arguments, call_id \\ "call_1") do
    responses_response([
      %{
        "type" => "function_call",
        "id" => "fc_test",
        "call_id" => call_id,
        "name" => name,
        "arguments" => JSON.encode!(arguments),
        "status" => "completed"
      }
    ])
  end

  @doc """
  An OpenAI Responses `text/event-stream` body for `put_response/1`.

  `events` are the provider's wire events in order.
  """
  @spec responses_stream([map()]) :: String.t()
  def responses_stream(events) when is_list(events), do: sse_stream(events)

  @doc """
  A streamed OpenAI Responses reasoning item carrying its item id and
  `encrypted_content`, followed by an answer so the turn ends on a replayable item.

  The text arrives on `response.reasoning_summary_text.delta` and completes at
  `response.output_item.done`, whose finished item carries both replay fields.
  """
  @spec responses_reasoning_stream(String.t(), String.t(), String.t() | nil) :: String.t()
  def responses_reasoning_stream(text, id \\ "rs_test", signature \\ "enc") do
    responses_stream([
      %{"type" => "response.created", "response" => %{"id" => "resp_test", "model" => "test"}},
      %{
        "type" => "response.reasoning_summary_text.delta",
        "output_index" => 0,
        "item_id" => id,
        "summary_index" => 0,
        "delta" => text
      },
      %{
        "type" => "response.output_item.done",
        "output_index" => 0,
        "item" => %{
          "type" => "reasoning",
          "id" => id,
          "summary" => [%{"type" => "summary_text", "text" => text}],
          "encrypted_content" => signature
        }
      },
      %{
        "type" => "response.output_text.delta",
        "output_index" => 1,
        "content_index" => 0,
        "delta" => "done"
      },
      %{
        "type" => "response.completed",
        "response" => %{
          "status" => "completed",
          "usage" => %{"input_tokens" => 10, "output_tokens" => 2, "total_tokens" => 12}
        }
      }
    ])
  end

  @doc """
  An Anthropic Messages `text/event-stream` body for `put_response/1`.

  `events` are the provider's wire events in order. Anthropic terminates with a
  `message_stop` event rather than a sentinel, so the caller scripts it.
  """
  @spec anthropic_stream([map()]) :: String.t()
  def anthropic_stream(events) when is_list(events), do: sse_stream(events)

  @doc """
  A streamed Anthropic thinking block.

  `deltas` are the thinking text fragments; `signature` arrives after them in
  its own event when given, as a signed block does.
  """
  @spec anthropic_thinking_stream([String.t()], String.t() | nil) :: String.t()
  def anthropic_thinking_stream(deltas, signature \\ nil) do
    signature_events =
      if is_binary(signature) do
        [
          %{
            "type" => "content_block_delta",
            "index" => 0,
            "delta" => %{"type" => "signature_delta", "signature" => signature}
          }
        ]
      else
        []
      end

    anthropic_stream(
      [
        %{
          "type" => "message_start",
          "message" => %{
            "id" => "msg_stream",
            "model" => "test",
            "usage" => %{"input_tokens" => 12, "output_tokens" => 1}
          }
        },
        %{
          "type" => "content_block_start",
          "index" => 0,
          "content_block" => %{"type" => "thinking", "thinking" => ""}
        }
      ] ++
        Enum.map(deltas, fn text ->
          %{
            "type" => "content_block_delta",
            "index" => 0,
            "delta" => %{"type" => "thinking_delta", "thinking" => text}
          }
        end) ++
        signature_events ++
        [
          %{"type" => "content_block_stop", "index" => 0},
          %{
            "type" => "message_delta",
            "delta" => %{"stop_reason" => "end_turn", "stop_sequence" => nil},
            "usage" => %{"output_tokens" => 5}
          },
          %{"type" => "message_stop"}
        ]
    )
  end

  @doc """
  A streamed Anthropic turn with two signed thinking blocks around a tool call.

  The blocks use different indexes with a `tool_use` block between them, so two
  thinking deltas cannot share a signature. The tool arguments arrive in two
  fragments, as they do over the wire.
  """
  @spec anthropic_thinking_tool_thinking_stream(String.t(), map()) :: String.t()
  def anthropic_thinking_tool_thinking_stream(name, arguments) when is_map(arguments) do
    {head, tail} = split_arguments(JSON.encode!(arguments))

    anthropic_stream([
      %{
        "type" => "message_start",
        "message" => %{
          "id" => "msg_stream",
          "model" => "test",
          "usage" => %{"input_tokens" => 12, "output_tokens" => 1}
        }
      },
      %{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => %{"type" => "thinking", "thinking" => ""}
      },
      %{
        "type" => "content_block_delta",
        "index" => 0,
        "delta" => %{"type" => "thinking_delta", "thinking" => "first "}
      },
      %{
        "type" => "content_block_delta",
        "index" => 0,
        "delta" => %{"type" => "thinking_delta", "thinking" => "thought"}
      },
      %{
        "type" => "content_block_delta",
        "index" => 0,
        "delta" => %{"type" => "signature_delta", "signature" => "sig_first"}
      },
      %{"type" => "content_block_stop", "index" => 0},
      %{
        "type" => "content_block_start",
        "index" => 1,
        "content_block" => %{"type" => "tool_use", "id" => "toolu_1", "name" => name}
      },
      %{
        "type" => "content_block_delta",
        "index" => 1,
        "delta" => %{"type" => "input_json_delta", "partial_json" => head}
      },
      %{
        "type" => "content_block_delta",
        "index" => 1,
        "delta" => %{"type" => "input_json_delta", "partial_json" => tail}
      },
      %{"type" => "content_block_stop", "index" => 1},
      %{
        "type" => "content_block_start",
        "index" => 2,
        "content_block" => %{"type" => "thinking", "thinking" => ""}
      },
      %{
        "type" => "content_block_delta",
        "index" => 2,
        "delta" => %{"type" => "thinking_delta", "thinking" => "second "}
      },
      %{
        "type" => "content_block_delta",
        "index" => 2,
        "delta" => %{"type" => "thinking_delta", "thinking" => "thought"}
      },
      %{
        "type" => "content_block_delta",
        "index" => 2,
        "delta" => %{"type" => "signature_delta", "signature" => "sig_second"}
      },
      %{"type" => "content_block_stop", "index" => 2},
      %{
        "type" => "message_delta",
        "delta" => %{"stop_reason" => "tool_use", "stop_sequence" => nil},
        "usage" => %{"output_tokens" => 5}
      },
      %{"type" => "message_stop"}
    ])
  end

  @doc """
  A canonical Anthropic Messages response carrying one signed thinking block.

  Matches `anthropic_thinking_stream/2`'s content and counters, so a test can
  compare the two reading modes.
  """
  @spec anthropic_thinking(String.t(), String.t()) :: String.t()
  def anthropic_thinking(text, signature) do
    JSON.encode!(%{
      "id" => "msg_test",
      "type" => "message",
      "role" => "assistant",
      "model" => "test",
      "content" => [%{"type" => "thinking", "thinking" => text, "signature" => signature}],
      "stop_reason" => "end_turn",
      "stop_sequence" => nil,
      "usage" => %{"input_tokens" => 12, "output_tokens" => 5}
    })
  end

  @doc """
  A canonical Anthropic Messages response with two signed thinking blocks
  around a `tool_use` block, in the provider's interleaved order.

  `anthropic_thinking_tool_thinking_stream/2` is the same content read over
  SSE; a streamed fold assembles the tool call after the thinking parts, which
  is the documented 0.1 ordering limit.
  """
  @spec anthropic_thinking_tool_thinking(String.t(), map()) :: String.t()
  def anthropic_thinking_tool_thinking(name, arguments) when is_map(arguments) do
    JSON.encode!(%{
      "id" => "msg_test",
      "type" => "message",
      "role" => "assistant",
      "model" => "test",
      "content" => [
        %{"type" => "thinking", "thinking" => "first thought", "signature" => "sig_first"},
        %{"type" => "tool_use", "id" => "toolu_1", "name" => name, "input" => arguments},
        %{"type" => "thinking", "thinking" => "second thought", "signature" => "sig_second"}
      ],
      "stop_reason" => "tool_use",
      "stop_sequence" => nil,
      "usage" => %{"input_tokens" => 12, "output_tokens" => 5}
    })
  end

  @doc """
  A streamed Anthropic text answer, matching `anthropic_text/1`'s content and
  counters.
  """
  @spec anthropic_text_stream([String.t()]) :: String.t()
  def anthropic_text_stream(deltas) when is_list(deltas) do
    anthropic_stream(
      [
        %{
          "type" => "message_start",
          "message" => %{
            "id" => "msg_stream",
            "model" => "test",
            "usage" => %{"input_tokens" => 10, "output_tokens" => 1}
          }
        },
        %{
          "type" => "content_block_start",
          "index" => 0,
          "content_block" => %{"type" => "text", "text" => ""}
        }
      ] ++
        Enum.map(deltas, fn text ->
          %{
            "type" => "content_block_delta",
            "index" => 0,
            "delta" => %{"type" => "text_delta", "text" => text}
          }
        end) ++
        [
          %{"type" => "content_block_stop", "index" => 0},
          %{
            "type" => "message_delta",
            "delta" => %{"stop_reason" => "end_turn", "stop_sequence" => nil},
            "usage" => %{"output_tokens" => 5}
          },
          %{"type" => "message_stop"}
        ]
    )
  end

  defp anthropic_usage, do: %{"input_tokens" => 10, "output_tokens" => 2}

  defp sse_stream(events) do
    Enum.map_join(events, fn event -> "data: " <> JSON.encode!(event) <> "\n\n" end)
  end

  defp bedrock_frame({event_type, payload}) do
    headers =
      bedrock_header(":message-type", "event") <>
        bedrock_header(":event-type", event_type) <>
        bedrock_header(":content-type", "application/json")

    payload = JSON.encode!(payload)
    total = 16 + byte_size(headers) + byte_size(payload)
    prelude = <<total::32, byte_size(headers)::32>>
    body = prelude <> <<:erlang.crc32(prelude)::32>> <> headers <> payload
    body <> <<:erlang.crc32(body)::32>>
  end

  defp bedrock_header(name, value) do
    <<byte_size(name)::8, name::binary, 7, byte_size(value)::16, value::binary>>
  end

  defp gemini_response(parts) do
    JSON.encode!(%{
      "candidates" => [
        %{
          "content" => %{"role" => "model", "parts" => parts},
          "finishReason" => "STOP",
          "index" => 0
        }
      ],
      "usageMetadata" => %{
        "promptTokenCount" => 10,
        "candidatesTokenCount" => 2,
        "totalTokenCount" => 12
      },
      "modelVersion" => "test",
      "responseId" => "resp_test"
    })
  end

  defp responses_response(output) do
    JSON.encode!(%{
      "id" => "resp_test",
      "object" => "response",
      "model" => "test",
      "status" => "completed",
      "output" => output,
      "usage" => %{"input_tokens" => 10, "output_tokens" => 2, "total_tokens" => 12}
    })
  end

  defp responses_message(content) do
    %{
      "type" => "message",
      "id" => "msg_test",
      "role" => "assistant",
      "status" => "completed",
      "content" => content
    }
  end

  defp finish_chunk(finish_reason) do
    %{"choices" => [%{"index" => 0, "delta" => %{}, "finish_reason" => finish_reason}]}
  end

  defp usage_chunk(prompt_tokens, completion_tokens) do
    %{"choices" => [], "usage" => usage(prompt_tokens, completion_tokens)}
  end

  defp split_arguments(encoded) do
    at = div(byte_size(encoded), 2)
    {binary_part(encoded, 0, at), binary_part(encoded, at, byte_size(encoded) - at)}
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
