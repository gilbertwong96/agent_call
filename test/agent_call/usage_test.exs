defmodule AgentCall.UsageTest do
  use ExUnit.Case, async: true

  alias AgentCall.Usage

  test "add/2 returns nil when no side reported usage" do
    usage = %LlmCall.Usage{input_tokens: 3}

    assert Usage.add(nil, nil) == nil
    assert Usage.add(nil, %LlmCall.Usage{}) == nil
    assert Usage.add(%LlmCall.Usage{}, nil) == nil
    assert Usage.add(%LlmCall.Usage{}, %LlmCall.Usage{}) == nil

    assert Usage.add(nil, usage) == usage
    assert Usage.add(usage, nil) == usage
  end

  test "add/2 sums only the fields at least one side reported" do
    left = %LlmCall.Usage{input_tokens: 1, cache_read_tokens: 0, reasoning_tokens: nil}
    right = %LlmCall.Usage{input_tokens: nil, cache_read_tokens: nil, reasoning_tokens: 4}

    assert %LlmCall.Usage{
             input_tokens: 1,
             output_tokens: nil,
             total_tokens: nil,
             cache_read_tokens: 0,
             cache_write_tokens: nil,
             reasoning_tokens: 4
           } = Usage.add(left, right)
  end

  test "sum/1 of no usage is nil, not a zeroed struct" do
    assert Usage.sum([]) == nil
    assert Usage.sum([nil, nil]) == nil
    assert Usage.sum([%LlmCall.Usage{}]) == nil
  end

  test "sum/1 skips nil per field instead of coercing to zero" do
    a = %LlmCall.Usage{input_tokens: 10, output_tokens: nil, total_tokens: nil}
    b = %LlmCall.Usage{input_tokens: 5, output_tokens: 2, cache_read_tokens: 0}

    total = Usage.sum([a, nil, b])

    assert total.input_tokens == 15
    assert total.output_tokens == 2
    assert total.total_tokens == nil
    assert total.cache_read_tokens == 0
  end

  test "sum/1 keeps a field nil when every step left it nil" do
    total =
      Usage.sum([
        %LlmCall.Usage{input_tokens: 1},
        %LlmCall.Usage{input_tokens: 2}
      ])

    assert total.input_tokens == 3
    assert total.output_tokens == nil
    assert total.total_tokens == nil
    assert total.reasoning_tokens == nil
  end
end
