defmodule AgentCall.Stream do
  @moduledoc """
  Folds one streamed model turn into the response `LlmCall.complete/3` would
  return.

  With `stream: true` the loop reads each turn with `LlmCall.stream/3`; this
  module owns the parts `LlmCall.StreamAssembler` does not (design §13): text,
  thinking with its signature, `Content.Raw` blocks, usage and the stop reason.
  The assembler supplies only the tool calls, built with the client's resolved
  JSON module so streamed arguments decode exactly as they do over
  `complete/3`, and `finish/1` closes any call still open when the stream ends.

  Text and thinking are reported as `:text_delta` / `:thinking_delta` events as
  they arrive; `:step_finished` is the loop's and follows `finish/1`. A
  response's `id` and `model` are not recoverable from a stream and stay `nil`,
  and `usage` and `stop_reason` come from the stream's own events rather than
  being synthesized.

  A stream that fails while it is read — including one that ends without its
  protocol terminator — is an `:llm` error carrying the `%LlmCall.Error{}` in
  `cause`; no response is invented for it.
  """

  alias AgentCall.{Error, Event, Options}
  alias LlmCall.{Client, Content, Request, Response, StreamAssembler, StreamDelta, StreamEvent}
  alias LlmCall.ToolCall

  @doc """
  Reads `request` as a stream and returns the turn's response.

  `step` is the model turn the read belongs to; the delta events carry it.
  """
  @spec run(Client.t(), Request.t(), Options.t(), pos_integer()) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def run(%Client{} = client, %Request{} = request, %Options{} = config, step)
      when is_integer(step) do
    case LlmCall.stream(client, request, Options.call_options(config)) do
      {:ok, %LlmCall.Stream{} = stream} ->
        {:ok, fold(stream, initial(client, config, step))}

      {:error, %LlmCall.Error{} = error} ->
        {:error, llm_error(error)}
    end
  rescue
    # An `Enumerable` cannot return a tagged error, so a stream that fails after
    # `stream/3` returned raises. Both reading modes report the same outcome type.
    error in LlmCall.HTTP.Error -> {:error, llm_error(LlmCall.HTTP.Error.error(error))}
  end

  # The assembler is the only part of the response that needs client state: the
  # decoder its fragments are read with.
  defp initial(client, config, step) do
    %{
      config: config,
      step: step,
      assembler: StreamAssembler.new(json_decoder: &LlmCall.JSON.decode(client.config.json, &1)),
      parts: [],
      calls: [],
      usage: nil,
      # The response type uses `:unknown` for a stop reason the provider did not
      # report, so that is where the fold starts; a terminal delta replaces it.
      stop_reason: :unknown
    }
  end

  defp fold(stream, acc) do
    acc = Enum.reduce(stream, acc, &fold_event/2)
    {:ok, _assembler, calls} = StreamAssembler.finish(acc.assembler)

    %Response{
      content: Enum.reverse(acc.parts) ++ assembled_calls(acc.calls ++ calls),
      stop_reason: acc.stop_reason,
      usage: acc.usage
    }
  end

  defp fold_event(%StreamEvent{type: :text_delta, delta: %StreamDelta.Text{text: text}}, acc) do
    notify(acc, :text_delta, text)
    %{acc | parts: append_text(acc.parts, text)}
  end

  # A signature arrives in its own delta, with no text of its own. It is joined
  # to the block it signs: a provider rejects a thinking block replayed without
  # its signature, so dropping it would make the turn unreplayable (§13).
  defp fold_event(
         %StreamEvent{type: :thinking_delta, delta: %StreamDelta.Thinking{} = delta},
         acc
       ) do
    if delta.text != "", do: notify(acc, :thinking_delta, delta.text)
    %{acc | parts: append_thinking(acc.parts, delta)}
  end

  defp fold_event(%StreamEvent{type: :message_delta, delta: %StreamDelta.Raw{data: data}}, acc) do
    %{acc | parts: [%Content.Raw{type: raw_type(data), data: data} | acc.parts]}
  end

  # `usage` and `stop_reason` are whatever the provider's own events reported;
  # a delta that reports neither changes neither.
  defp fold_event(
         %StreamEvent{type: :message_delta, delta: %StreamDelta.MessageDelta{} = delta},
         acc
       ) do
    %{acc | stop_reason: delta.stop_reason || acc.stop_reason, usage: delta.usage || acc.usage}
  end

  # Everything else belongs to the assembler: tool-call fragments, and the stop
  # events that let it finalize the calls they close.
  defp fold_event(%StreamEvent{} = event, acc) do
    {:ok, assembler, calls} = StreamAssembler.feed(acc.assembler, event)
    %{acc | assembler: assembler, calls: acc.calls ++ calls}
  end

  # Consecutive text deltas form one block; a delta after another part opens a
  # new one, so content keeps the order the provider emitted it in.
  defp append_text([%Content.Text{text: current} | rest], text) do
    [%Content.Text{text: current <> text} | rest]
  end

  defp append_text(parts, text), do: [%Content.Text{text: text} | parts]

  defp append_thinking([%Content.Thinking{} = block | rest], %StreamDelta.Thinking{} = delta) do
    [
      %{block | text: block.text <> delta.text, signature: delta.signature || block.signature}
      | rest
    ]
  end

  # A signature with no block to join is not a block of its own: an empty
  # thinking part would report a block the provider never sent.
  defp append_thinking(parts, %StreamDelta.Thinking{text: ""}), do: parts

  defp append_thinking(parts, %StreamDelta.Thinking{} = delta) do
    [%Content.Thinking{text: delta.text, signature: delta.signature} | parts]
  end

  # A call's `index` is the assembler's keying detail. `complete/3` leaves it
  # nil, so the assembled content drops it and the two reading modes agree;
  # `finish/1` has already closed every call, and the calls keep `index` order
  # among themselves.
  defp assembled_calls(calls) do
    calls
    |> Enum.sort_by(fn %ToolCall{index: index} -> index || -1 end)
    |> Enum.map(&%{&1 | index: nil})
  end

  defp raw_type(%{"type" => type}) when is_binary(type), do: type
  defp raw_type(_data), do: nil

  defp notify(acc, type, text) do
    Event.notify(acc.config.on_event, %Event{type: type, step: acc.step, data: %{text: text}})
  end

  defp llm_error(%LlmCall.Error{} = error) do
    %Error{kind: :llm, message: error.message, cause: error}
  end
end
