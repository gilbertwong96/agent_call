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

  # Median of a few runs, in microseconds. The first run is discarded so a
  # one-off compile or page fault does not become the measurement.
  defp measure(fun, iterations) do
    fun.()
    samples = for _ <- 1..iterations, do: elem(:timer.tc(fun), 0)

    # Sorted in place: `Enum.sort/1` is what Credo flags when a single median is
    # picked, and the list is small enough that the distinction does not matter.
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
      compressed = measure(fn -> :erlang.term_to_binary(record, [:compressed]) end, 3)
      dumped = measure(fn -> Checkpoint.dump(record) end, 3)

      assert dumped < compressed / 10,
             "dump/1 took #{dumped}us against #{compressed}us compressed: the " <>
               "media transcript is being deflated"

      plain = measure(fn -> :erlang.term_to_binary(record) end, 3)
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

      unbounded = measure(fn -> AgentCall.default_format(value) end, 3)
      bounded = measure(fn -> Dispatch.render(call, {:ok, value}, config) end, 3)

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

      unbounded = measure(fn -> AgentCall.default_format(value) end, 3)
      bounded = measure(fn -> Dispatch.render(call(), {:ok, value}, config) end, 3)

      # `inspect/2` still has to see every entry to order them, so this is a
      # ratio and not a constant — but it is a large one, and the unbounded
      # renderer is what happens when the budget stops being threaded through.
      assert bounded < unbounded / 4,
             "bounded #{bounded}us against unbounded #{unbounded}us"
    end

    test "capping a result never validates the whole prefix" do
      call = call()
      cap = 4 * 1024 * 1024
      value = String.duplicate("😀", 2_000_000)
      {:ok, config} = Options.run(max_result_bytes: cap, format_result: fn _ -> value end)

      capped = measure(fn -> Dispatch.render(call, {:ok, :value}, config) end, 3)

      # `String.valid?/1` over the 4 MiB prefix alone costs ~13 ms; only the
      # bytes at the cut decide, so the render must stay well under that.
      assert capped < 5_000,
             "capping took #{capped}us: the whole prefix is being validated"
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

        run_ms = measure(run, 3)
        validated = measure(fn -> :ok = Checkpoint.validate_live(request) end, 3)

        # Validation is one walk of the transcript; the request it precedes is
        # a local socket. A redundant walk in the preflight shows up here as a
        # multiple of the whole run.
        assert validated < run_ms,
               "validating #{messages} messages took #{validated}us against a " <>
                 "#{run_ms}us run: the preflight walks the transcript more than once"
      end
    end

    test "a resume preflight stays linear in the transcript" do
      measure_seconds = fn messages ->
        transcript =
          text_transcript(div(messages, 2)) ++
            [%Message{role: :assistant, content: [pending_call()]}]

        pending = %AgentCall.Pending{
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

        measure(
          fn ->
            AgentCall.TestHTTPServer.reset()

            AgentCall.TestHTTPServer.put_response(
              respond(AgentCall.Fixtures.openai_chat_text("done"))
            )

            {:ok, _} =
              AgentCall.resume(AgentCall.TestProvider.for_test(), pending, approval: :granted)
          end,
          3
        )
      end

      small = measure_seconds.(1_000)
      large = measure_seconds.(3_000)

      assert large < small * 6,
             "3x the transcript cost #{large}us against #{small}us: the resume " <>
               "preflight is superlinear"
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
          3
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
