defmodule AgentCall.DispatchRebindPropertyTest do
  @moduledoc """
  Properties for `AgentCall.Dispatch.rebind/2`, the seam a narrowed tool set
  goes through.

  A `context:` policy may replace the entries the model sees, and the entries it
  returns carry no runner: the runner lives in the dispatch map, which the policy
  never sees. `rebind/2` puts the runner back, and the rule it must keep is
  narrow, because getting it wrong runs the wrong code:

    * a name keeps the entry it already had — `rebind/2` neither adds nor drops a
      name, so a policy cannot widen the set it narrowed;
    * a runner travels only into a slot that dispatches by nothing: a narrowed
      entry that already declares a module keeps it, and a previous module tool
      (which carries no runner) never resurrects one, so a runtime runner and a
      module tool can never swap which code runs a tool;
    * the runner is taken from the previous entry *of the same name*, so one
      tool's runner cannot leak into another's slot;
    * applying it twice changes nothing, because a stored map is rebuilt on every
      resume and a second rebuild must be a no-op.

  Maps are generated with overlapping and disjoint names, entries with and
  without a module, and runners that are functions, `nil`, or a non-function
  term, so the `is_function/1` guard in `carry/2` is exercised on both sides.

  Cases come from a seeded `:rand` state; a failure prints the seed and
  `PROP_SEED=<seed>` reproduces it. `PROP_CASES` overrides the case count.
  """

  use ExUnit.Case, async: true

  alias AgentCall.Dispatch
  alias AgentCall.Dispatch.Tool

  @default_cases 400

  test "rebind/2 keeps exactly the names of the narrowed map" do
    for_each_case(&maps/0, fn seed, {narrowed, previous} ->
      rebound = Dispatch.rebind(narrowed, previous)

      assert Map.keys(rebound) |> Enum.sort() == Map.keys(narrowed) |> Enum.sort(),
             "seed #{seed}: rebind/2 changed the name set from " <>
               "#{inspect(Map.keys(narrowed))} to #{inspect(Map.keys(rebound))}"
    end)
  end

  test "a runner only travels into a slot that dispatches by nothing" do
    for_each_case(&maps/0, fn seed, {narrowed, previous} ->
      rebound = Dispatch.rebind(narrowed, previous)

      for {name, tool} <- narrowed, previous_tool = Map.get(previous, name) do
        expected = expected_entry(tool, previous_tool)

        assert Map.get(rebound, name) == expected,
               "seed #{seed}: #{inspect(name)} rebound to " <>
                 "#{inspect(Map.get(rebound, name))}, expected #{inspect(expected)}"
      end
    end)
  end

  test "no entry takes another entry's runner" do
    for_each_case(&maps/0, fn seed, {narrowed, previous} ->
      rebound = Dispatch.rebind(narrowed, previous)

      for {name, tool} <- rebound do
        own = Map.get(narrowed, name)

        assert tool == expected_entry(own, Map.get(previous, name)),
               "seed #{seed}: #{inspect(name)} carries an entry that is not its own"
      end
    end)
  end

  test "rebind/2 is idempotent, so a second rebuild is a no-op" do
    for_each_case(&maps/0, fn seed, {narrowed, previous} ->
      once = Dispatch.rebind(narrowed, previous)
      twice = Dispatch.rebind(once, previous)

      assert twice == once, "seed #{seed}: rebinding twice changed the map"
    end)
  end

  defp expected_entry(%Tool{} = tool, previous) do
    if is_nil(tool.module) and match?(%Tool{runner: runner} when is_function(runner), previous) do
      spec = previous.spec
      %Tool{tool | runner: previous.runner, module: previous.module, spec: spec}
    else
      tool
    end
  end

  defp maps do
    narrowed = map_of(:narrowed)
    previous = map_of(:previous, Map.keys(narrowed))

    {narrowed, previous}
  end

  defp map_of(kind, keys \\ nil) do
    names =
      case keys do
        nil -> Enum.map(1..:rand.uniform(4), fn _ -> name() end)
        keys -> Enum.take_random(keys, :rand.uniform(length(keys)))
      end

    Map.new(names, fn name -> {name, entry(kind)} end)
  end

  defp entry(:narrowed) do
    %Tool{module: pick([nil, nil, AgentCall.TestTools.Echo]), runner: nil, spec: spec()}
  end

  defp entry(:previous) do
    %Tool{
      module: pick([nil, AgentCall.TestTools.Weather]),
      runner: Enum.random(runner_candidates()),
      spec: spec()
    }
  end

  defp runner_candidates, do: [nil, &__MODULE__.run_tool/3, :not_a_function]

  @doc false
  def run_tool(_args, _opts, _context), do: :ok

  defp spec, do: %LlmCall.ToolSpec{name: "echo", description: "echo", parameters: %{}}

  defp name, do: Enum.random(["a", "b", "c", "d"])

  defp pick(list), do: Enum.random(list)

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
