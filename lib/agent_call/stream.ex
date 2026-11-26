defmodule AgentCall.Stream do
  @moduledoc """
  Folds one streamed model turn into the response `LlmCall.complete/3` would
  return for the same provider content.

  With `stream: true` the loop reads each turn with `LlmCall.stream/3`; this
  module owns the parts `LlmCall.StreamAssembler` does not (design §13): text,
  thinking with its signature, `Content.Raw` blocks, usage and the stop reason.
  The assembler supplies only the tool calls, built with the client's resolved
  JSON module so streamed arguments decode exactly as they do over
  `complete/3`, and `finish/1` closes any call still open when the stream ends.

  A thinking delta joins the block it opened only while that block is open; any
  other stream event closes it. A second thinking block therefore appends a new
  `Content.Thinking{}` and its signature signs that block, even when another
  part sits between the two.

  Text and thinking are reported as `:text_delta` / `:thinking_delta` events as
  they arrive; `:step_finished` is the loop's and follows `finish/1`. A
  response's `id`, `model` and `raw` are not recoverable from a stream and stay
  `nil`, and `usage` and `stop_reason` come from the stream's own events rather
  than being synthesized. Text and thinking keep provider order; tool calls are
  assembled after them in index order, so an interleaved provider turn has a
  different part order from `complete/3`.

  A stream that fails while it is read — including one that ends without its
  protocol terminator — is an `:llm` error carrying the `%LlmCall.Error{}` in
  `cause`; no response is invented for it.
  """

  alias AgentCall.{Error, Event, Options, Telemetry}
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
    Telemetry.stream(config, step, fn -> read(client, request, config, step) end)
  rescue
    # An `Enumerable` cannot return a tagged error, so a stream that fails after
    # `stream/3` returned raises. Both reading modes report the same outcome type.
    error in LlmCall.HTTP.Error -> {:error, llm_error(LlmCall.HTTP.Error.error(error))}
  end

  defp read(client, request, config, step) do
    case LlmCall.stream(client, request, Options.call_options(config)) do
      {:ok, %LlmCall.Stream{} = stream} ->
        {:ok, fold(stream, initial(client, config, step))}

      {:error, %LlmCall.Error{} = error} ->
        {:error, llm_error(error)}
    end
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
      # The thinking block a `:thinking_delta` may still extend. Any other
      # stream event closes it, so a later block starts a new `Content.Thinking`
      # instead of inheriting the previous block's signature.
      open_thinking: :closed,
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
    %{acc | parts: append_text(acc.parts, text), open_thinking: :closed}
  end

  # A signature arrives in its own delta, with no text of its own. It is joined
  # to the block it signs: a provider rejects a thinking block replayed without
  # its signature, so dropping it would make the turn unreplayable (§13). The
  # block is keyed by the event index and stays open only across consecutive
  # thinking deltas, so a block after another content part cannot absorb this
  # one's text or signature.
  defp fold_event(
         %StreamEvent{
           type: :thinking_delta,
           index: index,
           delta: %StreamDelta.Thinking{} = delta
         },
         acc
       ) do
    if delta.text != "", do: notify(acc, :thinking_delta, delta.text)

    {parts, open_thinking} = append_thinking(acc.parts, acc.open_thinking, index, delta)
    %{acc | parts: parts, open_thinking: open_thinking}
  end

  defp fold_event(%StreamEvent{type: :message_delta, delta: %StreamDelta.Raw{data: data}}, acc) do
    %{
      acc
      | parts: [%Content.Raw{type: raw_type(data), data: data} | acc.parts],
        open_thinking: :closed
    }
  end

  # `usage` and `stop_reason` are whatever the provider's own events reported;
  # a delta that reports neither changes neither.
  defp fold_event(
         %StreamEvent{type: :message_delta, delta: %StreamDelta.MessageDelta{} = delta},
         acc
       ) do
    %{
      acc
      | stop_reason: delta.stop_reason || acc.stop_reason,
        usage: delta.usage || acc.usage,
        open_thinking: :closed
    }
  end

  # Everything else belongs to the assembler: content boundaries, tool-call
  # fragments, and the stop events that let it finalize the calls they close.
  # Every one of them also closes an open thinking block.
  defp fold_event(%StreamEvent{} = event, acc) do
    {:ok, assembler, calls} = StreamAssembler.feed(acc.assembler, event)
    %{acc | assembler: assembler, calls: acc.calls ++ calls, open_thinking: :closed}
  end

  # Consecutive text deltas form one block; a delta after another part opens a
  # new one, so content keeps the order the provider emitted it in.
  defp append_text([%Content.Text{text: current} | rest], text) do
    [%Content.Text{text: current <> text} | rest]
  end

  defp append_text(parts, text), do: [%Content.Text{text: text} | parts]

  # A delta extends the open block only when the stream event index matches and
  # the block is still the most recent part. A signature with no block to join
  # is dropped rather than attached to an earlier block: an empty thinking part
  # would report a block the provider never sent, and a signature attached to
  # the wrong block makes the transcript unreplayable.
  defp append_thinking(parts, {:open, index}, index, %StreamDelta.Thinking{} = delta) do
    case parts do
      [%Content.Thinking{} = block | rest] ->
        block = %{
          block
          | text: block.text <> delta.text,
            signature: delta.signature || block.signature
        }

        {[block | rest], {:open, index}}

      _parts ->
        append_thinking(parts, :closed, index, delta)
    end
  end

  defp append_thinking(parts, _open_thinking, _index, %StreamDelta.Thinking{text: ""}),
    do: {parts, :closed}

  defp append_thinking(parts, _open_thinking, index, %StreamDelta.Thinking{} = delta) do
    {[%Content.Thinking{text: delta.text, signature: delta.signature} | parts], {:open, index}}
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
    Event.notify(acc.config.on_event, %Event{
      type: type,
      step: acc.step,
      run_id: acc.config.run_id,
      data: %{text: text}
    })
  end

  defp llm_error(%LlmCall.Error{} = error) do
    %Error{kind: :llm, message: error.message, cause: error}
  end
end
