defmodule AgentCall.OptionsTest do
  use ExUnit.Case, async: true

  alias AgentCall.{Error, Options}

  describe "run/1" do
    test "fills the documented defaults" do
      assert {:ok, options} = Options.run([])

      assert options.max_steps == 8
      assert options.max_concurrency == 1
      assert options.stream == false
      assert options.tool_opts == []
      assert options.max_result_bytes == 8_192
      assert is_function(options.format_result, 2)
      assert is_nil(options.on_event)
      assert is_nil(options.provider_on_event)
      assert is_nil(options.context)
      assert is_nil(options.prompt)
      assert is_nil(options.cancel_when)
      assert is_binary(options.run_id)
      assert options.run_id != ""
      assert is_nil(options.codec)
      assert options.headers == []
      assert is_nil(options.approval)
      assert is_nil(options.input)
    end

    test "accepts valid values and keeps the given functions" do
      format = fn value -> inspect(value) end
      context = fn messages, _info -> {:cont, messages} end
      prompt = fn _info -> :cont end
      cancel_when = fn _info -> :cont end
      on_event = &send(self(), &1)
      provider_on_event = fn event -> send(self(), {:raw, event}) end

      assert {:ok, options} =
               Options.run(
                 max_steps: 2,
                 max_concurrency: 4,
                 stream: true,
                 tool_opts: [timeout: 50],
                 max_result_bytes: 0,
                 format_result: format,
                 on_event: on_event,
                 provider_on_event: provider_on_event,
                 context: context,
                 prompt: prompt,
                 cancel_when: cancel_when,
                 run_id: "run_option"
               )

      assert options.max_steps == 2
      assert options.max_concurrency == 4
      assert options.stream
      assert options.tool_opts == [timeout: 50]
      assert options.max_result_bytes == 0
      assert options.format_result == format
      assert options.on_event == on_event
      assert options.provider_on_event == provider_on_event
      assert options.context == context
      assert options.prompt == prompt
      assert options.cancel_when == cancel_when
      assert options.run_id == "run_option"
    end

    test "accepts a nil run_id, which is how a generated one is asked for" do
      assert {:ok, %Options{run_id: id}} = Options.run(run_id: nil)
      assert is_binary(id) and id != ""
    end

    test "accepts tools: nil and refuses a non-list" do
      assert {:ok, %Options{tools: nil}} = Options.resume(approval: :granted, tools: nil)

      assert {:error, %Error{kind: :configuration, message: message}} =
               Options.resume(approval: :granted, tools: :not_a_list)

      assert message =~ "tools"
    end

    test "accepts :infinity as the step budget" do
      assert {:ok, %Options{max_steps: :infinity}} = Options.run(max_steps: :infinity)

      assert {:ok, %Options{max_steps: :infinity}} =
               Options.resume(approval: :granted, max_steps: :infinity)
    end

    test "rejects every invalid value with a configuration error" do
      for opts <- [
            [max_steps: 0],
            [max_steps: -1],
            [max_steps: 1.5],
            [max_concurrency: 0],
            [max_concurrency: -1],
            [max_concurrency: 1.5],
            [max_concurrency: nil],
            [stream: :yes],
            [max_result_bytes: -1],
            [max_result_bytes: nil],
            [format_result: :nope],
            [on_event: :nope],
            [provider_on_event: :nope],
            [provider_on_event: fn _event, _step -> :ok end],
            [context: :nope],
            [prompt: :nope],
            [prompt: fn _info, _state -> :cont end],
            [cancel_when: :nope],
            [cancel_when: fn _info, _state -> :cont end],
            [run_id: :nope],
            [run_id: 1],
            [run_id: ""],
            [tool_opts: :nope],
            [codec: "anthropic"],
            [codec: 1],
            [headers: "x-api-key"],
            [headers: [:nope]],
            [headers: [{"x-api-key", 1}]],
            [headers: [{"x-api-key"}]],
            [headers: [{"x-api-key", "secret"} | :improper]],
            [unknown: true]
          ] do
        assert {:error, %Error{kind: :configuration}} = Options.run(opts)
      end
    end

    test "accepts a nil codec and nil headers" do
      assert {:ok, options} = Options.run(codec: nil, headers: nil)

      assert options.codec == nil
      assert options.headers == nil
    end

    test "rejects a non-keyword argument" do
      assert {:error, %Error{kind: :configuration}} = Options.run(:nope)
    end

    test "rejects the resume-only decision keys" do
      assert {:error, %Error{kind: :configuration}} = Options.run(approval: :granted)
      assert {:error, %Error{kind: :configuration}} = Options.run(input: {:answer, "x"})
    end

    test "passes codec and headers through untouched" do
      headers = [{"x-api-key", "secret"}]

      assert {:ok, options} = Options.run(codec: :anthropic, headers: headers)

      assert options.codec == :anthropic
      assert options.headers == headers
    end
  end

  describe "resume/1" do
    test "requires exactly one decision" do
      assert {:error, %Error{kind: :configuration}} = Options.resume([])

      assert {:error, %Error{kind: :configuration}} =
               Options.resume(approval: :granted, input: {:answer, "x"})
    end

    test "accepts one approval or input decision and keeps the run defaults" do
      cancel_when = fn _info -> :cont end

      assert {:ok, granted} = Options.resume(approval: :granted)
      assert granted.approval == :granted
      assert is_nil(granted.input)
      assert granted.max_steps == 8
      assert granted.max_concurrency == 1
      assert is_nil(granted.run_id)

      assert {:ok, denied} = Options.resume(approval: :denied)
      assert denied.approval == :denied

      assert {:ok, answer} = Options.resume(input: {:answer, "x"})
      assert answer.input == {:answer, "x"}
      assert is_nil(answer.approval)

      assert {:ok, cancel} = Options.resume(input: {:cancel, :closed})
      assert cancel.input == {:cancel, :closed}

      assert {:ok, with_cancel_policy} =
               Options.resume(approval: :granted, cancel_when: cancel_when)

      assert with_cancel_policy.cancel_when == cancel_when
    end

    test "does not accept run_id, because a resumed run keeps the Pending's id" do
      assert {:error, %Error{kind: :configuration}} =
               Options.resume(approval: :granted, run_id: "run_rejected")
    end

    test "rejects an unknown decision value" do
      assert {:error, %Error{kind: :configuration}} = Options.resume(approval: :maybe)

      assert {:error, %Error{kind: :configuration}} =
               Options.resume(approval: :granted, approval: :maybe)

      assert {:error, %Error{kind: :configuration}} = Options.resume(input: :bad)
      assert {:error, %Error{kind: :configuration}} = Options.resume(input: {:maybe, :closed})
      assert {:error, %Error{kind: :configuration}} = Options.resume(input: {:answer})
    end

    test "validates the same run options as run/1" do
      assert {:error, %Error{kind: :configuration}} =
               Options.resume(approval: :granted, max_steps: 0)

      assert {:error, %Error{kind: :configuration}} =
               Options.resume(approval: :granted, unknown: true)
    end
  end
end
