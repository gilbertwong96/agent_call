defmodule AgentCall.ContextFitPropertyTest do
  @moduledoc """
  Properties for `AgentCall.Context.fit/3`, the gate every `context:` policy
  answer goes through.

  The policy is caller code, so the library's promise is that a bad answer is a
  `:configuration` error at the boundary and never a crash of the run, and that a
  good answer reaches the loop exactly as written:

    * `nil` passes the messages through untouched — no copy, no filtering;
    * exactly three decision shapes are accepted, `{:cont, messages}`,
      `{:cont, messages, entries}` and `{:redirect, client, request}`, plus
      `{:stop, reason}`, and everything else answers
      `{:error, %Error{kind: :configuration}}`;
    * `{:cont, messages}` needs a non-empty list of `%LlmCall.Message{}`, in the
      order given — a policy that reorders them gets the reorder, and one that
      drops the last message is not repaired here;
    * `entries` is `nil` or a list, and is returned as written, so a policy's tool
      list cannot drift from the messages it was decided for;
    * a redirect is returned as written, client and request together, so the
      loop sends the pair the policy chose and not a rebuilt one;
    * a policy that raises, throws or exits is a `:configuration` error carrying
      the cause, not an exception out of the run;
    * `{:stop, reason}` keeps the reason term exactly.

  The generator draws policy answers from a pool that includes the malformed
  shapes a typed caller cannot write: empty message lists, lists mixing messages
  with other terms, `entries` that are not lists, tuples of the wrong size, and
  bare terms.

  Cases come from a seeded `:rand` state; a failure prints the seed and
  `PROP_SEED=<seed>` reproduces it. `PROP_CASES` overrides the case count.
  """

  use ExUnit.Case, async: true

  alias AgentCall.{Context, Error}
  alias LlmCall.Message

  @default_cases 300
  @info %{step: 1, max_steps: 8, usage: nil, request: %LlmCall.Request{}}

  test "nil passes the messages through untouched" do
    for_each_case(&messages/0, fn seed, messages ->
      assert Context.fit(nil, messages, @info) == {:ok, messages},
             "seed #{seed}: the pass-through policy changed #{inspect(messages)}"
    end)
  end

  test "an accepted cont returns the messages it was given, in order" do
    for_each_case(&valid_messages/0, fn seed, messages ->
      assert Context.fit(fn _messages, _info -> {:cont, messages} end, [], @info) ==
               {:ok, messages},
             "seed #{seed}: {:cont, messages} with #{inspect(messages)} was not returned as given"
    end)
  end

  test "entries are returned as written, so they cannot drift from the messages" do
    for_each_case(&entries/0, fn seed, entries ->
      messages = valid_messages()

      assert Context.fit(fn _messages, _info -> {:cont, messages, entries} end, [], @info) ==
               {:ok, messages, entries},
             "seed #{seed}: {:cont, messages, #{inspect(entries)}} was not returned as given"
    end)
  end

  test "a redirect is returned as written, client and request together" do
    for_each_case(&redirect/0, fn seed, {client, request} ->
      assert Context.fit(fn _messages, _info -> {:redirect, client, request} end, [], @info) ==
               {:redirect, client, request},
             "seed #{seed}: a redirect to #{inspect(request.model)} was not returned as given"
    end)
  end

  test "every other policy answer is a configuration error, never a raise" do
    for_each_case(&malformed_answer/0, fn seed, answer ->
      assert {:error, %Error{kind: :configuration}} =
               Context.fit(fn _messages, _info -> answer end, [], @info),
             "seed #{seed}: #{inspect(answer)} was not refused as a configuration error"
    end)
  end

  test "a raising, throwing or exiting policy is a configuration error" do
    for_each_case(&failure/0, fn seed, {kind, value} ->
      policy = fn _messages, _info -> fail(kind, value) end

      assert {:error, %Error{kind: :configuration} = error} = Context.fit(policy, [], @info),
             "seed #{seed}: a #{kind} policy was not a configuration error"

      if kind == :raise do
        assert error.cause != nil, "seed #{seed}: the cause of a raising policy was dropped"
      end
    end)
  end

  test "{:stop, reason} keeps the reason term exactly" do
    for_each_case(&reason/0, fn seed, reason ->
      assert Context.fit(fn _messages, _info -> {:stop, reason} end, [], @info) == {:stop, reason},
             "seed #{seed}: {:stop, #{inspect(reason)}} was not returned as given"
    end)
  end

  defp fail(:raise, value), do: raise(value)
  defp fail(:throw, value), do: throw(value)
  defp fail(:exit, value), do: exit(value)

  defp messages do
    Enum.random([
      [],
      valid_messages(),
      [%Message{role: :user, content: []}, %Message{role: :assistant, content: []}]
    ])
  end

  defp valid_messages do
    Enum.map(1..:rand.uniform(3), fn _ ->
      %Message{role: Enum.random([:user, :assistant]), content: []}
    end)
  end

  defp entries do
    Enum.random([nil, [], List.duplicate(:entry, :rand.uniform(3))])
  end

  defp redirect do
    {%LlmCall.Client{
       base_url: Enum.random(["http://127.0.0.1:1", "https://api.example.com"]),
       headers: Enum.random([[], [{"x-test", "1"}]]),
       timeout: Enum.random([1_000, 60_000])
     }, valid_request()}
  end

  defp valid_request do
    %LlmCall.Request{
      model: Enum.random(["small", "large"]),
      messages: valid_messages(),
      tools: List.wrap(entries())
    }
  end

  defp malformed_answer do
    request = valid_request()

    Enum.random([
      [],
      :ok,
      nil,
      %{},
      {:cont},
      {:cont, []},
      {:cont, [%Message{}, "not a message"]},
      {:cont, [:message]},
      {:cont, valid_messages(), :not_a_list},
      {:cont, valid_messages(), %{}},
      {:cont, valid_messages(), :not_a_list, :extra},
      {:stop},
      {:stop, :reason, :extra},
      {:answer, :x},
      {:cont, :messages},
      {:redirect},
      {:redirect, :not_a_client, request},
      {:redirect, %LlmCall.Client{}, :not_a_request},
      {:redirect, %LlmCall.Client{}, %{request | messages: []}},
      {:redirect, %LlmCall.Client{}, %{request | messages: [:not_a_message]}},
      {:redirect, %LlmCall.Client{}, %{request | tools: :not_a_list}}
    ])
  end

  defp failure do
    {Enum.random([:raise, :throw, :exit]), Enum.random([RuntimeError, ArgumentError, :boom])}
  end

  defp reason do
    Enum.random([:budget, nil, {:context, :window}, %{}])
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
