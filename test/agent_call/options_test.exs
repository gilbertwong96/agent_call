defmodule AgentCall.OptionsTest do
  use ExUnit.Case, async: true

  alias AgentCall.{Error, Options}

  describe "run/1" do
    test "fills the documented defaults" do
      assert {:ok, options} = Options.run([])

      assert options.max_steps == 8
      assert options.stream == false
      assert options.tool_opts == []
      assert options.max_result_bytes == 8_192
      assert is_function(options.format_result, 1)
      assert is_nil(options.on_event)
      assert is_nil(options.context)
      assert is_nil(options.codec)
      assert options.headers == []
      assert is_nil(options.approval)
    end

    test "accepts valid values and keeps the given functions" do
      format = fn value -> inspect(value) end
      context = fn messages, _info -> {:cont, messages} end
      on_event = &send(self(), &1)

      assert {:ok, options} =
               Options.run(
                 max_steps: 2,
                 stream: true,
                 tool_opts: [timeout: 50],
                 max_result_bytes: 0,
                 format_result: format,
                 on_event: on_event,
                 context: context
               )

      assert options.max_steps == 2
      assert options.stream
      assert options.tool_opts == [timeout: 50]
      assert options.max_result_bytes == 0
      assert options.format_result == format
      assert options.on_event == on_event
      assert options.context == context
    end

    test "rejects every invalid value with a configuration error" do
      for opts <- [
            [max_steps: 0],
            [max_steps: -1],
            [max_steps: 1.5],
            [stream: :yes],
            [max_result_bytes: -1],
            [max_result_bytes: nil],
            [format_result: :nope],
            [on_event: :nope],
            [context: :nope],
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

    test "rejects the resume-only approval key" do
      assert {:error, %Error{kind: :configuration}} = Options.run(approval: :granted)
    end

    test "passes codec and headers through untouched" do
      headers = [{"x-api-key", "secret"}]

      assert {:ok, options} = Options.run(codec: :anthropic, headers: headers)

      assert options.codec == :anthropic
      assert options.headers == headers
    end
  end

  describe "resume/1" do
    test "requires an approval decision" do
      assert {:error, %Error{kind: :configuration}} = Options.resume([])
    end

    test "accepts :granted and :denied and keeps the run defaults" do
      assert {:ok, granted} = Options.resume(approval: :granted)
      assert granted.approval == :granted
      assert granted.max_steps == 8

      assert {:ok, denied} = Options.resume(approval: :denied)
      assert denied.approval == :denied
    end

    test "rejects an unknown approval value" do
      assert {:error, %Error{kind: :configuration}} = Options.resume(approval: :maybe)

      assert {:error, %Error{kind: :configuration}} =
               Options.resume(approval: :granted, approval: :maybe)
    end

    test "validates the same run options as run/1" do
      assert {:error, %Error{kind: :configuration}} =
               Options.resume(approval: :granted, max_steps: 0)

      assert {:error, %Error{kind: :configuration}} =
               Options.resume(approval: :granted, unknown: true)
    end
  end
end
