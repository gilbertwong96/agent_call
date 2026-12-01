defmodule AgentCall.InputTest do
  use ExUnit.Case, async: true

  alias AgentCall.{Error, Input, Options, Pending, Result}

  defmodule Ask do
    use AgentCall.Input

    @doc "Ask the user. ## Parameters * `question` - question * `options` - choices"
    @spec ask(question :: String.t(), options :: [String.t()]) :: :ok
    def ask(_question, _options), do: :ok
  end

  test "a marked module is an input tool and keeps its schema" do
    assert Ask.__agent_call_input__()
    assert [%{name: "ask", parameters: params}] = ToolCall.describe(Ask)
    assert params["properties"]["question"] == %{"type" => "string"}
  end

  test "a marked module still runs normally outside AgentCall" do
    assert Ask.ask("why?", ["a", "b"]) == :ok
  end

  test "Pending and halt_reason carry the new kinds" do
    assert %Pending{kind: nil, input: nil, approval: nil} = %Pending{}

    assert %Input{
             source: nil,
             target: nil,
             call: nil,
             spec: nil,
             prompt: nil,
             inserted_at: nil
           } = %Input{}

    _ = %Result{halt_reason: {:input, :closed}}
  end

  test "resume requires exactly one decision" do
    assert {:error, %Error{kind: :configuration}} = Options.resume([])

    assert {:error, %Error{kind: :configuration}} =
             Options.resume(approval: :granted, input: {:answer, "x"})

    assert {:ok, %Options{approval: :granted, input: nil}} = Options.resume(approval: :granted)

    assert {:ok, %Options{approval: nil, input: {:answer, "x"}}} =
             Options.resume(input: {:answer, "x"})

    assert {:ok, %Options{input: {:cancel, :closed}}} = Options.resume(input: {:cancel, :closed})
    assert {:error, %Error{kind: :configuration}} = Options.resume(input: :bad)
    assert {:error, %Error{kind: :configuration}} = Options.resume(input: {:maybe, :closed})

    # A repeated key would hide one of two contradictory decisions.
    assert {:error, %Error{kind: :configuration, message: duplicate_approval}} =
             Options.resume(approval: :granted, approval: :denied)

    assert duplicate_approval =~ "duplicate option: :approval"

    assert {:error, %Error{kind: :configuration, message: duplicate_input}} =
             Options.resume(input: {:answer, "a"}, input: {:cancel, :closed})

    assert duplicate_input =~ "duplicate option: :input"
  end

  test "decide/2 names a prompt that is not a function instead of crashing" do
    assert {:error, %Error{kind: :configuration, message: message}} =
             AgentCall.Input.decide(:nope, %{})

    assert message =~ "1-arity function"
  end

  test "prompt is a 1-arity function or nil" do
    assert {:ok, %Options{prompt: nil}} = Options.run([])

    assert {:ok, %Options{prompt: prompt}} = Options.run(prompt: fn _info -> :cont end)
    assert is_function(prompt, 1)

    assert {:ok, %Options{prompt: resumed_prompt}} =
             Options.resume(approval: :granted, prompt: fn _info -> :cont end)

    assert is_function(resumed_prompt, 1)

    assert {:error, %Error{kind: :configuration}} = Options.run(prompt: :bad)

    assert {:error, %Error{kind: :configuration}} =
             Options.run(prompt: fn _info, _state -> :cont end)
  end
end
