defmodule AgentCall.PerformanceTest do
  @moduledoc """
  Ratio assertions for the four scenarios `bench/run.exs` measures.

  These do not pin absolute times: a CI runner is not the machine the baseline
  was taken on, and a wall-clock budget would either be uselessly loose or
  flake. Each test instead compares two things measured on the same machine in
  the same run, so the ratio is what carries the meaning:

    * checkpoint digest — a transcript with a media source must not cost more
      than writing the same term uncompressed, because compressing base64 is the
      cliff this guards;
    * tool results — the bounded renderer must stay far below the unbounded one,
      because rendering a value that will be capped is the waste it guards;
    * long transcript — the per-message cost of a resume must stay near the cost
      of the request it sends, because a redundant walk shows up as a multiple;
    * streamed turn — the fold must stay linear in the number of deltas.

  A failure means the shape changed, not that the machine is slow. Run
  `mix bench` and compare the printed rows when one fires.
  """

  use ExUnit.Case, async: false

  alias AgentCall.{Checkpoint, Dispatch, Options}
  alias LlmCall.{Content, Message}

  setup do
    server = AgentCall.TestHTTPServer.start()
    on_exit(fn -> AgentCall.TestHTTPServer.stop(server) end)
    :ok
  end

  # Median of several runs, in microseconds. The first run is discarded so a
  # one-off compile or page fault does not become the measurement.
  #
  # Odd counts throughout: this suite runs while the rest of the project's tests
  # share the scheduler, so a single unlucky sample must not become the result.
  # A median over an odd number of samples is the one that was actually measured,
  # which keeps the ratio honest in both directions.
  defp measure(fun, iterations) when rem(iterations, 2) == 1 do
    fun.()
    samples = for _ <- 1..iterations, do: elem(:timer.tc(fun), 0)
    sorted = samples |> Enum.sort()
    Enum.at(sorted, div(iterations, 2))
  end

  defp text_transcript(turns) do
    for turn <- 1..turns do
      [
        %Message{role: :user, content: [%Content.Text{text: "turn #{turn}"}]},
        %Message{role: :assistant, content: [%Content.Text{text: String.duplicate("ok ", 100)}]}
      ]
    end
    |> List.flatten()
  end

  defp checkpoint(messages, turns) do
    %Checkpoint{
      version: Checkpoint.version(),
      run_id: "perf",
      request: %LlmCall.Request{model: "m", messages: messages, tools: []},
      transcript: messages,
      steps: turns,
      tool_calls: turns
    }
  end

  defp media_checkpoint do
    image = %Content.Image{
      source: {:base64, Base.encode64(:crypto.strong_rand_bytes(1_000_000))},
      media_type: "image/png"
    }

    messages = [
      %Message{role: :user, content: [%Content.Text{text: "look"}, image]} | text_transcript(4)
    ]

    checkpoint(messages, 1)
  end

  describe "checkpoint digest" do
    test "a media transcript is written as fast as the uncompressed term" do
      record = media_checkpoint()

      # `dump/1` must choose the uncompressed encoding here. Compressing this
      # record costs ~66 ms for a 23% saving, so the guard is that it stays in
      # the same order as writing the term at all.
      compressed = measure(fn -> :erlang.term_to_binary(record, [:compressed]) end, 5)
      dumped = measure(fn -> Checkpoint.dump(record) end, 5)

      assert dumped < compressed / 10,
             "dump/1 took #{dumped}us against #{compressed}us compressed: the " <>
               "media transcript is being deflated"

      plain = measure(fn -> :erlang.term_to_binary(record) end, 5)
      assert dumped < plain * 5
    end

    test "a text transcript is still compressed" do
      record = checkpoint(text_transcript(20), 20)

      compressed_size = byte_size(Checkpoint.dump(record))
      plain_size = byte_size(:erlang.term_to_binary(record))

      assert compressed_size < div(plain_size, 4),
             "a text transcript must keep its compression: #{compressed_size} B " <>
               "against #{plain_size} B plain"
    end

    test "both encodings load, so the choice stays invisible to load/1" do
      record = checkpoint(text_transcript(3), 3)

      for opts <- [[], [compress: false], [compress: 1]] do
        assert {:ok, loaded} = Checkpoint.load(Checkpoint.dump(record, opts))
        assert loaded == record
      end
    end
  end

  describe "tool results" do
    test "a bounded render stays far below an unbounded one" do
      {:ok, config} = Options.run([])
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}
      value = Map.new(1..100_000, &{&1, String.duplicate("v", 40)})

      unbounded = measure(fn -> AgentCall.default_format(value) end, 5)
      bounded = measure(fn -> Dispatch.render(call, {:ok, value}, config) end, 5)

      assert bounded < unbounded / 3,
             "render/3 took #{bounded}us against #{unbounded}us unbounded: the " <>
               "result is being formatted in full before it is capped"
    end

    test "a binary result costs the same whatever its size" do
      {:ok, config} = Options.run([])

      # A binary is capped with `binary_part/3`, so the cap — not the value —
      # decides the cost. A renderer that inspected the whole binary first would
      # make the 64 MiB case grow visibly.
      small = :binary.copy("x", 1024 * 1024)
      large = :binary.copy("x", 64 * 1024 * 1024)

      small_us = measure(fn -> Dispatch.render(call(), {:ok, small}, config) end, 3)
      large_us = measure(fn -> Dispatch.render(call(), {:ok, large}, config) end, 3)

      assert large_us < small_us * 8,
             "a 64x larger binary cost #{large_us}us against #{small_us}us"
    end

    test "a bounded render is far cheaper than an unbounded one over a wide map" do
      {:ok, config} = Options.run([])
      value = Map.new(1..400_000, &{&1, String.duplicate("v", 40)})

      unbounded = measure(fn -> AgentCall.default_format(value) end, 5)
      bounded = measure(fn -> Dispatch.render(call(), {:ok, value}, config) end, 3)

      # `inspect/2` still has to see every entry to order them, so this is a
      # ratio and not a constant — but it is a large one, and the unbounded
      # renderer is what happens when the budget stops being threaded through.
      assert bounded < unbounded / 4,
             "bounded #{bounded}us against unbounded #{unbounded}us"
    end

    test "a small cap keeps the UTF-8 check proportional to the cap" do
      call = call()

      # The validator walks what is *sent*. With a small cap on a value far over
      # it, that is the cap and not the value: a renderer returning 8 MiB must
      # not make every tool call pay a walk of 8 MiB.
      value = String.duplicate("😀", 2_000_000)
      {:ok, small} = Options.run(max_result_bytes: 8_192, format_result: fn _ -> value end)

      capped = measure(fn -> Dispatch.render(call, {:ok, :value}, small) end, 5)

      # One walk of 8 KiB is microseconds; one walk of 8 MiB is tens of
      # milliseconds.
      assert capped < 2_000,
             "an 8 KiB cap cost #{capped}us on an 8 MiB value: the check is " <>
               "following the renderer's output instead of the sent text"
    end
  end

  describe "long transcript" do
    test "one request costs the same in run/3 and in a resume preflight" do
      for messages <- [1_000, 3_000] do
        transcript = text_transcript(div(messages, 2))
        request = %LlmCall.Request{model: "m", messages: transcript, tools: []}

        AgentCall.TestHTTPServer.reset()

        AgentCall.TestHTTPServer.put_response(
          respond(AgentCall.Fixtures.openai_chat_text("done"))
        )

        run = fn ->
          AgentCall.TestHTTPServer.reset()

          AgentCall.TestHTTPServer.put_response(
            respond(AgentCall.Fixtures.openai_chat_text("done"))
          )

          {:ok, _} =
            AgentCall.run(AgentCall.TestProvider.for_test(), request, run_id: "perf")
        end

        run_ms = measure(run, 5)
        validated = measure(fn -> :ok = Checkpoint.validate_live(request) end, 5)

        # Validation is one walk of the transcript; the request it precedes is
        # a local socket. A redundant walk in the preflight shows up here as a
        # multiple of the whole run.
        assert validated < run_ms,
               "validating #{messages} messages took #{validated}us against a " <>
                 "#{run_ms}us run: the preflight walks the transcript more than once"
      end
    end

    test "a resume preflight stays linear in the transcript" do
      # The preflight is what a resume does before its request; measuring the
      # whole `resume/3` would bury it under a local HTTP round trip, whose noise
      # is larger than the signal. `Checkpoint.validate/1` is the record walk the
      # preflight runs, so it is what the linearity guard measures.
      pending_for = fn messages ->
        transcript =
          text_transcript(div(messages, 2)) ++
            [%Message{role: :assistant, content: [pending_call()]}]

        %AgentCall.Pending{
          kind: :approval,
          request: %LlmCall.Request{
            model: "m",
            messages: transcript,
            tools: [AgentCall.TestTools.Echo]
          },
          approval: %Elixir.ToolCall.Approval.Request{
            id: "approval_1",
            module: AgentCall.TestTools.GatedApproval,
            tool: "echo",
            args: %{"text" => "x"},
            inserted_at: DateTime.utc_now()
          },
          run_id: "perf",
          transcript: transcript,
          results: [nil],
          remaining: [pending_call()],
          steps: 1,
          tool_calls: 0
        }
      end

      small_pending = pending_for.(1_000)
      large_pending = pending_for.(3_000)

      small = measure(fn -> :ok = Checkpoint.validate(small_pending) end, 5)
      large = measure(fn -> :ok = Checkpoint.validate(large_pending) end, 5)

      assert large < small * 6,
             "3x the transcript cost #{large}us against #{small}us: validating a " <>
               "record is superlinear in its size"
    end
  end

  describe "streamed turn" do
    test "the fold stays linear in the number of deltas" do
      stream = fn deltas ->
        {:ok,
         %{
           status: 200,
           headers: [{"content-type", "text/event-stream"}],
           body:
             AgentCall.Fixtures.openai_chat_text_stream(
               List.duplicate(String.duplicate("z", 1024), deltas)
             )
         }}
      end

      request = %LlmCall.Request{
        model: "m",
        messages: [%Message{role: :user, content: [%Content.Text{text: "hi"}]}],
        tools: []
      }

      measure_stream = fn deltas ->
        measure(
          fn ->
            AgentCall.TestHTTPServer.reset()
            AgentCall.TestHTTPServer.put_response(stream.(deltas))

            {:ok, _} =
              AgentCall.run(AgentCall.TestProvider.for_test(), request,
                stream: true,
                run_id: "perf"
              )
          end,
          5
        )
      end

      small = measure_stream.(2_000)
      large = measure_stream.(8_000)

      assert large < small * 8,
             "4x the deltas cost #{large}us against #{small}us: folding a streamed " <>
               "turn is not linear"
    end
  end

  defp call, do: %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}

  defp pending_call,
    do: %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{"text" => "x"}}

  defp respond(body) do
    {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}
  end
end
