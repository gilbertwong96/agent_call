defmodule AgentCall.Stream do
  @moduledoc """
  Folds one streamed model turn into the response `LlmCall.complete/3` would
  return for the same provider content.

  With `stream: true` the loop reads each turn with `LlmCall.stream/3`; this
  module owns the parts `LlmCall.StreamAssembler` does not (design §13): text,
  thinking with its signature and id, `Content.Raw` blocks, usage and the stop reason.
  The assembler supplies only the tool calls, built with the client's resolved
  JSON module so streamed arguments decode exactly as they do over
  `complete/3`, and `finish/1` closes any call still open when the stream ends.

  A thinking delta joins the block it opened only while that block is open; any
  other stream event closes it. A second thinking block therefore appends a new
  `Content.Thinking{}` and its signature and id join that block, even when
  another part sits between the two.

  Text and thinking are reported as `:text_delta` / `:thinking_delta` events as
  they arrive; `:step_finished` is the loop's and follows `finish/1`. `id` and
  `model` come from the `%StreamDelta.MessageStart{}` the codec emitted, so they
  are `nil` for a codec that announced no identity (Bedrock Converse, or OpenAI
  Chat and Gemini, which emit no `:message_start` at all). `raw` stays `nil`:
  a stream has no single provider payload to keep. `usage` and `stop_reason`
  come from the stream's own events rather than being synthesized. Text and thinking keep provider order; tool calls are
  assembled after them in index order, so an interleaved provider turn has a
  different part order from `complete/3`.

  A stream that fails while it is read — including one that ends without its
  protocol terminator — is an `:llm` error carrying the `%LlmCall.Error{}` in
  `cause`; no response is invented for it.

  `provider_on_event:` is forwarded to `LlmCall.stream/3` as its `on_event:`, so
  it sees every event before the fold below. `Options` isolates it, and it cannot
  change what this module assembles.

  A `cancel_when:` policy that asks to stop while the turn is being read halts
  the fold, which closes the connection (`LlmCall.Stream` guarantees that for a
  halting reducer and skips `finish_stream/2`). The turn answers with what
  arrived: `assemble_truncated/1` drops every tool call, including ones the
  assembler had already closed, every thinking block the turn's codec would
  reject on replay, and a trailing thinking block carrying a provider id,
  because a transcript replayed with a dangling `tool_use` or an unreplayable
  thinking block is rejected by the provider that produced it. `stop_reason`
  stays `:unknown` and `usage` is whatever the stream had reported, which for
  most providers is `nil`: the counters arrive at the end of a turn.
  """

  alias AgentCall.{Cancel, Error, Event, Options, Telemetry}
  alias LlmCall.{Client, Content, Request, Response, StreamAssembler, StreamDelta, StreamEvent}
  alias LlmCall.ToolCall

  # The events a `cancel_when:` policy sees: token boundaries, not structural
  # ones, so a policy that answers `:cont` costs one call per token.
  @cancel_events [:text_delta, :thinking_delta, :tool_call_delta]

  # What a truncated turn needs to keep a `Content.Thinking` part per codec:
  # its text (Chat and Gemini encode an unsigned thought), its signature
  # (Anthropic), its id (Responses), or nothing (Converse refuses the part).
  @thinking_replay %{
    LlmCall.Dialect.OpenAI.Chat => :text,
    LlmCall.Dialect.Gemini.GenerateContent => :text,
    LlmCall.Dialect.Gemini.Interactions => :text,
    LlmCall.Dialect.Anthropic.Messages => :signature,
    LlmCall.Dialect.OpenAI.Responses => :id,
    LlmCall.Dialect.Bedrock.Converse => :never
  }

  @doc """
  Reads `request` as a stream and returns the turn's response.

  `step` is the model turn the read belongs to; the delta events carry it.

  A turn the `cancel_when:` policy stopped returns `{:cancel, response, reason}`
  where `response` is truncated as described above; the caller decides what a
  truncated turn means for its transcript.
  """
  @spec run(Client.t(), Request.t(), Options.t(), pos_integer()) ::
          {:ok, Response.t()} | {:cancel, Response.t(), term()} | {:error, Error.t()}
  def run(%Client{} = client, %Request{} = request, %Options{} = config, step)
      when is_integer(step) do
    Telemetry.stream(config, step, fn -> read(client, request, config, step) end)
  rescue
    # An `Enumerable` cannot return a tagged error, so a stream that fails after
    # `stream/3` returned raises. Both reading modes report the same outcome type.
    error in LlmCall.HTTP.Error -> {:error, llm_error(LlmCall.HTTP.Error.error(error))}
  end

  defp read(client, request, config, step) do
    case LlmCall.stream(client, request, Options.stream_options(config)) do
      {:ok, %LlmCall.Stream{} = stream} ->
        fold(stream, initial(client, request, config, step))

      {:error, %LlmCall.Error{} = error} ->
        {:error, llm_error(error)}
    end
  end

  # The assembler is the only part of the response that needs client state: the
  # decoder its fragments are read with. `halt` records a policy stop, and
  # `progress` is what the policy sees without walking the parts it counts.
  defp initial(client, request, config, step) do
    %{
      config: config,
      step: step,
      request: request,
      # What the truncated turn can replay; `LlmCall.stream` selected this same
      # codec from the client and options.
      codec: resolve_codec(client, config),
      # What the provider announced before its first delta. A codec that cannot
      # know it emits the delta with both fields nil, so they stay nil here.
      id: nil,
      model: nil,
      halt: nil,
      progress: %{text_bytes: 0, thinking_bytes: 0, tool_calls: 0},
      assembler: StreamAssembler.new(json_decoder: &LlmCall.JSON.decode(client.config.json, &1)),
      parts: [],
      calls: [],
      # The thinking block a `:thinking_delta` may still extend. Any other
      # stream event closes it, so a later block starts a new `Content.Thinking`
      # instead of inheriting the previous block's signature or id.
      open_thinking: :closed,
      usage: nil,
      # The response type uses `:unknown` for a stop reason the provider did not
      # report, so that is where the fold starts; a terminal delta replaces it.
      stop_reason: :unknown
    }
  end

  defp resolve_codec(client, %Options{codec: codec}), do: Client.codec(client, codec || :chat)

  defp fold(stream, acc) do
    stream
    |> Enum.reduce_while(acc, &fold_event/2)
    |> close()
  end

  # `halt` is tagged, not the bare payload: a policy may cancel with `nil` (or
  # with anything else) as its reason, so an untagged field cannot tell "no stop"
  # from "stopped for nil" or a cancel from the policy's own error.
  defp close(%{halt: nil} = acc), do: {:ok, assemble(acc)}
  defp close(%{halt: {:error, error}}), do: {:error, error}
  defp close(%{halt: {:cancel, reason}} = acc), do: {:cancel, assemble_truncated(acc), reason}

  defp assemble(acc) do
    {:ok, _assembler, calls} = StreamAssembler.finish(acc.assembler)

    %Response{
      id: acc.id,
      model: acc.model,
      content: Enum.reverse(acc.parts) ++ assembled_calls(acc.calls ++ calls),
      stop_reason: acc.stop_reason,
      usage: acc.usage
    }
  end

  # The assembler is never finished here: a halted read has no turn to close.
  # What survives is what the selected codec accepts without the rest of the
  # turn — text and thinking its wire can replay. `acc.parts` is newest-first, so
  # a trailing id-bearing thinking block is at the head and is dropped: OpenAI
  # Responses refuses a reasoning item with no message or tool call after it.
  defp assemble_truncated(acc) do
    content =
      acc.parts
      |> Enum.filter(&replayable?(&1, acc.codec))
      |> drop_trailing_reasoning()
      |> Enum.reverse()

    %Response{
      id: acc.id,
      model: acc.model,
      content: content,
      stop_reason: :unknown,
      usage: acc.usage
    }
  end

  defp drop_trailing_reasoning([%Content.Thinking{id: id} | rest]) when is_binary(id),
    do: drop_trailing_reasoning(rest)

  defp drop_trailing_reasoning(parts), do: parts

  defp replayable?(%Content.Text{text: text}, _codec), do: text != ""

  defp replayable?(%Content.Thinking{} = thinking, codec),
    do: thinking_replayable?(thinking, codec)

  defp replayable?(_part, _codec), do: false

  defp thinking_replayable?(%Content.Thinking{} = thinking, codec) do
    case Map.get(@thinking_replay, codec) do
      :text -> thinking.text != ""
      :signature -> is_binary(thinking.signature)
      :id -> is_binary(thinking.id)
      :never -> false
      nil -> is_binary(thinking.signature) or is_binary(thinking.id)
    end
  end

  # The policy is consulted on token boundaries only, after the delta is folded,
  # so the counters it sees describe exactly the content the truncated turn keeps.
  defp fold_event(%StreamEvent{} = event, acc) do
    acc = count(event, apply_event(event, acc))
    cancel(acc, event)
  end

  defp cancel(%{config: %{cancel_when: nil}} = acc, %StreamEvent{}), do: {:cont, acc}

  defp cancel(acc, %StreamEvent{type: type} = event) when type in @cancel_events do
    case Cancel.decide(acc.config.cancel_when, stream_info(acc, event)) do
      :cont -> {:cont, acc}
      {:cancel, reason} -> {:halt, %{acc | halt: {:cancel, reason}}}
      {:error, %Error{} = error} -> {:halt, %{acc | halt: {:error, error}}}
    end
  end

  defp cancel(acc, %StreamEvent{}), do: {:cont, acc}

  defp stream_info(acc, %StreamEvent{type: type} = event) do
    %{
      phase: :stream,
      step: acc.step,
      max_steps: acc.config.max_steps,
      usage: acc.usage,
      request: acc.request,
      messages: acc.request.messages,
      calls: nil,
      stream: Map.put(acc.progress, :event, type) |> Map.put(:delta, event_delta(event))
    }
  end

  defp event_delta(%StreamEvent{delta: %StreamDelta.Text{text: text}}), do: text
  defp event_delta(%StreamEvent{delta: %StreamDelta.Thinking{text: text}}), do: text
  defp event_delta(%StreamEvent{delta: %StreamDelta.ToolCall{arguments: args}}), do: args

  defp count(%StreamEvent{type: :text_delta, delta: %StreamDelta.Text{text: text}}, acc),
    do: add_bytes(acc, :text_bytes, text)

  defp count(%StreamEvent{type: :thinking_delta, delta: %StreamDelta.Thinking{text: text}}, acc),
    do: add_bytes(acc, :thinking_bytes, text)

  defp count(%StreamEvent{type: :tool_call_start}, acc),
    do: update_progress(acc, :tool_calls, 1)

  defp count(%StreamEvent{}, acc), do: acc

  defp add_bytes(acc, key, text), do: update_progress(acc, key, byte_size(text))

  defp update_progress(acc, key, increment) do
    %{acc | progress: Map.update!(acc.progress, key, &(&1 + increment))}
  end

  defp apply_event(%StreamEvent{type: :text_delta, delta: %StreamDelta.Text{text: text}}, acc) do
    notify(acc, :text_delta, text)
    %{acc | parts: append_text(acc.parts, text), open_thinking: :closed}
  end

  # A signature arrives in its own delta, with no text of its own. It is joined
  # to the block it signs: a provider rejects a thinking block replayed without
  # its signature, so dropping it would make the turn unreplayable (§13). The
  # provider's id is merged the same way, because OpenAI Responses refuses a
  # reasoning item without it. The block is keyed by the event index and stays
  # open only across consecutive thinking deltas, so a block after another
  # content part cannot absorb this one's text, signature or id.
  defp apply_event(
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

  defp apply_event(%StreamEvent{type: :message_delta, delta: %StreamDelta.Raw{data: data}}, acc) do
    %{
      acc
      | parts: [%Content.Raw{type: raw_type(data), data: data} | acc.parts],
        open_thinking: :closed
    }
  end

  # `usage` and `stop_reason` are whatever the provider's own events reported;
  # a delta that reports neither changes neither.
  defp apply_event(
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

  defp apply_event(
         %StreamEvent{type: :message_start, delta: %StreamDelta.MessageStart{} = delta},
         acc
       ) do
    %{acc | id: delta.id, model: delta.model, open_thinking: :closed}
  end

  # Everything else belongs to the assembler: content boundaries, tool-call
  # fragments, and the stop events that let it finalize the calls they close.
  # Every one of them also closes an open thinking block.
  defp apply_event(%StreamEvent{} = event, acc) do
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
  # the block is still the most recent part. An empty-text delta (a bare
  # signature or id) with no block to join is dropped rather than attached to an
  # earlier block: an empty thinking part would report a block the provider
  # never sent, and a signature or id attached to the wrong block makes the
  # transcript unreplayable.
  # The block a delta extends is in the clause head because `{:open, index}` and a
  # `Content.Thinking` head always travel together: every other event closes the
  # block, so a delta that finds `{:open, index}` with another part in front is
  # not a state the fold can reach.
  defp append_thinking(
         [%Content.Thinking{} = block | rest],
         {:open, index},
         index,
         %StreamDelta.Thinking{} = delta
       ) do
    block = %{
      block
      | text: block.text <> delta.text,
        signature: delta.signature || block.signature,
        id: delta.id || block.id
    }

    {[block | rest], {:open, index}}
  end

  defp append_thinking(parts, _open_thinking, _index, %StreamDelta.Thinking{text: ""}),
    do: {parts, :closed}

  defp append_thinking(parts, _open_thinking, index, %StreamDelta.Thinking{} = delta) do
    {[%Content.Thinking{text: delta.text, signature: delta.signature, id: delta.id} | parts],
     {:open, index}}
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
