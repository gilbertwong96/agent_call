# The repeatable baseline for `agent_call`'s own overhead.
#
# Run it with `mix bench`. It measures the four scenarios whose cost is easy to
# regress without noticing, because the regression shows up as a cliff rather
# than a slope:
#
#   * checkpoint digest — dumping once per completed turn, with and without a
#     media source in the transcript;
#   * tool results — rendering a large return value that will be capped anyway;
#   * long transcript — one request and one resume over a transcript that keeps
#     growing across turns;
#   * streamed turn — folding a turn that arrives as many small deltas.
#
# A fixture HTTP server stands in for the provider, so every number is the
# library's own cost around a local socket and not network latency. Numbers are
# medians of `@iterations` timed runs after a warmup; compare two runs of this
# script, not two machines.

defmodule Bench do
  @moduledoc false

  @iterations 5

  def title(text) do
    IO.puts("\n" <> text)
    IO.puts(String.duplicate("-", String.length(text)))
  end

  def row(label, fun, opts \\ []) do
    iterations = Keyword.get(opts, :iterations, @iterations)

    fun.()
    samples = for _ <- 1..iterations, do: elem(:timer.tc(fun), 0)
    samples = Enum.sort(samples)

    median = Enum.at(samples, div(iterations, 2)) / 1000
    min = hd(samples) / 1000

    IO.puts(
      "  " <>
        String.pad_trailing(label, 52) <>
        String.pad_leading(format(median), 10) <>
        String.pad_leading(format(min), 10) <>
        note(opts)
    )
  end

  def header do
    IO.puts(
      "\n  " <>
        String.pad_trailing("scenario", 52) <>
        String.pad_leading("median ms", 10) <> String.pad_leading("min ms", 10) <> "  note"
    )
  end

  defp format(milliseconds) when milliseconds >= 100,
    do: :erlang.float_to_binary(milliseconds, decimals: 0)

  defp format(milliseconds) when milliseconds >= 1,
    do: :erlang.float_to_binary(milliseconds, decimals: 2)

  defp format(milliseconds) when milliseconds >= 0.001,
    do: :erlang.float_to_binary(milliseconds, decimals: 3)

  # Below a microsecond a millisecond figure rounds to zero and hides the
  # difference between "free" and "measured"; report microseconds instead.
  defp format(_milliseconds), do: "<0.001"

  defp note(opts) do
    case Keyword.get(opts, :note) do
      nil -> ""
      text -> "  " <> text
    end
  end
end

defmodule Bench.Data do
  @moduledoc false

  alias LlmCall.{Content, Message, Request}

  @image_bytes 1_000_000

  # Incompressible bytes, so the media source behaves like a photograph rather
  # than a solid colour that any codec could flatten.
  def image do
    %Content.Image{
      source: {:base64, Base.encode64(:crypto.strong_rand_bytes(@image_bytes))},
      media_type: "image/png"
    }
  end

  def text_message(size \\ 200) do
    %Message{role: :user, content: [%Content.Text{text: String.duplicate("a", size)}]}
  end

  # A transcript of `turns` completed turns, shaped like a real conversation:
  # alternating text and tool results, plus one media part when asked.
  def transcript(turns, opts \\ []) do
    media = if Keyword.get(opts, :media, false), do: [image()], else: []

    messages =
      for turn <- 1..turns do
        [
          %Message{role: :user, content: [%Content.Text{text: "turn #{turn}"}]},
          %Message{role: :assistant, content: [%Content.Text{text: String.duplicate("ok ", 100)}]}
        ]
      end
      |> List.flatten()

    case messages do
      [first | rest] -> [%{first | content: first.content ++ media} | rest]
      [] -> []
    end
  end

  def request(tools \\ [], opts \\ []) do
    %Request{
      model: "deepseek-chat",
      messages: Keyword.get(opts, :messages, [text_message()]),
      tools: tools
    }
  end

  def checkpoint(turns, opts \\ []) do
    messages = transcript(turns, opts)

    %AgentCall.Checkpoint{
      version: AgentCall.Checkpoint.version(),
      run_id: "bench",
      request: request(opts[:tools] || [], messages: messages),
      transcript: messages,
      steps: turns,
      tool_calls: turns
    }
  end

  def tools(entries) do
    {:ok, tools, _entries} = AgentCall.Dispatch.map(entries)
    tools
  end

  # Return values a real tool plausibly produces and the caller then caps:
  # a large collection, a wide map, and one oversized binary.
  def large_results do
    [
      {"100k-element list", Enum.map(1..100_000, &"item-#{&1}-payload")},
      {"100k-key map", Map.new(1..100_000, &{&1, String.duplicate("v", 40)})},
      {"50 MiB binary", :binary.copy("x", 50 * 1024 * 1024)}
    ]
  end
end

alias AgentCall.{Checkpoint, Dispatch, Options}
alias Bench.Data
alias LlmCall.{Content, Message}

server = AgentCall.TestHTTPServer.start()
client = AgentCall.TestProvider.for_test()

json = "application/json"

respond = fn body ->
  {:ok, %{status: 200, headers: [{"content-type", json}], body: body}}
end

{:ok, config} = Options.run([])
echo_call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{"text" => "x"}}

IO.puts(
  "agent_call baseline — Elixir #{System.version()}, OTP #{:erlang.system_info(:otp_release)}"
)

# 1 ---------------------------------------------------------------------------
# Dumping a checkpoint once per completed turn. A text transcript should be
# compressed and tiny; a transcript carrying a media source should be written
# as-is, because deflating base64 spends time proportional to the payload.

Bench.title("1. checkpoint digest (one dump per completed turn)")

Bench.header()

for turns <- [1, 5, 20] do
  checkpoints = for turn <- 1..turns, do: Data.checkpoint(turn)

  Bench.row(
    "text transcript, #{turns} turn(s)",
    fn ->
      Enum.each(checkpoints, &Checkpoint.dump/1)
    end,
    note: "#{byte_size(Checkpoint.dump(List.last(checkpoints)))} B"
  )

  Bench.row("text transcript, #{turns} turn(s), no compression", fn ->
    Enum.each(checkpoints, &Checkpoint.dump(&1, compress: false))
  end)

  Bench.row(
    "media transcript, #{turns} turn(s)",
    fn ->
      Enum.each(checkpoints, &Checkpoint.dump/1)
    end,
    note: "#{byte_size(Checkpoint.dump(List.last(checkpoints), compress: false))} B raw"
  )
end

media_checkpoint = Data.checkpoint(1, media: true)
text_checkpoint = Data.checkpoint(1)

Bench.row("plain term_to_binary, media transcript", fn ->
  :erlang.term_to_binary(media_checkpoint)
end)

Bench.row("dump/1, media transcript", fn -> Checkpoint.dump(media_checkpoint) end,
  note: "must stay near the row above"
)

Bench.row("dump/1, text transcript", fn -> Checkpoint.dump(text_checkpoint) end)

Bench.row("load/1, media transcript", fn ->
  {:ok, _} = Checkpoint.load(Checkpoint.dump(media_checkpoint, compress: false))
end)

# 2 ---------------------------------------------------------------------------
# Rendering a tool result that will be capped anyway. The bounded renderer stops
# at the budget; the unbounded one is what it must never come to resemble.

Bench.title("2. tool results (cap is 8 KiB by default)")
Bench.header()

for {label, value} <- Data.large_results() do
  Bench.row(
    "default_format/1 #{label}",
    fn ->
      AgentCall.default_format(value)
    end,
    note: "unbounded, the reference"
  )

  Bench.row("default_format/2 #{label}", fn ->
    AgentCall.default_format(value, config.max_result_bytes)
  end)

  Bench.row("Dispatch.render #{label}", fn ->
    {:ok, _} = Dispatch.render(echo_call, {:ok, value}, config)
  end)
end

Bench.row("Dispatch.render 8 KiB binary", fn ->
  {:ok, _} = Dispatch.render(echo_call, {:ok, String.duplicate("x", 8_192)}, config)
end)

Bench.row(
  "Dispatch.render 8 MiB of 4-byte code points",
  fn ->
    {:ok, big} = Options.run(max_result_bytes: 4 * 1024 * 1024)
    value = String.duplicate("😀", 2_000_000)
    {:ok, _} = Dispatch.render(echo_call, {:ok, value}, big)
  end,
  iterations: 3
)

# 3 ---------------------------------------------------------------------------
# A transcript that grows across turns. Every turn re-validates it and sends it,
# so this is where a redundant walk turns into a cliff.

Bench.title("3. long transcript (one request, one resume)")
Bench.header()

{:ok, _} = Options.run([])

for messages <- [100, 1_000, 3_000] do
  transcript = Data.transcript(div(messages, 2))
  request = Data.request([], messages: transcript)

  AgentCall.TestHTTPServer.reset()
  AgentCall.TestHTTPServer.put_response(respond.(AgentCall.Fixtures.openai_chat_text("done")))

  Bench.row(
    "run/3, #{messages} messages",
    fn ->
      AgentCall.TestHTTPServer.reset()
      AgentCall.TestHTTPServer.put_response(respond.(AgentCall.Fixtures.openai_chat_text("done")))
      {:ok, _} = AgentCall.run(client, request, run_id: "bench")
    end,
    iterations: 3
  )

  Bench.row(
    "Checkpoint.validate_live/1, #{messages}",
    fn ->
      :ok = Checkpoint.validate_live(request)
    end,
    iterations: 3
  )
end

# A pending pause is the resume path: its transcript is validated before the
# re-dispatched call runs.
pending_call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{"text" => "x"}}

for messages <- [100, 1_000, 3_000] do
  transcript =
    Data.transcript(div(messages, 2)) ++ [%Message{role: :assistant, content: [pending_call]}]

  pending = %AgentCall.Pending{
    kind: :approval,
    request: Data.request([AgentCall.TestTools.Echo], messages: transcript),
    approval: %Elixir.ToolCall.Approval.Request{
      id: "approval_1",
      module: AgentCall.TestTools.GatedApproval,
      tool: "echo",
      args: %{"text" => "x"},
      inserted_at: DateTime.utc_now()
    },
    run_id: "bench",
    transcript: transcript,
    results: [nil],
    remaining: [pending_call],
    steps: 1,
    tool_calls: 0
  }

  AgentCall.TestHTTPServer.reset()
  AgentCall.TestHTTPServer.put_response(respond.(AgentCall.Fixtures.openai_chat_text("done")))

  Bench.row(
    "resume/3 preflight + 1 request, #{messages}",
    fn ->
      AgentCall.TestHTTPServer.reset()
      AgentCall.TestHTTPServer.put_response(respond.(AgentCall.Fixtures.openai_chat_text("done")))
      {:ok, _} = AgentCall.resume(client, pending, approval: :granted)
    end,
    iterations: 3
  )
end

# 4 ---------------------------------------------------------------------------
# A streamed turn that arrives as many small deltas. The SSE and JSON layers
# dominate; the fold's own share is what `AgentCall.Stream` owns.

Bench.title("4. streamed turn (1 KiB text deltas)")
Bench.header()

stream_response = fn body ->
  {:ok, %{status: 200, headers: [{"content-type", "text/event-stream"}], body: body}}
end

size_label = fn deltas ->
  mebibytes = deltas * 1024 / (1024 * 1024)
  :erlang.float_to_binary(mebibytes, decimals: 1) <> " MiB"
end

for deltas <- [500, 2_000, 8_000] do
  body =
    AgentCall.Fixtures.openai_chat_text_stream(
      List.duplicate(String.duplicate("z", 1024), deltas)
    )

  AgentCall.TestHTTPServer.reset()
  AgentCall.TestHTTPServer.put_response(stream_response.(body))

  Bench.row(
    "#{deltas} deltas (#{size_label.(deltas)} of text)",
    fn ->
      AgentCall.TestHTTPServer.reset()
      AgentCall.TestHTTPServer.put_response(stream_response.(body))
      {:ok, _} = AgentCall.run(client, Data.request([]), stream: true, run_id: "bench")
    end,
    iterations: 3
  )
end

# 5 ---------------------------------------------------------------------------
# The fixed per-turn cost, so a change can be attributed to the loop rather than
# to the transcript or to a provider response.

Bench.title("5. per-turn overhead (no tool calls)")
Bench.header()

for turns <- [1, 4, 16] do
  responses =
    List.duplicate(respond.(AgentCall.Fixtures.openai_chat_text("done")), turns)

  AgentCall.TestHTTPServer.reset()
  AgentCall.TestHTTPServer.put_responses(responses)

  Bench.row(
    "#{turns} turn(s)",
    fn ->
      AgentCall.TestHTTPServer.reset()
      AgentCall.TestHTTPServer.put_responses(responses)
      {:ok, _} = AgentCall.run(client, Data.request([]), max_steps: turns, run_id: "bench")
    end,
    iterations: 3
  )
end

Bench.row("8 echo calls, max_concurrency 1", fn ->
  {:ok, _} =
    Dispatch.run_calls(
      List.duplicate(echo_call, 8),
      Data.tools([AgentCall.TestTools.Echo]),
      config,
      1
    )
end)

Bench.row("8 echo calls, max_concurrency 4", fn ->
  {:ok, config} = Options.run(max_concurrency: 4)

  {:ok, _} =
    Dispatch.run_calls(
      List.duplicate(echo_call, 8),
      Data.tools([AgentCall.TestTools.Echo]),
      config,
      1
    )
end)

AgentCall.TestHTTPServer.stop(server)

IO.puts("""

  Reading it: compare the same row across two runs of this script. The absolute
  numbers track the machine; a cliff between two rows of one run does not.
  test/agent_call/performance_test.exs holds the assertions — the rows above are
  what to look at when one of them fails.
""")
