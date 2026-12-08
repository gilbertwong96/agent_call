defmodule AgentCall.OptionsPropertyTest do
  @moduledoc """
  Properties for the option matrix: what `AgentCall.Options` accepts, what it
  refuses, and the shape of what it answers.

  The module's promise is that a caller's keyword list is either runnable or a
  `:configuration` error naming the problem — never a raise, and never a provider
  `:validation` error for a key this library was supposed to check:

    * for any term, `run/1`, `resume/1` and `checkpoint/1` answer `{:ok, %Options{}}`
      or `{:error, %Error{kind: :configuration}}`;
    * a key outside the documented set is refused by every entry point, so a
      misspelled option cannot be forwarded to the provider;
    * every documented key refuses the values its docs call invalid;
    * an accepted run has a non-empty string `run_id`, and a supplied one is kept
      verbatim;
    * `resume/1` needs exactly one decision and refuses a repeated one, even when
      both values are individually valid — `Keyword.get/3` would otherwise mask
      the first;
    * a checkpoint is not a pause, so it refuses `resume/1`'s decision keys and
      `run_id:`.

  Cases come from a seeded `:rand` state; a failure prints the seed and
  `PROP_SEED=<seed>` reproduces it. `PROP_CASES` overrides the case count.
  """

  use ExUnit.Case, async: true

  alias AgentCall.{Error, Options}

  @base_keys [
    :max_steps,
    :max_concurrency,
    :stream,
    :tool_opts,
    :max_result_bytes,
    :format_result,
    :on_event,
    :provider_on_event,
    :context,
    :prompt,
    :cancel_when,
    :codec,
    :headers
  ]

  @run_keys [:run_id | @base_keys]
  @checkpoint_keys [:tools | @base_keys]
  @decisions [approval: :granted, approval: :denied, input: {:answer, 1}, input: {:cancel, :why}]

  @documented_keys Enum.uniq(@run_keys ++ @checkpoint_keys ++ [:approval, :input])
  @default_cases 300

  test "every entry point answers ok or a configuration error, never raises" do
    for_each_case(&arbitrary_options/0, fn seed, opts ->
      check_outcome(Options.run(opts), seed, "run/1 with #{inspect(opts)}")
      check_outcome(Options.resume(opts), seed, "resume/1 with #{inspect(opts)}")
      check_outcome(Options.checkpoint(opts), seed, "checkpoint/1 with #{inspect(opts)}")
    end)
  end

  test "a key outside the documented set is refused by every entry point" do
    for_each_case(&unknown_key/0, fn seed, key ->
      opts = [{key, 1}]

      assert_configuration(
        Options.run(opts),
        seed,
        "run/1 accepted the undocumented key #{inspect(key)}"
      )

      assert_configuration(
        Options.resume(opts),
        seed,
        "resume/1 accepted the undocumented key #{inspect(key)}"
      )

      assert_configuration(
        Options.checkpoint(opts),
        seed,
        "checkpoint/1 accepted the undocumented key #{inspect(key)}"
      )
    end)
  end

  test "every documented value in the accept set is accepted" do
    for key <- @run_keys, value <- valid_values(key) do
      assert {:ok, %Options{}} = Options.run([{key, value}]),
             "run/1 refused #{inspect(key)}: #{inspect(value)}"
    end

    for key <- @checkpoint_keys, value <- valid_values(key) do
      assert {:ok, %Options{}} = Options.checkpoint([{key, value}]),
             "checkpoint/1 refused #{inspect(key)}: #{inspect(value)}"
    end

    for {key, value} <- @decisions do
      assert {:ok, %Options{}} = Options.resume([{key, value}]),
             "resume/1 refused #{inspect(key)}: #{inspect(value)}"
    end

    assert {:ok, %Options{}} = Options.checkpoint([])
    assert {:ok, %Options{}} = Options.run([])
  end

  test "every documented key refuses the values its docs call invalid" do
    for key <- @run_keys, value <- invalid_values(key) do
      assert_configuration(
        Options.run([{key, value}]),
        0,
        "run/1 accepted #{inspect(key)}: #{inspect(value)}"
      )
    end

    for key <- @checkpoint_keys, value <- invalid_values(key) do
      assert_configuration(
        Options.checkpoint([{key, value}]),
        0,
        "checkpoint/1 accepted #{inspect(key)}: #{inspect(value)}"
      )
    end

    for key <- [:approval, :input], value <- invalid_values(key) do
      assert_configuration(
        Options.resume([{key, value}]),
        0,
        "resume/1 accepted #{inspect(key)}: #{inspect(value)}"
      )
    end

    for {decision, decision_value} <- @decisions,
        key <- @base_keys,
        value <- invalid_values(key) do
      assert_configuration(
        Options.resume([{decision, decision_value}, {key, value}]),
        0,
        "resume/1 accepted #{inspect(key)}: #{inspect(value)} beside a decision"
      )
    end
  end

  test "an accepted option reaches the struct it is validated into" do
    for key <- @run_keys -- [:run_id] do
      value = valid_value(key)

      assert {:ok, options} = Options.run([{key, value}]),
             "run/1 refused #{inspect(key)}: #{inspect(value)}"

      assert Map.get(options, key) == value,
             "run/1 accepted #{inspect(key)}: #{inspect(value)} but stored " <>
               "#{inspect(Map.get(options, key))}"
    end

    for {key, value} <- @decisions do
      assert {:ok, options} = Options.resume([{key, value}])
      assert Map.get(options, key) == value
    end

    for key <- @checkpoint_keys do
      value = valid_value(key)
      assert {:ok, options} = Options.checkpoint([{key, value}])
      assert Map.get(options, key) == value
    end
  end

  test "an accepted run has a non-empty string run_id, and a supplied one is kept" do
    for_each_case(&documented_options/0, fn seed, opts ->
      case Options.run(opts) do
        {:ok, %Options{run_id: run_id}} ->
          assert is_binary(run_id) and run_id != "",
                 "seed #{seed}: accepted #{inspect(opts)} with run_id #{inspect(run_id)}"

        {:error, %Error{kind: :configuration}} ->
          :ok
      end
    end)

    for run_id <- ["run_1", "a", String.duplicate("x", 200)] do
      assert {:ok, %Options{run_id: ^run_id}} = Options.run(run_id: run_id)
    end
  end

  test "resume/1 needs exactly one decision and refuses a repeated one" do
    for {key, value} <- @decisions do
      assert {:ok, %Options{}} = Options.resume([{key, value}])

      assert_configuration(Options.resume([]), 0, "resume/1 accepted no decision")

      assert_configuration(
        Options.resume([{key, value}, {key, value}]),
        0,
        "resume/1 accepted a repeated #{inspect(key)}"
      )

      other = if key == :approval, do: :input, else: :approval
      other_value = Enum.find_value(@decisions, fn {k, v} -> if k == other, do: v end)

      assert_configuration(
        Options.resume([{key, value}, {other, other_value}]),
        0,
        "resume/1 accepted both decisions"
      )
    end
  end

  test "checkpoint/1 refuses the decision keys and run_id:" do
    for {key, value} <- @decisions do
      assert_configuration(
        Options.checkpoint([{key, value}]),
        0,
        "checkpoint/1 accepted #{inspect(key)}"
      )
    end

    assert_configuration(Options.checkpoint(run_id: "run_1"), 0, "checkpoint/1 accepted run_id:")
  end

  defp check_outcome({:ok, %Options{}}, _seed, _label), do: :ok
  defp check_outcome({:error, %Error{kind: :configuration}}, _seed, _label), do: :ok

  defp check_outcome(other, seed, label) do
    flunk("seed #{seed}: #{label} answered #{inspect(other)}")
  end

  defp assert_configuration({:error, %Error{kind: :configuration}}, _seed, _label), do: :ok

  defp assert_configuration(other, seed, label) do
    flunk("seed #{seed}: #{label}, answered #{inspect(other)}")
  end

  # Any term a caller could pass: documented keys with values from either set,
  # sometimes repeated, sometimes a list that is not a keyword list at all.
  defp arbitrary_options do
    case :rand.uniform(4) do
      1 ->
        documented_options()

      2 ->
        documented_options_with_invalid_values()

      3 ->
        Enum.map(1..:rand.uniform(3), fn _ -> pick_any_key() end) |> Enum.map(&{&1, value(&1)})

      _ ->
        Enum.random([
          %{},
          [1, 2],
          [{1, 2}],
          :opts,
          "opts",
          nil,
          [{:max_steps, 1}, 2],
          [{:max_steps, 1} | :tail],
          [{:approval, :granted} | :tail],
          [{:run_id, "run_1"}, {:max_steps, 1}]
        ])
    end
  end

  defp documented_options do
    @run_keys
    |> Enum.filter(fn _key -> :rand.uniform(3) == 1 end)
    |> Enum.map(fn key -> {key, valid_value(key)} end)
  end

  defp documented_options_with_invalid_values do
    @run_keys
    |> Enum.filter(fn _key -> :rand.uniform(3) == 1 end)
    |> Enum.map(fn key -> {key, Enum.random([valid_value(key) | invalid_values(key)])} end)
  end

  defp pick_any_key, do: Enum.random(@documented_keys)

  defp value(key) do
    Enum.random(valid_values(key) ++ invalid_values(key))
  end

  defp unknown_key do
    "unknown_#{:rand.uniform(1_000_000)}" |> String.to_atom()
  end

  defp valid_value(:run_id), do: "run_1"
  defp valid_value(:max_steps), do: Enum.random([1, 8, :infinity])
  defp valid_value(:max_concurrency), do: Enum.random([1, 4])
  defp valid_value(:stream), do: Enum.random([true, false])
  defp valid_value(:tool_opts), do: []
  defp valid_value(:max_result_bytes), do: Enum.random([0, 8_192])
  defp valid_value(:format_result), do: &__MODULE__.render/1
  defp valid_value(:on_event), do: Enum.random([nil, &__MODULE__.event/1])
  defp valid_value(:provider_on_event), do: Enum.random([nil, &__MODULE__.provider_event/1])
  defp valid_value(:context), do: Enum.random([nil, &__MODULE__.context/2])
  defp valid_value(:prompt), do: Enum.random([nil, &__MODULE__.prompt/1])
  defp valid_value(:cancel_when), do: Enum.random([nil, &__MODULE__.cancel/1])
  defp valid_value(:codec), do: Enum.random([nil, :openai])
  defp valid_value(:headers), do: Enum.random([nil, [], [{"a", "b"}]])
  defp valid_value(:tools), do: Enum.random([nil, []])
  defp valid_value(:approval), do: Enum.random([:granted, :denied])
  defp valid_value(:input), do: Enum.random([{:answer, 1}, {:cancel, :why}])

  defp valid_values(key), do: Enum.uniq([valid_value(key)])

  defp invalid_values(:run_id), do: ["", 1, :run]
  defp invalid_values(:max_steps), do: [0, -1, 1.0, :forever, "8", nil]
  defp invalid_values(:max_concurrency), do: [0, -1, 1.0, :many, nil]
  defp invalid_values(:stream), do: [:yes, 1, nil, "true"]
  defp invalid_values(:tool_opts), do: [%{}, :none, nil, [1]]
  defp invalid_values(:max_result_bytes), do: [-1, 1.0, :infinity, nil]
  defp invalid_values(:format_result), do: [fn -> :ok end, fn _a, _b, _c -> :ok end, :render, nil]
  defp invalid_values(:on_event), do: [fn _a, _b -> :ok end, :event, 1]
  defp invalid_values(:provider_on_event), do: [fn _a, _b -> :ok end, :provider_event, 1]
  defp invalid_values(:context), do: [fn _a -> :ok end, :context, 1]
  defp invalid_values(:prompt), do: [fn _a, _b -> :ok end, :prompt, 1]
  defp invalid_values(:cancel_when), do: [fn _a, _b -> :ok end, :cancel, 1]
  defp invalid_values(:codec), do: ["openai", 1, [nil]]
  defp invalid_values(:headers), do: [[{"a", 1}], [{1, "b"}], [{"a", "b", "c"}], :headers, %{}]

  defp invalid_values(:tools), do: [%{}, :tools, "tools", 1]
  defp invalid_values(:approval), do: [:maybe, "granted", nil, true]
  defp invalid_values(:input), do: [{:answer}, {:cancel}, :answer, nil, {:other, 1}]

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

  @doc false
  def render(value), do: Kernel.inspect(value)

  @doc false
  def event(_event), do: :ok

  @doc false
  def provider_event(_event), do: :ok

  @doc false
  def context(_messages, _info), do: {:cont, []}

  @doc false
  def prompt(_info), do: {:answer, :ok}

  @doc false
  def cancel(_info), do: :cont
end
