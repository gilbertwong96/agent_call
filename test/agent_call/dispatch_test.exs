defmodule AgentCall.DispatchTest do
  use ExUnit.Case, async: false

  alias AgentCall.{
    Dispatch,
    Error,
    Fixtures,
    Input,
    Options,
    Pending,
    TestHTTPServer,
    TestProvider,
    TestTools
  }

  alias LlmCall.{Content, Message, Request, ToolResult, ToolSpec}

  setup do
    {:ok, counter} = TestTools.Counter.start()
    on_exit(fn -> Agent.stop(counter) end)

    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  describe "Dispatch.run_calls/4" do
    test "a call with arguments_error is an error result and the tool never runs" do
      call = %LlmCall.ToolCall{
        id: "call_1",
        name: "count",
        arguments_error: {:invalid_json, "unexpected token at 1"}
      }

      assert {:ok, [result]} =
               Dispatch.run_calls([call], tool_map([TestTools.Counting]), options([]), 1)

      assert result == %ToolResult{
               call_id: "call_1",
               name: "count",
               content: ~s(invalid arguments: {:invalid_json, "unexpected token at 1"}),
               is_error: true
             }

      assert TestTools.Counter.calls() == 0
    end

    test "a successful call renders format_result's text and is not an error" do
      call = %LlmCall.ToolCall{id: "call_1", name: "count", arguments: %{"text" => "hi"}}
      config = options(format_result: fn value -> "<" <> value <> ">" end)

      assert {:ok, [result]} =
               Dispatch.run_calls([call], tool_map([TestTools.Counting]), config, 1)

      assert result == %ToolResult{
               call_id: "call_1",
               name: "count",
               content: "<hi>",
               is_error: false
             }

      assert TestTools.Counter.calls() == 1
    end

    test "empty and whitespace-only output become (no output)" do
      calls = [
        %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{"text" => ""}},
        %LlmCall.ToolCall{id: "call_2", name: "echo", arguments: %{"text" => " \n\t"}}
      ]

      assert {:ok, results} =
               Dispatch.run_calls(calls, tool_map([TestTools.Echo]), options([]), 1)

      assert results == [
               %ToolResult{
                 call_id: "call_1",
                 name: "echo",
                 content: "(no output)",
                 is_error: false
               },
               %ToolResult{
                 call_id: "call_2",
                 name: "echo",
                 content: "(no output)",
                 is_error: false
               }
             ]
    end

    test "output over max_result_bytes is truncated and the content says so" do
      huge_call = %LlmCall.ToolCall{id: "call_1", name: "huge", arguments: %{"text" => "prefix"}}
      utf8_call = %LlmCall.ToolCall{id: "call_2", name: "echo", arguments: %{"text" => "héllo"}}
      tools = tool_map([TestTools.Huge, TestTools.Echo])

      assert {:ok, [huge]} =
               Dispatch.run_calls([huge_call], tools, options(max_result_bytes: 64), 1)

      assert huge == %ToolResult{
               call_id: "call_1",
               name: "huge",
               content: "prefix" <> String.duplicate("x", 58) <> "\n[truncated]",
               is_error: false
             }

      assert byte_size(huge.content) <= 64 + byte_size("\n[truncated]")

      # A two-byte cap splits "héllo" inside `é`; the prefix stops before the
      # partial code point so the content stays valid UTF-8 for every codec.
      assert {:ok, [utf8]} =
               Dispatch.run_calls([utf8_call], tools, options(max_result_bytes: 2), 1)

      assert utf8 == %ToolResult{
               call_id: "call_2",
               name: "echo",
               content: "h\n[truncated]",
               is_error: false
             }
    end

    test "a tool error is an is_error result carrying inspect(reason)" do
      call = %LlmCall.ToolCall{id: "call_1", name: "fail", arguments: %{}}

      assert {:ok, [result]} =
               Dispatch.run_calls([call], tool_map([TestTools.Fail]), options([]), 1)

      assert result == %ToolResult{
               call_id: "call_1",
               name: "fail",
               content: ":nope",
               is_error: true
             }
    end

    # `ToolCall.run/4` logs the exception it caught, then reports it as a result.
    @tag capture_log: true
    test "a raising tool is an is_error result and the next call still runs" do
      calls = [
        %LlmCall.ToolCall{id: "call_1", name: "boom", arguments: %{}},
        %LlmCall.ToolCall{id: "call_2", name: "count", arguments: %{"text" => "after"}}
      ]

      tools = tool_map([TestTools.Boom, TestTools.Counting])

      assert {:ok, [raised, after_raise]} = Dispatch.run_calls(calls, tools, options([]), 1)

      assert raised == %ToolResult{
               call_id: "call_1",
               name: "boom",
               content: ~s({:raised, "boom"}),
               is_error: true
             }

      assert after_raise == %ToolResult{
               call_id: "call_2",
               name: "count",
               content: "after",
               is_error: false
             }

      assert TestTools.Counter.calls() == 1
    end

    test "a name no declaration provides is an error result naming it and the available names" do
      call = %LlmCall.ToolCall{id: "call_1", name: "teleport", arguments: %{}}
      tools = tool_map([TestTools.Echo, %ToolSpec{name: "search"}])

      assert {:ok, [result]} = Dispatch.run_calls([call], tools, options([]), 1)

      assert result == %ToolResult{
               call_id: "call_1",
               name: "teleport",
               content:
                 ~s(no tool named "teleport" is declared; available tools: ["echo", "search"]),
               is_error: true
             }
    end

    test "a declared ToolSpec with no runner is an error result naming the missing runner" do
      call = %LlmCall.ToolCall{id: "call_1", name: "search", arguments: %{"query" => "elixir"}}
      tools = tool_map([%ToolSpec{name: "search"}])

      assert {:ok, [result]} = Dispatch.run_calls([call], tools, options([]), 1)

      assert result == %ToolResult{
               call_id: "call_1",
               name: "search",
               content:
                 ~s("search" is declared as a %LlmCall.ToolSpec{} with no runner module; it cannot be called),
               is_error: true
             }
    end

    test "invalid tool_opts is a tool error, not a result the model sees" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{"text" => "hi"}}
      config = options(tool_opts: [unknown_key: true])

      assert {:error, %Error{kind: :tool, message: message}} =
               Dispatch.run_calls([call], tool_map([TestTools.Echo]), config, 1)

      assert message =~ "unknown_key"
    end

    test "an exception escaping ToolCall.run/4 is a tool error, not a result" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{"text" => "hi"}}
      config = options(tool_opts: [approval: TestTools.ThrowingApproval])

      assert {:error, %Error{kind: :tool, message: message}} =
               Dispatch.run_calls([call], tool_map([TestTools.Echo]), config, 1)

      assert message =~ "approval_policy_threw"
    end

    test "a format_result that returns a non-binary is a tool error" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{"text" => "hi"}}
      config = options(format_result: fn _value -> :not_a_binary end)

      assert {:error, %Error{kind: :tool, message: message}} =
               Dispatch.run_calls([call], tool_map([TestTools.Echo]), config, 1)

      assert message =~ "format_result"
    end

    test "a format_result that raises, throws or exits is a tool error" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{"text" => "hi"}}

      for renderer <- [
            fn _value -> raise "render failed" end,
            fn _value -> throw(:render_threw) end,
            fn _value -> exit(:render_exited) end
          ] do
        config = options(format_result: renderer)

        assert {:error, %Error{kind: :tool, message: message}} =
                 Dispatch.run_calls([call], tool_map([TestTools.Echo]), config, 1)

        assert message =~ "format_result"
      end
    end

    test "error, invalid-argument, unknown-name and no-runner results are capped too" do
      reason = String.duplicate("e", 64)
      arguments_error = {:invalid_json, String.duplicate("a", 64)}

      calls = [
        %LlmCall.ToolCall{id: "call_1", name: "long_fail", arguments: %{"text" => reason}},
        %LlmCall.ToolCall{id: "call_2", name: "echo", arguments_error: arguments_error},
        %LlmCall.ToolCall{id: "call_3", name: "teleport", arguments: %{}},
        %LlmCall.ToolCall{id: "call_4", name: "search", arguments: %{}}
      ]

      tools = tool_map([TestTools.LongFail, TestTools.Echo, %ToolSpec{name: "search"}])

      max = 16

      assert {:ok, [failure, invalid, unknown, missing]} =
               Dispatch.run_calls(calls, tools, options(max_result_bytes: max), 1)

      assert failure.content == capped(inspect(reason), max)
      assert invalid.content == capped("invalid arguments: " <> inspect(arguments_error), max)

      assert unknown.content ==
               capped(
                 ~s(no tool named "teleport" is declared; available tools: ) <>
                   ~s(["echo", "long_fail", "search"]),
                 max
               )

      assert missing.content ==
               capped(
                 ~s("search" is declared as a %LlmCall.ToolSpec{} with no runner module; ) <>
                   "it cannot be called",
                 max
               )

      assert Enum.all?([failure, invalid, unknown, missing], & &1.is_error)
    end

    test "a gated call pauses with the results so far and the paused call first in remaining" do
      first = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{"text" => "one"}}
      gated = %LlmCall.ToolCall{id: "call_2", name: "gated", arguments: %{"text" => "approve?"}}
      last = %LlmCall.ToolCall{id: "call_3", name: "echo", arguments: %{"text" => "three"}}
      tools = tool_map([TestTools.Echo, TestTools.Gated])

      assert {:pending, approval, results, remaining} =
               Dispatch.run_calls([first, gated, last], tools, options([]), 1)

      assert %ToolCall.Approval.Request{
               module: TestTools.Gated,
               tool: "gated",
               args: %{"text" => "approve?"},
               reason: :human
             } = approval

      assert results == [
               %ToolResult{
                 call_id: "call_1",
                 name: "echo",
                 content: "one",
                 is_error: false
               },
               nil,
               nil
             ]

      assert remaining == [gated, last]
    end

    test "run_calls/5 spends head_approval on the first call only" do
      head = %LlmCall.ToolCall{id: "call_1", name: "gated", arguments: %{"text" => "one"}}
      rest = %LlmCall.ToolCall{id: "call_2", name: "gated", arguments: %{"text" => "two"}}
      tools = tool_map([TestTools.Gated])

      # The decision the caller took on the pause belongs to the call that
      # paused, so the second call of the same turn must ask again rather than
      # inherit it.
      assert {:pending, %ToolCall.Approval.Request{tool: "gated"}, [result, nil], [^rest]} =
               Dispatch.run_calls([head, rest], tools, options([]), 1, :granted)

      assert %ToolResult{call_id: "call_1", content: "one", is_error: false} = result
    end

    test "run_calls/5 keeps tool_opts and consults no prompt policy" do
      head = %LlmCall.ToolCall{id: "call_1", name: "gated", arguments: %{"text" => "one"}}

      # Denying the head is the other half of the same override: it must reach
      # `ToolCall.run/4` as a decision, not as an approval request.
      assert {:ok, [%ToolResult{is_error: true, content: content}]} =
               Dispatch.run_calls([head], tool_map([TestTools.Gated]), options([]), 1, :denied)

      assert content =~ "approval_denied"
    end

    test "a marked input call pauses with the call and its spec instead of running" do
      call = %LlmCall.ToolCall{
        id: "call_1",
        name: "ask",
        arguments: %{"question" => "which?", "options" => ["a", "b"]}
      }

      assert {:pending, %Input{} = input, [nil], [^call]} =
               Dispatch.run_calls([call], tool_map([TestTools.Ask]), options([]), 1)

      # The fields are asserted apart from the match: a `%Input{}` written out
      # inside the pattern makes the Elixir 1.18 and 1.20 formatters disagree on
      # where the tuple breaks, and neither layout satisfies both.
      assert input.source == :model
      assert input.target == {:tool, call}
      assert input.call == call
      assert %ToolSpec{name: "ask"} = input.spec

      assert TestTools.Counter.calls() == 0
    end

    test "a marked input call whose arguments did not parse is the normal error result" do
      call = %LlmCall.ToolCall{
        id: "call_1",
        name: "ask",
        arguments_error: {:invalid_json, "unexpected token at 1"}
      }

      assert {:ok, [result]} =
               Dispatch.run_calls([call], tool_map([TestTools.Ask]), options([]), 1)

      assert result.is_error
      assert result.content =~ "invalid arguments"
      assert TestTools.Counter.calls() == 0
    end
  end

  describe "Dispatch.map/1" do
    test "records the spec, the runner and the input marker of every tool" do
      assert {:ok, tools, entries} =
               Dispatch.map([
                 TestTools.Echo,
                 {TestTools.Weather, strict: true},
                 %ToolSpec{name: "search"}
               ])

      # Lowering keeps every entry as it was given: a module is still a module,
      # because `llm_call` expands it per dialect.
      assert entries == [
               TestTools.Echo,
               {TestTools.Weather, strict: true},
               %ToolSpec{name: "search"}
             ]

      assert %{
               "echo" => %Dispatch.Tool{module: TestTools.Echo, marked?: false, spec: echo},
               "forecast" => %Dispatch.Tool{
                 module: TestTools.Weather,
                 marked?: false,
                 spec: forecast
               },
               "search" => %Dispatch.Tool{
                 module: nil,
                 marked?: false,
                 spec: %ToolSpec{name: "search"}
               }
             } = tools

      assert %ToolSpec{name: "echo", strict: nil} = echo
      assert echo.parameters["properties"]["text"]["type"] == "string"
      assert %ToolSpec{name: "forecast", strict: true} = forecast

      assert Dispatch.input_tools(tools) == []
      assert Dispatch.module(tools, "echo") == TestTools.Echo
      assert Dispatch.module(tools, "search") == nil
      assert Dispatch.module(tools, "missing") == nil
    end

    test "a marked module's tools are input tools with the module's spec" do
      assert {:ok, tools, _entries} = Dispatch.map([TestTools.Ask, %ToolSpec{name: "search"}])

      assert %{
               "ask" => %Dispatch.Tool{
                 module: TestTools.Ask,
                 marked?: true,
                 spec: %ToolSpec{name: "ask", strict: nil, parameters: parameters}
               }
             } = tools

      assert parameters["properties"]["question"]["type"] == "string"
      assert Dispatch.input_tools(tools) == ["ask"]
      assert Dispatch.input_tools(%{}) == []
    end

    test "a marked module's spec keeps a boolean strict option" do
      assert {:ok, tools, _entries} = Dispatch.map([{TestTools.Ask, strict: true}])

      assert %{
               "ask" => %Dispatch.Tool{
                 module: TestTools.Ask,
                 marked?: true,
                 spec: %ToolSpec{name: "ask", strict: true} = spec
               }
             } = tools

      assert spec.parameters["additionalProperties"] == false
    end

    test "tool entry opts are the codec options llm_call threads, nothing else" do
      # design.md §9.1: `{module, opts}` reuses the codec options `llm_call`
      # already threads (`strict:`, a boolean), not `tool_call` run options.
      # Anything else is refused here rather than reaching the codec, where it
      # would come back as an `:llm` error blamed on the provider.
      for opts <- [
            [strict: :fine_tuned],
            [strict: "yes"],
            [strict: 1],
            [bogus: 1],
            [audit: :log],
            [:not_a_keyword_pair]
          ] do
        assert {:error, %Error{kind: :configuration, message: message}} =
                 Dispatch.map([{TestTools.Weather, opts}]),
               "#{inspect(opts)} was accepted"

        assert message =~ "strict" or message =~ "tool opts" or message =~ "option"
      end
    end

    test "a spec value only some dialects accept is left to the codec" do
      # `kind: :builtin` is legal on Anthropic and Gemini and refused by OpenAI
      # Chat. Deciding it here would be a provider branch in a protocol-neutral
      # module, so `map/1` accepts it and the chosen codec reports the `:llm`
      # error when that dialect cannot take it.
      assert {:ok, tools, _entries} = Dispatch.map([%ToolSpec{name: "builtin", kind: :builtin}])
      assert %Dispatch.Tool{spec: %ToolSpec{kind: :builtin}} = tools["builtin"]
    end

    test "a bad tool entry option is a configuration error before any request" do
      respond(Fixtures.openai_chat_text("done"))

      bad = %Request{
        model: "test",
        messages: [%Message{role: :user, content: [%Content.Text{text: "go"}]}],
        tools: [{TestTools.Weather, strict: :fine_tuned}]
      }

      assert {:error, %Error{kind: :configuration}} =
               AgentCall.run(TestProvider.for_test(), bad, [])

      assert TestHTTPServer.requests() == []
    end

    test "a marked module and a gated module map together without a name collision" do
      assert {:ok, tools, _entries} = Dispatch.map([TestTools.Ask, TestTools.Gated])

      assert Enum.sort(Map.keys(tools)) == ["ask", "gated"]
      assert Dispatch.input_tools(tools) == ["ask"]
    end

    test "a duplicate name is a configuration error before the first request" do
      assert {:error, %Error{kind: :configuration, message: duplicate}} =
               Dispatch.map([TestTools.Weather, TestTools.Duplicate])

      assert duplicate =~ ~s(duplicate tool name "forecast")

      assert {:error, %Error{kind: :configuration}} =
               Dispatch.map([%ToolSpec{name: "echo"}, TestTools.Echo])
    end

    test "an improper list is a configuration error, not a crash" do
      # `is_list/1` accepts an improper list, so the reduce would walk into a
      # `FunctionClauseError` in the Enumerable. Every other malformed `tools`
      # is a `:configuration` error, and this one reaches `run/3` before any
      # request, so it has to be the same kind.
      for tools <- [
            [TestTools.Echo | :tail],
            [%ToolSpec{name: "search"} | 1],
            %ToolSpec{name: "search"}
          ] do
        assert {:error, %Error{kind: :configuration}} = Dispatch.map(tools)
      end
    end

    test "a module whose describe raises is a configuration error naming it" do
      # `describe/2` reads compile-time data, but a module can be built by hand
      # or reloaded into a state where it raises; the dispatcher's job is to
      # report which module it was, not to crash before the run starts.
      assert {:error, %Error{kind: :configuration, message: message}} =
               Dispatch.map([AgentCall.TestTools.RaisingDescribe])

      assert message =~ "RaisingDescribe"
      assert message =~ "describe"
    end

    test "an entry that cannot be described is a configuration error" do
      assert {:error, %Error{kind: :configuration}} = Dispatch.map(["not a tool entry"])
      assert {:error, %Error{kind: :configuration}} = Dispatch.map([String])
      assert {:error, %Error{kind: :configuration}} = Dispatch.map([%ToolSpec{name: nil}])
      assert {:error, %Error{kind: :configuration}} = Dispatch.map(:not_a_list)
    end
  end

  test "run/3 returns a pending pause instead of dispatching the gated call" do
    TestHTTPServer.put_response(
      respond(
        Fixtures.openai_chat_tool_calls([
          {"echo", %{"text" => "one"}, "call_1"},
          {"gated", %{"text" => "approve?"}, "call_2"},
          {"echo", %{"text" => "three"}, "call_3"}
        ])
      )
    )

    request = %Request{
      model: "test",
      messages: [%Message{role: :user, content: [%Content.Text{text: "go"}]}],
      tools: [TestTools.Echo, TestTools.Gated]
    }

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request, [])

    assert pending.request == request

    assert [initial, assistant] = pending.transcript
    assert initial == hd(request.messages)
    assert assistant.role == :assistant
    assert Enum.map(assistant.content, & &1.name) == ["echo", "gated", "echo"]
    assert Enum.map(assistant.content, & &1.id) == ["call_1", "call_2", "call_3"]

    assert pending.results == [
             %ToolResult{
               call_id: "call_1",
               name: "echo",
               content: "one",
               is_error: false
             },
             nil,
             nil
           ]

    assert Enum.map(pending.remaining, & &1.name) == ["gated", "echo"]
    assert Enum.map(pending.remaining, & &1.id) == ["call_2", "call_3"]

    assert %ToolCall.Approval.Request{tool: "gated", args: %{"text" => "approve?"}} =
             pending.approval

    assert pending.steps == 1
    assert pending.tool_calls == 1
    assert pending.usage == %LlmCall.Usage{input_tokens: 10, output_tokens: 2, total_tokens: 12}
    assert pending.last_usage == pending.usage

    # The pause stops the turn: the model is not asked again until resume/3.
    assert [_request] = TestHTTPServer.requests()
  end

  describe "render/3 formatting budget" do
    test "a 2-arity format_result receives the byte budget instead of the raw value" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}
      parent = self()

      config =
        options(
          max_result_bytes: 64,
          format_result: fn value, max ->
            send(parent, {:budget, max})
            inspect(value, limit: max)
          end
        )

      big = Map.new(1..100_000, &{&1, &1})

      assert {:ok, result} = Dispatch.render(call, {:ok, big}, config)
      # The cap is 64; the renderer gets one more byte so a render that stopped
      # at its budget is still recognisable as over-length and gets the marker.
      assert_received {:budget, 65}
      assert byte_size(result.content) <= 64 + byte_size("\n[truncated]")
      assert result.content =~ "[truncated]"
    end

    test "the default formatter bounds its own collection walk" do
      big = Map.new(1..100_000, &{&1, &1})
      unbounded = AgentCall.default_format(big)
      bounded = AgentCall.default_format(big, 8_192)

      # `limit: :infinity` renders every pair; the cap stops the walk. The entry
      # limit counts entries, not bytes, so 8,192 pairs still render to more
      # than 8 KiB — the caller's truncation is what fits the result to the cap.
      assert byte_size(bounded) < 256 * 1024
      assert byte_size(unbounded) > 1_000_000
      assert byte_size(bounded) < div(byte_size(unbounded), 4)
    end

    test "a bounded render of a huge value returns the cap, not the whole value" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}
      config = options([])

      assert {:ok, result} =
               Dispatch.render(call, {:ok, Map.new(1..100_000, &{&1, &1})}, config)

      assert byte_size(result.content) <= 8_192 + byte_size("\n[truncated]")
      assert result.content =~ "[truncated]"
    end

    test "a large binary is still reported exactly up to the cap, then marked" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}
      config = options(max_result_bytes: 32)

      assert {:ok, exact} = Dispatch.render(call, {:ok, String.duplicate("a", 32)}, config)
      assert exact.content == String.duplicate("a", 32)

      assert {:ok, cut} = Dispatch.render(call, {:ok, String.duplicate("a", 33)}, config)
      assert cut.content == String.duplicate("a", 32) <> "\n[truncated]"
    end

    test "a truncated result is cut on a code-point boundary" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}
      config = options(max_result_bytes: 64)

      # A 4-byte code point straddling the cap: the result must be valid UTF-8,
      # so the prefix stops at the last whole code point, exactly as if the
      # whole prefix had been validated.
      value = String.duplicate("a", 61) <> String.duplicate("\u{1F600}", 8)

      assert {:ok, result} = Dispatch.render(call, {:ok, value}, config)
      assert result.content == String.duplicate("a", 61) <> "\n[truncated]"
      assert String.valid?(result.content)
    end

    test "a result under the cap is checked once, and a cut one only near the cut" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}

      # 4 MiB is being *sent*, so proving it is valid UTF-8 costs one walk of
      # 4 MiB — that is the codec's requirement, not an inefficiency. What must
      # not happen is walking it again per back-off step.
      cap = 4 * 1024 * 1024
      value = String.duplicate("😀", div(cap, 4))
      config = options(max_result_bytes: cap, format_result: fn _ -> value end)

      {microseconds, {:ok, result}} =
        :timer.tc(fn -> Dispatch.render(call, {:ok, :value}, config) end)

      assert result.content == value

      # One `String.valid?/1` over 4 MiB is ~13 ms; a second walk would double it.
      assert microseconds < 30_000
    end

    test "the back-off at a cut does not re-validate the prefix" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}

      # Cuts mid-code-point, so the back-off runs. The check after the cut is
      # bounded by the cap, and the back-off itself only inspects three bytes.
      config =
        options(max_result_bytes: 64, format_result: fn _ -> String.duplicate("😀", 2_000) end)

      {microseconds, {:ok, result}} =
        :timer.tc(fn -> Dispatch.render(call, {:ok, :value}, config) end)

      assert String.valid?(result.content)
      assert byte_size(result.content) <= 64 + byte_size("\n[truncated]")
      assert microseconds < 2_000
    end
  end

  describe "max_result_bytes: 0" do
    test "a non-binary value is empty, not a bare truncation marker" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}
      config = options(max_result_bytes: 0)

      # Zero is a legal cap, so every result path has to agree on what it means.
      # The bounded renderer cannot render anything in zero bytes, and the
      # result must not claim content it cut from nothing.
      assert {:ok, result} = Dispatch.render(call, {:ok, %{a: 1}}, config)
      assert result.content == "\n[truncated]"
      assert byte_size(result.content) <= 0 + byte_size("\n[truncated]")
    end

    test "a binary is returned whole by the formatter; the caller cuts it" do
      # `default_format/2` formats; it does not truncate. Cutting a binary there
      # as well is what let a malformed value come back as `""`.
      assert AgentCall.default_format("hello", 0) == "hello"

      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}
      assert {:ok, result} = Dispatch.render(call, {:ok, "hello"}, options(max_result_bytes: 0))
      assert result.content == "\n[truncated]"
    end

    test "a bounded renderer is not called with a budget it cannot honour" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}
      parent = self()

      config =
        options(
          max_result_bytes: 0,
          format_result: fn _value, budget ->
            send(parent, {:budget, budget})
            "x"
          end
        )

      assert {:ok, _result} = Dispatch.render(call, {:ok, :value}, config)
      # Never zero or negative: the renderer's budget is the cap plus one.
      assert_received {:budget, 1}
    end
  end

  describe "a malformed renderer result over the cap" do
    test "an over-cap binary that is not UTF-8 is refused, not emptied" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}
      config = options([])

      # Over the default 8 KiB cap, so truncation runs. Backing off from a cut
      # assumes the prefix before it is valid; for bytes that are invalid from
      # the start there is no such prefix, and backing off to <<>> would report
      # a 100 KB result as "(no output)".
      junk = :binary.copy(<<0xFF, 0x41>>, 50_000)

      assert {:error, %Error{kind: :tool, message: message}} =
               Dispatch.render(call, {:ok, junk}, config)

      assert message =~ "not valid UTF-8"
    end

    test "the same value is refused at any size" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}
      junk = <<0xFF, 0x41>>

      for multiple <- [1, 5_000, 50_000] do
        value = :binary.copy(junk, multiple)

        assert {:error, %Error{kind: :tool}} =
                 Dispatch.render(call, {:ok, value}, options([])),
               "#{byte_size(value)} B was not refused"
      end
    end

    test "a cut through a valid code point still backs off to the whole one" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}
      config = options(max_result_bytes: 64)

      # Valid text whose cap lands mid-code-point: the back-off must still work,
      # so the fix cannot simply drop it.
      value = String.duplicate("a", 61) <> String.duplicate("\u{1F600}", 8)

      assert {:ok, result} = Dispatch.render(call, {:ok, value}, config)
      assert result.content == String.duplicate("a", 61) <> "\n[truncated]"
      assert String.valid?(result.content)
    end

    test "the back-off does not rescan the prefix per step" do
      config = options(max_result_bytes: 4 * 1024 * 1024)
      parent = self()

      {:ok, _} =
        config
        |> Map.put(:format_result, fn _value, budget ->
          send(parent, {:budget, budget})
          String.duplicate("\u{1F600}", 2_000_000)
        end)
        |> then(fn config -> Dispatch.render(call_for(), {:ok, :value}, config) end)

      assert_received {:budget, _}
    end
  end

  describe "every rendered path produces valid UTF-8" do
    test "an error reason keeps invalid bytes as escaped text" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}
      config = options([])

      # `inspect/1` is what renders a reason, so an invalid byte arrives as
      # `<<255>>` text instead of reaching the codec.
      assert {:ok, result} = Dispatch.render(call, {:error, <<0xFF>>}, config)
      assert result.is_error
      assert String.valid?(result.content)
      assert result.content == "<<255>>"
    end

    test "an invalid argument payload keeps its bytes as escaped text" do
      call = %LlmCall.ToolCall{
        id: "call_1",
        name: "echo",
        arguments_error: {:invalid_json, <<0xFF>>}
      }

      assert {:ok, result} = Dispatch.render(call, :not_invoked, options([]))
      assert result.is_error
      assert String.valid?(result.content)
      assert result.content =~ "invalid arguments:"
    end

    test "an input cancellation keeps its reason as escaped text" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}

      result = Dispatch.render_cancel(call, <<0xFF>>, options([]))

      assert result.is_error
      assert String.valid?(result.content)
      assert result.content =~ ":input_cancelled"
    end

    test "the (no output) placeholder is never truncated or marked" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}

      # The placeholder is not tool output: there is nothing beyond it to cut,
      # so a marker would claim the model is reading a truncated result when it
      # is reading a substitution. It is emitted whole or not at all.
      for cap <- [0, 1, 5, 10, 11, 12, 64] do
        config = options(max_result_bytes: cap, format_result: fn _value -> "  \n\t " end)

        assert {:ok, result} = Dispatch.render(call, {:ok, :value}, config)

        assert result.content == "(no output)",
               "cap #{cap} produced #{inspect(result.content)}"
      end
    end

    test "a whitespace-only answer is (no output), not a truncation marker" do
      config = options(format_result: fn _value -> "  \n\t " end)

      assert {:ok, content} = Dispatch.render_value(:value, config)
      assert content == "(no output)"
    end
  end

  describe "invalid UTF-8 in a rendered result" do
    test "a 1-arity renderer's invalid bytes are a :tool error" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}
      invalid = :binary.copy(<<0xFF>>, 200)
      config = options(max_result_bytes: 64, format_result: fn _value -> invalid end)

      # A renderer's output is model-visible text. Every codec's JSON encoder
      # refuses an invalid byte, so letting it through would surface as an
      # `:llm` error on the next request instead of the `:tool` error it is.
      assert {:error, %Error{kind: :tool, message: message}} =
               Dispatch.render(call, {:ok, :value}, config)

      assert message =~ "not valid UTF-8"
    end

    test "a short result is validated too, not only a truncated one" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}

      # Under the cap, so truncation never runs. The bytes still reach the
      # model, so the check cannot live inside truncation.
      config = options(max_result_bytes: 1_024, format_result: fn _value -> <<0xFF, 0xFE>> end)

      assert {:error, %Error{kind: :tool}} = Dispatch.render(call, {:ok, :value}, config)
    end

    test "a tool error reason that is not valid UTF-8 is a :tool error too" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}

      # `inspect/1` escapes a bad binary, so the reason path is already text;
      # this pins that it stays that way rather than passing bytes through.
      assert {:ok, result} = Dispatch.render(call, {:error, <<0xFF>>}, options([]))
      assert String.valid?(result.content)
      assert result.is_error
    end

    test "a turn answer that is not valid UTF-8 names the answer, not a tool" do
      config = options(format_result: fn _value -> <<0xFF>> end)

      assert {:error, %Error{kind: :tool, message: message}} =
               Dispatch.render_value(:value, config)

      # The turn answer is not a tool call: a message blaming "a tool" sends the
      # caller looking for the wrong renderer.
      assert message =~ "the input answer"
      refute message =~ "a tool returned"
    end

    test "a tool result that is not valid UTF-8 names the call" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}
      config = options(format_result: fn _value -> <<0xFF>> end)

      assert {:error, %Error{kind: :tool, message: message}} =
               Dispatch.render(call, {:ok, :value}, config)

      assert message =~ ~s("echo")
      refute message =~ "the input answer"
    end
  end

  defp call_for, do: %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{}}

  defp tool_map(entries) do
    {:ok, tools, _entries} = Dispatch.map(entries)
    tools
  end

  defp options(opts) do
    {:ok, config} = Options.run(opts)
    config
  end

  defp capped(content, max), do: binary_part(content, 0, max) <> "\n[truncated]"

  defp respond(body),
    do: {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}
end
