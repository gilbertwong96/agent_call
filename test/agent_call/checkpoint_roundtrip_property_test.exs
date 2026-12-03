defmodule AgentCall.CheckpointRoundtripPropertyTest do
  @moduledoc """
  Properties for `AgentCall.Checkpoint`'s envelope: what a caller stores and
  what comes back.

  A checkpoint is only useful if the record that loads is the record that was
  dumped. The tests around this file build the records a pause produces; these
  properties say what must hold for *any* record of that shape:

    * `load(dump(record, compress: mode)) == {:ok, record}` for every documented
      compression choice, because the level is not stored in the envelope and a
      caller must not have to remember which one it used;
    * `:auto` chooses for the payload and the choice is invisible — the loaded
      record equals the dumped one either way;
    * payload binaries are opaque: invalid UTF-8, empty and large binaries
      round-trip byte for byte;
    * `load/1` never raises on a corrupted envelope: a flipped byte, a truncated
      binary, or random noise answers `{:error, :invalid}` (or a record, when the
      corruption happens to leave a well-formed one), never an exception;
    * a loaded record dumps again to a record that loads equal, so a store that
      re-encodes on every write does not drift.

  Cases come from a seeded `:rand` state; a failure prints the seed and
  `PROP_SEED=<seed>` reproduces it. `PROP_CASES` overrides the case count.
  """

  use ExUnit.Case, async: true

  alias AgentCall.{Checkpoint, Input, Pending}
  alias Elixir.ToolCall.Approval
  alias LlmCall.{Content, Message, Request, ToolCall, ToolResult, ToolSpec, Usage}

  @compressions [:auto, false, true, 1, 6, 9]
  @inserted_at ~U[2026-12-03 10:00:00Z]
  @default_cases 200

  test "a record round-trips through every compression choice" do
    for_each_case(&record_with_compression/0, fn seed, {record, compress} ->
      dumped = Checkpoint.dump(record, compress: compress)

      assert {:ok, loaded} = Checkpoint.load(dumped),
             "seed #{seed}: load/1 refused a record dumped with #{inspect(compress)}"

      assert loaded == record,
             "seed #{seed}: the record changed through #{inspect(compress)}"

      assert Checkpoint.dump(loaded, compress: compress) |> Checkpoint.load() == {:ok, loaded},
             "seed #{seed}: re-dumping a loaded record drifted"
    end)
  end

  test "load/1 never raises on a corrupted envelope" do
    for_each_case(&corrupted_envelope/0, fn _seed, binary ->
      case Checkpoint.load(binary) do
        {:ok, %Pending{} = record} ->
          assert {:ok, ^record} = Checkpoint.load(Checkpoint.dump(record))

        {:ok, %Checkpoint{} = record} ->
          assert {:ok, ^record} = Checkpoint.load(Checkpoint.dump(record))

        {:error, reason} when reason in [:invalid, :unsupported_version] ->
          :ok
      end
    end)
  end

  defp record_with_compression do
    {record(), Enum.random(@compressions)}
  end

  defp record do
    case :rand.uniform(3) do
      1 -> pending(:approval)
      2 -> pending(:input)
      3 -> checkpoint()
    end
  end

  defp checkpoint do
    %Checkpoint{
      version: 1,
      run_id: run_id(),
      request: request(),
      transcript: messages(),
      usage: usage(),
      steps: :rand.uniform(5),
      tool_calls: :rand.uniform(5)
    }
  end

  defp pending(:approval) do
    %Pending{
      kind: :approval,
      request: request(),
      approval: approval(),
      input: nil,
      run_id: run_id(),
      transcript: messages(),
      results: results(),
      remaining: [tool_call()],
      steps: :rand.uniform(5),
      tool_calls: :rand.uniform(5),
      usage: usage(),
      last_usage: usage()
    }
  end

  defp pending(:input) do
    %Pending{
      kind: :input,
      request: request(),
      approval: nil,
      input: %Input{
        source: :model,
        target: :tool,
        call: tool_call(),
        spec: %ToolSpec{name: "echo", description: "echo", parameters: %{}},
        prompt: %{question: payload()},
        inserted_at: @inserted_at
      },
      run_id: run_id(),
      transcript: messages(),
      results: [],
      remaining: [],
      steps: :rand.uniform(5),
      tool_calls: 0,
      usage: usage(),
      last_usage: nil
    }
  end

  defp approval do
    %Approval.Request{
      id: run_id(),
      module: AgentCall.TestTools.Echo,
      tool: "echo",
      args: %{"text" => payload()},
      reason: :policy,
      context: %{note: payload()},
      inserted_at: @inserted_at
    }
  end

  defp request do
    %Request{
      model: "test",
      messages: messages(),
      tools: tools(),
      system: Enum.random([nil, "be nice", [%Content.Text{text: payload()}]]),
      tool_choice: Enum.random([:auto, :none, :required, {:tool, "echo"}, {:allowed, ["echo"]}]),
      output: :text,
      modalities: [:text],
      reasoning: nil,
      params: %{},
      provider_options: %{},
      stream: Enum.random([true, false])
    }
  end

  defp tools do
    Enum.map(1..:rand.uniform(2), fn _ ->
      %ToolSpec{
        name: "tool_#{:rand.uniform(3)}",
        description: payload(),
        parameters: %{"type" => "object"}
      }
    end)
  end

  defp messages do
    Enum.map(1..:rand.uniform(3), fn _ ->
      %Message{role: Enum.random([:user, :assistant]), content: content()}
    end)
  end

  defp content do
    Enum.map(1..:rand.uniform(2), fn _ ->
      case :rand.uniform(4) do
        1 -> %Content.Text{text: payload()}
        2 -> %Content.Thinking{text: payload(), signature: Enum.random([nil, payload()])}
        3 -> %Content.Image{source: {:base64, payload()}, media_type: "image/png"}
        4 -> %Content.Raw{type: "server_tool_use", data: %{"input" => payload()}}
      end
    end)
  end

  defp results do
    Enum.map(1..:rand.uniform(2), fn _ ->
      if :rand.uniform(3) == 1 do
        nil
      else
        %ToolResult{
          call_id: run_id(),
          name: "echo",
          content: payload(),
          is_error: Enum.random([true, false])
        }
      end
    end)
  end

  defp tool_call do
    %ToolCall{
      id: id(),
      name: "echo",
      arguments: %{"text" => payload()},
      raw_arguments: Enum.random([nil, payload()]),
      arguments_error: nil,
      index: Enum.random([nil, :rand.uniform(3) - 1])
    }
  end

  defp usage do
    if :rand.uniform(3) == 1 do
      nil
    else
      struct(
        LlmCall.Usage,
        Map.new(Map.keys(%Usage{}) -- [:__struct__], fn field ->
          {field, Enum.random([nil, 0, :rand.uniform(1_000)])}
        end)
      )
    end
  end

  defp id do
    if :rand.uniform(3) == 1, do: nil, else: run_id()
  end

  defp run_id, do: "run_#{:rand.uniform(1_000_000)}"

  # Binaries are opaque payloads: empty, ASCII, multi-byte, and bytes that are
  # not UTF-8 at all must all survive the envelope untouched.
  defp payload do
    case :rand.uniform(5) do
      1 -> ""
      2 -> String.duplicate("a", :rand.uniform(200))
      3 -> "héllo wörld"
      4 -> <<0xFF, 0xFE, :rand.uniform(256)>>
      5 -> random_bytes(:rand.uniform(50))
    end
  end

  defp corrupted_envelope do
    binary = Checkpoint.dump(record(), compress: Enum.random([:auto, false]))

    case :rand.uniform(4) do
      1 -> flip_byte(binary)
      2 -> binary_part(binary, 0, :rand.uniform(max(byte_size(binary) - 1, 1)))
      3 -> binary <> random_bytes(:rand.uniform(4))
      4 -> random_bytes(:rand.uniform(40))
    end
  end

  # Drawn from the seeded `:rand` state, not `:crypto`, so the printed seed
  # reproduces the case that failed.
  defp random_bytes(size) do
    for _ <- 1..size, into: <<>>, do: <<:rand.uniform(256) - 1>>
  end

  defp flip_byte(binary) do
    at = :rand.uniform(byte_size(binary)) - 1
    <<before::binary-size(^at), _byte, rest::binary>> = binary
    before <> <<:rand.uniform(256) - 1>> <> rest
  end

  defp for_each_case(generator, fun) do
    seed =
      case System.get_env("PROP_SEED") do
        nil -> :rand.uniform(1_000_000)
        text -> String.to_integer(text)
      end

    :rand.seed(:exsss, {seed, seed + 1, seed + 2})

    for _ <- 1..cases() do
      try do
        fun.(seed, generator.())
      rescue
        error ->
          IO.puts(
            "\nproperty failed with seed #{seed}; rerun with:\n" <>
              "  PROP_SEED=#{seed} mix test #{__ENV__.file}\n"
          )

          reraise error, __STACKTRACE__
      end
    end
  end

  defp cases do
    case System.get_env("PROP_CASES") do
      nil -> @default_cases
      text -> String.to_integer(text)
    end
  end
end
