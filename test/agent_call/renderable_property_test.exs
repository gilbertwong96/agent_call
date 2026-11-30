defmodule AgentCall.RenderablePropertyTest do
  @moduledoc """
  A property test for the render chain: `format_result:` -> truncation ->
  UTF-8 check, reached through `Dispatch.render/3` and `Dispatch.render_value/2`.

  The chain has one hard rule, two bounds and one documented exemption, and they
  must hold for *any* renderer output and *any* cap, not only for the cases
  someone thought to write:

    * the text that reaches the model is valid UTF-8, or the call is a `:tool`
      error — never a partial code point, never a silent substitution;
    * a successful result is at most `max_result_bytes:` plus the truncation
      marker, except the placeholder;
    * valid UTF-8 input is never refused, and nothing that fits is altered;
    * a truncated result is a prefix of what the renderer returned — truncation
      cuts, it does not rewrite;
    * `"(no output)"` stands in for output that does not exist, so it is emitted
      whole at any cap and never carries a marker.

  The generator favours the inputs that historically broke this chain: bytes
  that are not UTF-8 at all, four-byte code points straddling the cap, caps that
  fall inside a sequence, and blank results. Without a property-test dependency
  in the project, cases are drawn from a seeded `:rand` state, so a failure
  prints the seed and `PROP_SEED=<seed>` reproduces it exactly.

  `PROP_CASES` overrides the case count; the default runs in about a second.
  """

  use ExUnit.Case, async: true

  alias AgentCall.{Dispatch, Error, Options}
  alias LlmCall.ToolResult

  @marker "\n[truncated]"
  @no_output "(no output)"
  @default_cases 400

  test "any renderer output and any cap yields valid UTF-8 or a :tool error" do
    for_each_case(fn seed, opts ->
      config = config(opts.cap, opts.output)

      case Dispatch.render(call(), {:ok, :value}, config) do
        {:ok, %ToolResult{content: content}} ->
          assert String.valid?(content),
                 "case #{seed}: rendered invalid UTF-8 for a #{opts.shape} output " <>
                   "with cap #{opts.cap}"

          assert_within_cap(content, opts.cap, seed, opts.shape)

          # Accepting invalid renderer output is only correct when the bad bytes
          # were cut away, so the sent text must be a prefix of the value. The
          # placeholder is the one substitution, and it has its own property.
          if content != @no_output do
            assert String.starts_with?(opts.output, strip_marker(content)),
                   "case #{seed}: a #{opts.shape} output was accepted as text that is " <>
                     "not its prefix"
          end

        {:error, %Error{kind: :tool}} ->
          # A refusal must be about text that would have been sent. Valid input
          # is never refused, and neither is invalid input that the cap removes
          # entirely: the model never sees it.
          if String.valid?(opts.output) do
            flunk("case #{seed}: refused valid UTF-8 (#{opts.shape}, cap #{opts.cap})")
          end

          assert byte_size(opts.output) <= opts.cap or
                   not String.valid?(String.slice(opts.output, 0, opts.cap)),
                 "case #{seed}: refused a #{opts.shape} value whose first " <>
                   "#{opts.cap} B are already valid"
      end
    end)
  end

  test "the rendered size follows the cap, never the renderer's output size" do
    # Same shapes, fixed caps: a regression that rendered in full before capping
    # would still satisfy the invariants above, so the bound is checked across
    # caps that straddle a code point.
    for_each_case(
      fn seed, opts ->
        config = config(opts.cap, opts.output)

        case Dispatch.render(call(), {:ok, :value}, config) do
          {:ok, %ToolResult{content: content}} ->
            assert_within_cap(content, opts.cap, seed, opts.shape)

          {:error, _error} ->
            :ok
        end
      end,
      caps: [0, 1, 7, 64, 4_096, 65_536]
    )
  end

  test "the turn-answer path holds the same rule" do
    for_each_case(fn seed, opts ->
      case Dispatch.render_value(:answer, config(opts.cap, opts.output)) do
        {:ok, content} ->
          assert String.valid?(content), "case #{seed}: render_value kept invalid UTF-8"
          assert_within_cap(content, opts.cap, seed, opts.shape)

        {:error, %Error{kind: :tool}} ->
          refute String.valid?(opts.output),
                 "case #{seed}: render_value refused valid UTF-8"
      end
    end)
  end

  test "text that fits is emitted unchanged" do
    for_each_case(fn seed, opts ->
      if String.valid?(opts.output) and byte_size(opts.output) <= opts.cap do
        config = config(opts.cap, opts.output)

        assert {:ok, %ToolResult{content: content}} =
                 Dispatch.render(call(), {:ok, :value}, config)

        expected = if String.trim(opts.output) == "", do: @no_output, else: opts.output

        assert content == expected,
               "case #{seed}: a #{byte_size(opts.output)} B result under cap #{opts.cap} changed"
      end
    end)
  end

  test "the (no output) placeholder is emitted whole, whatever the cap" do
    # The single documented exemption from the size bound, stated on its own:
    # the placeholder is not output, so there is nothing past it to cut, and a
    # marker would be a lie about what the model is reading.
    for_each_case(fn seed, opts ->
      if String.valid?(opts.output) and String.trim(opts.output) == "" do
        config = config(opts.cap, opts.output)

        assert {:ok, %ToolResult{content: content}} =
                 Dispatch.render(call(), {:ok, :value}, config)

        assert content == @no_output,
               "case #{seed}: a blank result under cap #{opts.cap} produced #{inspect(content)}"
      end
    end)
  end

  test "a truncated result is a prefix of what the renderer returned" do
    # Truncation cuts; it never rewrites. A result that is not a prefix means the
    # text was substituted. Blank input is excluded because it becomes the
    # placeholder, which is covered above.
    for_each_case(fn seed, opts ->
      if String.valid?(opts.output) and byte_size(opts.output) > opts.cap and
           String.trim(opts.output) != "" do
        config = config(opts.cap, opts.output)

        assert {:ok, %ToolResult{content: content}} =
                 Dispatch.render(call(), {:ok, :value}, config)

        assert String.ends_with?(content, @marker)

        cut = binary_part(content, 0, byte_size(content) - byte_size(@marker))

        assert String.starts_with?(opts.output, cut),
               "case #{seed}: the #{byte_size(cut)} B prefix is not a prefix of the output"
      end
    end)
  end

  defp strip_marker(content) do
    if String.ends_with?(content, @marker) do
      binary_part(content, 0, byte_size(content) - byte_size(@marker))
    else
      content
    end
  end

  # The chain has a second entry point: a *value* with no renderer, which goes
  # through `AgentCall.default_format/2`. It has its own way of mishandling
  # invalid bytes, so it needs its own property.
  test "any value and any cap through the default renderer holds the same rule" do
    for_each_case(fn seed, opts ->
      config = default_config(opts.cap)

      case Dispatch.render(call(), {:ok, opts.value}, config) do
        {:ok, %ToolResult{content: content}} ->
          assert String.valid?(content),
                 "case #{seed}: the default renderer produced invalid UTF-8 from a " <>
                   "#{opts.shape} value with cap #{opts.cap}"

          assert_within_cap(content, opts.cap, seed, opts.shape)

        {:error, %Error{kind: :tool}} ->
          # A refusal is correct exactly when the value's own text is not UTF-8:
          # a raw binary is passed through uncut, so invalid bytes are refused
          # rather than repaired or silently dropped. Anything else goes through
          # `inspect/1`, which escapes whatever it is given.
          refute renderable_text?(opts.value),
                 "case #{seed}: refused a #{opts.shape} value whose text is valid UTF-8"
      end
    end)
  end

  test "the default renderer never discards a value's text" do
    # The failure this pins: backing off until the prefix validates reaches `""`
    # for bytes that are never UTF-8, so a large result becomes empty text and
    # every other invariant still holds. The text a value carries has to survive.
    for_each_case(fn seed, opts ->
      case Dispatch.render(call(), {:ok, opts.value}, default_config(opts.cap)) do
        {:ok, %ToolResult{content: content}} ->
          # Only a value whose own text is blank may become the placeholder; any
          # other value with text must keep some of it.
          if renderable_text?(opts.value) and String.trim(rendered(opts.value)) != "" do
            refute content in ["", @no_output],
                   "case #{seed}: a #{opts.shape} value with non-blank text rendered " <>
                     "as #{inspect(content)}"
          end

        {:error, _error} ->
          :ok
      end
    end)
  end

  test "the error-reason path holds the same rule" do
    # `render/3` has four entry points and the properties above reach one. A
    # reason is rendered with `inspect/1`, so it is valid by construction — but
    # "by construction" is what the chain's other bugs also assumed, so it is
    # checked rather than trusted.
    for_each_case(fn seed, opts ->
      config = config(opts.cap, opts.output)

      case Dispatch.render(call(), {:error, opts.value}, config) do
        {:ok, %ToolResult{content: content, is_error: true}} ->
          assert String.valid?(content),
                 "case #{seed}: the error path produced invalid UTF-8 from a " <>
                   "#{opts.shape} reason with cap #{opts.cap}"

          assert_within_cap(content, opts.cap, seed, opts.shape)

        other ->
          flunk(
            "case #{seed}: the error path did not return an is_error result: #{inspect(other)}"
          )
      end
    end)
  end

  test "the invalid-arguments path holds the same rule" do
    for_each_case(fn seed, opts ->
      call = %LlmCall.ToolCall{
        id: "call_1",
        name: "echo",
        arguments_error: {:invalid_json, opts.output}
      }

      config = config(opts.cap, opts.output)

      assert {:ok, %ToolResult{content: content, is_error: true}} =
               Dispatch.render(call, :not_invoked, config)

      assert String.valid?(content),
             "case #{seed}: the invalid-arguments path produced invalid UTF-8 from a " <>
               "#{opts.shape} payload with cap #{opts.cap}"

      assert_within_cap(content, opts.cap, seed, opts.shape)
    end)
  end

  test "the input-cancellation path holds the same rule" do
    # The only render entry point that returns a bare `ToolResult`: it has no
    # renderer, so it cannot fail. It still puts text in front of the model.
    for_each_case(fn seed, opts ->
      config = config(opts.cap, opts.output)
      result = Dispatch.render_cancel(call(), opts.value, config)

      assert String.valid?(result.content),
             "case #{seed}: the cancellation path produced invalid UTF-8 from a " <>
               "#{opts.shape} reason with cap #{opts.cap}"

      assert result.is_error
      assert_within_cap(result.content, opts.cap, seed, opts.shape)
    end)
  end

  test "the no-runner and hallucinated-name paths hold the same rule" do
    # These two build their own text instead of taking a renderer's, so they are
    # the paths where nothing a caller supplies reaches the chain. They go
    # through `run_calls/4`, which is where the dispatch map is consulted; the
    # point is that they are capped and checked like everything else.
    for_each_case(fn seed, opts ->
      {:ok, tools, _entries} = Dispatch.map([%LlmCall.ToolSpec{name: "declared"}])
      {:ok, config} = Options.run(max_result_bytes: opts.cap)

      calls = [
        %LlmCall.ToolCall{id: "call_1", name: "absent", arguments: %{}},
        %LlmCall.ToolCall{id: "call_2", name: "declared", arguments: %{}}
      ]

      assert {:ok, results} = Dispatch.run_calls(calls, tools, config, 1)

      for result <- results do
        assert String.valid?(result.content),
               "case #{seed}: #{result.name} rendered invalid UTF-8 at cap #{opts.cap}"

        assert result.is_error
        assert_within_cap(result.content, opts.cap, seed, opts.shape)
      end
    end)
  end

  test "a renderer that returns the internal sentinel is a non-binary return" do
    # `:invalid_utf8` is this module's private signal, not part of the renderer
    # contract: a caller returning it is returning a non-binary, which the
    # non-binary rule already covers.
    call = call()

    for renderer <- [fn _value -> :invalid_utf8 end, fn _value, _max -> :invalid_utf8 end] do
      {:ok, config} = Options.run(format_result: renderer)

      assert {:error, %Error{kind: :tool, message: message}} =
               Dispatch.render(call, {:ok, :value}, config)

      assert message =~ "must return a binary"
    end
  end

  # What the default renderer is expected to hand back as text. A bare binary is
  # the value itself, so its bytes have to be UTF-8; anything else goes through
  # `inspect/1`, which always produces valid UTF-8 no matter what it contains.
  # The two cases are decided at the top level, which is why this does not
  # recurse: a bad binary nested in a map is escaped by `inspect/1` and is fine.
  defp renderable_text?(value) when is_binary(value), do: String.valid?(value)
  defp renderable_text?(_value), do: true

  defp rendered(value) when is_binary(value), do: value
  defp rendered(value), do: inspect(value, limit: :infinity, printable_limit: :infinity)

  defp default_config(cap) do
    {:ok, config} = Options.run(max_result_bytes: cap)
    config
  end

  defp assert_within_cap(@no_output, _cap, _seed, _shape), do: :ok

  defp assert_within_cap(content, cap, seed, shape) do
    assert byte_size(content) <= cap + byte_size(@marker),
           "case #{seed}: #{byte_size(content)} B from a #{shape} output exceeds " <>
             "cap #{cap} plus the marker"
  end

  defp call, do: %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}

  defp config(cap, output) do
    {:ok, config} = Options.run(max_result_bytes: cap, format_result: fn _value -> output end)
    config
  end

  # Runs the property over generated cases, printing the seed on failure so the
  # run can be reproduced with `PROP_SEED`.
  defp for_each_case(fun, opts \\ []) do
    cases = Keyword.get(opts, :cases, cases())
    caps = Keyword.get(opts, :caps)

    seed =
      case System.get_env("PROP_SEED") do
        nil -> :rand.uniform(1_000_000)
        text -> String.to_integer(text)
      end

    :rand.seed(:exsss, {seed, seed + 1, seed + 2})

    for _ <- 1..cases do
      output = output()
      cap = if caps, do: Enum.random(caps), else: cap()

      try do
        fun.(seed, %{
          output: output,
          value: value(),
          cap: cap,
          shape: describe(output)
        })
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

  # Caps that land inside sequences of every width, plus the documented edges.
  defp cap do
    Enum.random([
      0,
      1,
      2,
      3,
      4,
      5,
      7,
      8,
      9,
      10,
      11,
      12,
      15,
      16,
      31,
      32,
      63,
      64,
      100,
      1_024,
      8_192,
      65_536,
      :rand.uniform(200),
      :rand.uniform(2_000)
    ])
  end

  # Drawn from the shapes that historically broke this chain, each next to the
  # failure it probes: bytes that are not UTF-8 at all, valid text of every code
  # point width so a cap lands inside a sequence, blank results whose length
  # straddles the placeholder, and a valid prefix behind an invalid tail.
  @shapes [
    {:random_bytes, nil},
    {:repeat, {<<0xFF>>, 2_000}},
    {:repeat, {<<0xFF, 0x41>>, 1_000}},
    {:repeat, {"a", 2_000}},
    {:repeat, {"é", 500}},
    {:repeat, {"€", 400}},
    {:repeat, {"😀", 300}},
    {:mixed, 400},
    {:blank, 3},
    {:blank, 40},
    {:tail, 4_000}
  ]

  defp output do
    case pick(@shapes) do
      {:random_bytes, _} -> :crypto.strong_rand_bytes(:rand.uniform(64))
      {:repeat, {text, max}} -> repeat(text, max)
      {:mixed, max} -> repeat(pick(["a", "é", "€", "😀", "𝄞"]), max)
      {:blank, max} -> blank(max)
      {:tail, max} -> repeat(pick(["a", "😀"]), max) <> <<0xFF>>
    end
  end

  defp repeat(text, max), do: String.duplicate(text, :rand.uniform(max))

  defp blank(max), do: repeat(pick([" ", "\n", "\t", "\r"]), max)

  # Values for the default renderer: raw terms, including the binaries it has to
  # decide about. Only a bare binary carries its bytes through uncut, which is
  # why the property's expectation depends on the top-level shape.
  defp value do
    binary = output()

    case :rand.uniform(6) do
      1 -> binary
      2 -> %{key: binary}
      3 -> [binary, :atom, 1]
      4 -> {binary, binary}
      5 -> %{nested: [%{deep: binary}]}
      6 -> Enum.to_list(1..:rand.uniform(200))
    end
  end

  defp pick(list), do: Enum.at(list, :rand.uniform(length(list)) - 1)

  defp describe(binary) do
    cond do
      not String.valid?(binary) -> "invalid UTF-8"
      String.trim(binary) == "" -> "whitespace-only"
      true -> "#{byte_size(binary)} B UTF-8"
    end
  end
end
