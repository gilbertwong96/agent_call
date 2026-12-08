defmodule AgentCall.OptionMatrixTest do
  @moduledoc """
  The options that interact, crossed with each other.

  Every combination of reading mode, step budget, tool entry form, cancel phase
  and turn prompt must produce one of the four outcomes rather than a raise, and
  the `Result` it produces must survive `term_to_binary/1`: a caller stores a
  transcript, and a record that cannot be serialized is a record nobody can keep.
  The matrix asserts that it reaches three of the four outcomes, so a future edit
  that turns a whole dimension into one branch fails here instead of passing
  quietly.
  """

  use ExUnit.Case, async: false

  alias AgentCall.{Fixtures, RuntimeTool, TestHTTPServer, TestProvider}
  alias LlmCall.{Content, Message, Request, ToolSpec}

  setup do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "the option matrix neither crashes nor loses its outcome shape" do
    for stream <- [false, true],
        max_steps <- [1, :infinity],
        tool_set <- [:module, :runtime, :spec],
        cancel <- [nil, :turn, :stream],
        prompt <- [nil, :turn],
        provider <- [nil, :observer] do
      label = {stream, max_steps, tool_set, cancel, prompt, provider}

      TestHTTPServer.reset()

      TestHTTPServer.put_responses(turn_bodies(stream))

      opts =
        [
          stream: stream,
          max_steps: max_steps,
          cancel_when: cancel_policy(cancel),
          prompt: prompt_policy(prompt),
          provider_on_event: provider_policy(provider)
        ]
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)

      outcome = AgentCall.run(TestProvider.for_test(), request(tool_set), opts)
      {tag, _record} = outcome
      send(self(), {:tag, tag})

      assert tag in [:ok, :exhausted, :pending, :error],
             "#{inspect(label)}: #{inspect(outcome)}"

      case outcome do
        {tag, record} when tag in [:ok, :exhausted] ->
          assert :erlang.binary_to_term(:erlang.term_to_binary(record)) == record,
                 "#{inspect(label)}: the result is not portable"

        _other ->
          :ok
      end
    end

    tags = drain([])

    assert Enum.sort(Enum.uniq(tags)) == [:exhausted, :ok, :pending],
           "the matrix reached #{inspect(Enum.uniq(tags))}"
  end

  defp drain(acc) do
    receive do
      {:tag, tag} -> drain([tag | acc])
    after
      0 -> acc
    end
  end

  defp cancel_policy(nil), do: nil

  defp cancel_policy(:turn) do
    fn
      %{phase: :turn} -> {:cancel, :early}
      _info -> :cont
    end
  end

  defp cancel_policy(:stream) do
    fn
      %{phase: :stream, stream: %{text_bytes: bytes}} when bytes > 0 -> {:cancel, :esc}
      _info -> :cont
    end
  end

  defp prompt_policy(nil), do: nil

  defp prompt_policy(:turn) do
    fn
      %{phase: :turn} -> {:ask, :who}
      _info -> :cont
    end
  end

  # The matrix checks that a combination keeps its outcome shape, so the observer
  # observes nothing: whether an event reached it is
  # `AgentCall.ProviderOnEventTest`'s business.
  defp provider_policy(nil), do: nil
  defp provider_policy(:observer), do: fn _event -> :ok end

  defp request(tool_set) do
    %Request{
      model: "test",
      messages: [%Message{role: :user, content: [%Content.Text{text: "go"}]}],
      tools: tools(tool_set)
    }
  end

  defp tools(:module), do: [AgentCall.TestTools.Echo]

  defp tools(:spec), do: [%ToolSpec{name: "echo"}]

  defp tools(:runtime) do
    [
      RuntimeTool.new(
        %ToolSpec{
          name: "echo",
          description: "echo",
          parameters: %{"type" => "object", "properties" => %{"text" => %{"type" => "string"}}}
        },
        fn "echo", args, _opts -> {:ok, args["text"]} end
      )
    ]
  end

  defp turn_bodies(false) do
    [
      response(Fixtures.openai_chat_tool_call("echo", %{"text" => "hi"})),
      response(Fixtures.openai_chat_text("done"))
    ]
  end

  defp turn_bodies(true) do
    [
      stream(Fixtures.openai_chat_tool_call_stream("echo", %{"text" => "hi"})),
      stream(Fixtures.openai_chat_text_stream(["done"]))
    ]
  end

  defp stream(body),
    do: {:ok, %{status: 200, headers: [{"content-type", "text/event-stream"}], body: body}}

  defp response(body),
    do: {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}
end
