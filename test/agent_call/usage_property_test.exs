defmodule AgentCall.UsagePropertyTest do
  @moduledoc """
  Properties for `AgentCall.Usage`, the nil-preserving token totals.

  `%LlmCall.Usage{}` uses `nil` per field for "not reported", so the sums answer
  two different questions and must not be confused:

    * a field is `nil` only when no side reported it — `0` is a report, and
      coercing either way changes what a caller sees;
    * a total is `nil` only when every field of every side is `nil`, so an empty
      usage object is not mistaken for a zero token count;
    * the sum is per field and independent of grouping — associative,
      commutative, and a homomorphism over list concatenation — because a caller
      folds the reports it has and must not depend on the order it received them.

  The generator is the one `llm_call` describes: a field is `nil` or a
  non-negative integer, and `0` is drawn as often as any other value. The field
  list is read from the struct at compile time, so a field `llm_call` adds is
  covered here the day it appears rather than the day someone notices.

  Cases are drawn from a seeded `:rand` state; a failure prints the seed and
  `PROP_SEED=<seed>` reproduces it. `PROP_CASES` overrides the case count.
  """

  use ExUnit.Case, async: true

  alias AgentCall.Usage

  @fields Map.keys(%LlmCall.Usage{}) -- [:__struct__]
  @default_cases 400

  test "a total is nil exactly when every field of every side is nil" do
    for_each_case(&usages/0, fn seed, usages ->
      total = Usage.sum(usages)

      if all_nil?(usages) do
        assert is_nil(total), "seed #{seed}: a total of only-nil reports was not nil"
      else
        assert %LlmCall.Usage{} = total, "seed #{seed}: a total of reported usage was nil"
      end
    end)
  end

  test "add/2 is commutative and associative and sum/1 is a homomorphism" do
    for_each_case(&usage_pair/0, fn seed, {left, right} ->
      assert Usage.add(left, right) == Usage.add(right, left),
             "seed #{seed}: add/2 is not commutative"

      third = usage()

      assert Usage.add(Usage.add(left, right), third) ==
               Usage.add(left, Usage.add(right, third)),
             "seed #{seed}: add/2 is not associative"
    end)

    for_each_case(&usages_pair/0, fn seed, {left, right} ->
      assert Usage.sum(left ++ right) == Usage.add(Usage.sum(left), Usage.sum(right)),
             "seed #{seed}: sum/1 does not distribute over ++"
    end)
  end

  test "every field of a total is the sum of that field only" do
    for_each_case(&usage_pair/0, fn seed, {left, right} ->
      total = Usage.add(left, right)

      for field <- @fields do
        expected = field_total(field_value(left, field), field_value(right, field))

        assert field_value(total, field) == expected,
               "seed #{seed}: field #{inspect(field)} totalled to " <>
                 "#{inspect(field_value(total, field))}, expected #{inspect(expected)}"
      end
    end)
  end

  test "add/2 with nil answers the same total without dropping a field" do
    for_each_case(&usage/0, fn seed, usage ->
      for {one, two} <- [{nil, usage}, {usage, nil}] do
        total = Usage.add(one, two)

        if all_nil?([usage]) do
          assert is_nil(total), "seed #{seed}: a nil-side total of nil fields was not nil"
        else
          for field <- @fields do
            assert field_value(total, field) == field_value(usage, field),
                   "seed #{seed}: #{inspect(field)} changed when added to nil"
          end
        end
      end
    end)
  end

  test "sum/1 of no reports is nil and adding to it changes nothing" do
    assert Usage.sum([]) == nil
    assert Usage.add(nil, nil) == nil

    for_each_case(&usage/0, fn seed, usage ->
      assert Usage.add(Usage.sum([]), usage) == Usage.add(nil, usage),
             "seed #{seed}: an empty sum is not the identity"
    end)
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

  defp usages do
    Enum.map(1..:rand.uniform(5), fn _ -> pick_usage() end)
  end

  defp usage_pair, do: {pick_usage(), pick_usage()}

  defp usages_pair, do: {usages(), usages()}

  defp field_value(nil, _field), do: nil
  defp field_value(usage, field), do: Map.get(usage, field)

  defp pick_usage do
    if :rand.uniform(4) == 1, do: nil, else: usage()
  end

  defp usage do
    struct(LlmCall.Usage, Map.new(@fields, fn field -> {field, token()} end))
  end

  defp token do
    case :rand.uniform(4) do
      1 -> nil
      2 -> 0
      _ -> :rand.uniform(1_000)
    end
  end

  defp field_total(nil, nil), do: nil
  defp field_total(nil, right), do: right
  defp field_total(left, nil), do: left
  defp field_total(left, right), do: left + right

  defp all_nil?(usages) do
    Enum.all?(usages, fn
      nil -> true
      usage -> Enum.all?(@fields, &is_nil(Map.get(usage, &1)))
    end)
  end

  defp cases do
    case System.get_env("PROP_CASES") do
      nil -> @default_cases
      text -> String.to_integer(text)
    end
  end
end
