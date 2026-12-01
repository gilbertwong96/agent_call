defmodule AgentCall.DispatchMapPropertyTest do
  @moduledoc """
  Properties for `AgentCall.Dispatch.map/1`, the dispatch map built from
  `request.tools` before the first event.

  `map/1` is the first thing a run does with a caller's tool list, and it is
  where a malformed list has to become a `:configuration` error rather than an
  exception — an exception here escapes `run/3` as a crash before any event, and
  a tool that is silently missing from the map turns into a "no tool named ..."
  result the model reads instead of a bug the caller can fix.

  The properties say what must be true for *any* list of entries:

    * the outcome is a dispatch map or a `:configuration` error, never a raise;
    * on success every entry that declared a tool is in the map, once, under the
      name its spec carries — nothing is dropped and nothing is invented;
    * `input_tools/1` and `module/2` agree with that map;
    * on failure the error carries a message naming the problem.

  Cases are drawn from a seeded `:rand` state and include the malformed shapes
  that a generator writing only valid entries would never reach: improper lists,
  entries that are not modules, specs without a name, and a describe that raises.
  A failure prints the seed; `PROP_SEED=<seed>` reproduces it.
  """

  use ExUnit.Case, async: true

  alias AgentCall.{Dispatch, Error, RuntimeTool}
  alias LlmCall.ToolSpec

  @default_cases 300

  # `Preferences` declares two tools. It has to be here: a generator of
  # one-tool modules cannot tell a dispatcher that keeps every declared tool
  # from one that keeps only the first.
  @valid_entries [
    AgentCall.TestTools.Echo,
    AgentCall.TestTools.Ask,
    AgentCall.TestTools.Preferences,
    {AgentCall.TestTools.Weather, []},
    {AgentCall.TestTools.Weather, [strict: true]},
    %ToolSpec{name: "search"},
    %ToolSpec{name: "lookup", strict: true},
    %RuntimeTool{
      spec: %ToolSpec{name: "runtime"},
      run: &__MODULE__.run_runtime/3,
      module: AgentCall.TestTools.Echo
    }
  ]

  @invalid_entries [
    String,
    {String, []},
    {AgentCall.TestTools.Echo, :not_a_list},
    %ToolSpec{name: nil},
    %ToolSpec{name: 1},
    AgentCall.TestTools.RaisingDescribe,
    42,
    nil,
    :not_a_tool,
    %{},
    [],
    {"not a module", []}
  ]

  describe "the entry list the generator calls valid" do
    test "every entry the generator calls valid maps on its own" do
      # Without this, an entry that started failing would quietly move every
      # list containing it onto the `{:error, _}` branch, leaving the properties
      # below green while covering nothing.
      for entry <- @valid_entries do
        assert {:ok, _map, _entries} = Dispatch.map([entry]),
               "#{inspect(entry)} is in @valid_entries but map/1 refuses it"
      end
    end

    test "every entry the generator calls invalid is refused on its own" do
      for entry <- @invalid_entries do
        assert {:error, %Error{kind: :configuration}} = Dispatch.map([entry]),
               "#{inspect(entry)} is in @invalid_entries but map/1 accepted it"
      end
    end
  end

  describe "map/1 over any tool list" do
    test "returns a dispatch map or a :configuration error, never raises" do
      for_each_case(fn seed, tools ->
        case Dispatch.map(tools) do
          {:ok, map, _entries} ->
            assert is_map(map)

          {:error, %Error{kind: :configuration, message: message}} ->
            assert is_binary(message) and message != "",
                   "case #{seed}: a configuration error carried an empty message"
        end
      end)
    end

    test "every declared tool is in the map, once, under its spec's name" do
      for_each_case(fn seed, tools ->
        case Dispatch.map(tools) do
          {:ok, map, _entries} ->
            for {name, tool} <- map do
              assert is_binary(name) and name != "",
                     "case #{seed}: the map has a non-binary name #{inspect(name)}"

              assert %ToolSpec{name: ^name} = tool.spec,
                     "case #{seed}: #{inspect(name)} carries a spec named " <>
                       "#{inspect(tool.spec.name)}"
            end

          {:error, _error} ->
            :ok
        end
      end)
    end

    test "no entry's tool is dropped silently" do
      # The failure this pins: an entry that declares a tool but does not reach
      # the map. The model then reads "no tool named ..." for a tool the caller
      # did declare, which is a bug report aimed at the wrong layer.
      for_each_case(
        fn seed, tools ->
          case Dispatch.map(tools) do
            {:ok, map, _entries} ->
              declared =
                tools
                |> Enum.flat_map(&declared_names/1)
                |> Enum.uniq()

              assert Enum.sort(Map.keys(map)) == Enum.sort(declared),
                     "case #{seed}: declared #{inspect(declared)} but the map holds " <>
                       "#{inspect(Map.keys(map))}"

            {:error, _error} ->
              :ok
          end
        end,
        entries: :valid
      )
    end

    test "input_tools/1 and module/2 agree with the map" do
      for_each_case(fn seed, tools ->
        case Dispatch.map(tools) do
          {:ok, map, _entries} ->
            # Anchored on the module, not on the map: reading `marked?` out of
            # the map and comparing it to `input_tools/1` would pass whatever
            # `marked?` was set to, since both come from the same field.
            marked =
              for {name, tool} <- map,
                  tool.module != nil,
                  function_exported?(tool.module, :__agent_call_input__, 0),
                  do: name

            assert Dispatch.input_tools(map) == Enum.sort(marked),
                   "case #{seed}: input_tools/1 does not match the modules that " <>
                     "declare the input marker"

            for {name, tool} <- map do
              assert Dispatch.module(map, name) == tool.module,
                     "case #{seed}: module/2 disagrees for #{inspect(name)}"
            end

            assert Dispatch.module(map, "absent-name") == nil

          {:error, _error} ->
            :ok
        end
      end)
    end

    test "a duplicate name is refused rather than resolved by order" do
      # Two entries that both declare `forecast`: the map cannot hold both, and
      # choosing by list order would make dispatch depend on how the caller
      # happened to order the list.
      assert {:error, %Error{kind: :configuration, message: message}} =
               Dispatch.map([AgentCall.TestTools.Weather, AgentCall.TestTools.Duplicate])

      assert message =~ ~s(duplicate tool name "forecast")

      # The same, reached by a generated permutation: whichever side comes
      # first, the error names the tool and not the entry that happened to lose.
      for tools <- [
            [AgentCall.TestTools.Weather, AgentCall.TestTools.Duplicate],
            [AgentCall.TestTools.Duplicate, AgentCall.TestTools.Weather]
          ] do
        assert {:error, %Error{kind: :configuration, message: message}} = Dispatch.map(tools)
        assert message =~ ~s(duplicate tool name "forecast")
      end
    end

    test "a bare spec and a module that declare the same name are refused" do
      assert {:error, %Error{kind: :configuration, message: message}} =
               Dispatch.map([%ToolSpec{name: "echo"}, AgentCall.TestTools.Echo])

      assert message =~ ~s(duplicate tool name "echo")
      assert message =~ "a bare %LlmCall.ToolSpec{}"
    end
  end

  test "entries are the input with each runtime entry lowered and nothing else moved" do
    for_each_case(fn seed, tools ->
      case Dispatch.map(tools) do
        {:ok, _map, entries} ->
          expected =
            Enum.map(tools, fn
              %RuntimeTool{spec: spec} -> spec
              entry -> entry
            end)

          assert entries == expected,
                 "case #{seed}: lowering #{inspect(tools)} gave #{inspect(entries)}"

        {:error, _error} ->
          :ok
      end
    end)
  end

  test "a non-list tools value is a :configuration error" do
    for_each_case(
      fn seed, tools ->
        case Dispatch.map(tools) do
          {:error, %Error{kind: :configuration}} -> :ok
          {:ok, _map, _entries} -> flunk("case #{seed}: a non-list was accepted")
        end
      end,
      entries: :not_a_list
    )
  end

  # The names an entry declares, read from the tool module or the bare spec.
  # Used only to state the "nothing dropped" property; it deliberately mirrors
  # what `map/1` is expected to find rather than calling it.
  @doc false
  def run_runtime(_name, _args, _opts), do: {:ok, :ran}

  defp declared_names(%RuntimeTool{spec: %ToolSpec{name: name}}) when is_binary(name), do: [name]

  defp declared_names(%ToolSpec{name: name}) when is_binary(name), do: [name]

  defp declared_names({module, _opts}) when is_atom(module), do: declared_names(module)

  defp declared_names(module) when is_atom(module) do
    if function_exported?(module, :__tools__, 0) do
      Enum.map(module.__tools__(), & &1.name)
    else
      []
    end
  end

  defp declared_names(_entry), do: []

  defp for_each_case(fun, opts \\ []) do
    cases = Keyword.get(opts, :cases, cases())
    mode = Keyword.get(opts, :entries, :mixed)
    generator = Keyword.get(opts, :generator)

    seed =
      case System.get_env("PROP_SEED") do
        nil -> :rand.uniform(1_000_000)
        text -> String.to_integer(text)
      end

    :rand.seed(:exsss, {seed, seed + 1, seed + 2})

    for _ <- 1..cases do
      input = if generator, do: generator.(), else: tools(mode)

      try do
        fun.(seed, input)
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

  defp tools(mode) do
    case mode do
      :valid -> Enum.take_random(@valid_entries, :rand.uniform(min(4, length(@valid_entries))))
      :not_a_list -> not_a_list()
      :mixed -> mixed_tools()
    end
  end

  defp mixed_tools do
    size = :rand.uniform(4)

    if :rand.uniform(5) == 1 do
      improper(Enum.take_random(@valid_entries, size))
    else
      Enum.map(1..size, fn _ -> pick(@valid_entries ++ @invalid_entries) end)
    end
  end

  # A proper prefix with a non-list tail: `is_list/1` accepts it, and the reduce
  # would walk into a clause it has no clause for.
  defp improper(entries) do
    case entries do
      [] -> [pick(@valid_entries) | :tail]
      [first | rest] -> [first | if(rest == [], do: :tail, else: improper_tail(rest))]
    end
  end

  defp improper_tail([last]), do: [last | :tail]
  defp improper_tail([head | rest]), do: [head | improper_tail(rest)]

  defp not_a_list do
    pick([:not_a_list, 42, "tools", %{}, {:tools, []}, nil, %ToolSpec{name: "s"}])
  end

  defp pick(list), do: Enum.at(list, :rand.uniform(length(list)) - 1)
end
