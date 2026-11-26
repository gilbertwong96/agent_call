defmodule AgentCall.TestTools do
  @moduledoc """
  Stub `ToolCall` modules covering the dispatch and loop edges.

  Every tool declares `@doc` and `@spec`, because `ToolCall.describe/2` derives
  the schema from them.
  """

  defmodule Echo do
    @moduledoc false

    use ToolCall

    @doc "Echo text. ## Parameters * `text` - text"
    @spec echo(text :: String.t()) :: {:ok, String.t()}
    def echo(text), do: {:ok, text}
  end

  defmodule Fail do
    @moduledoc false

    use ToolCall

    @doc "Always answer an error."
    @spec fail() :: {:error, :nope}
    def fail, do: {:error, :nope}
  end

  defmodule LongFail do
    @moduledoc false

    use ToolCall

    @doc """
    Answer an error whose reason is the given text.

    ## Parameters
      * `text` - the failure reason
    """
    @spec long_fail(text :: String.t()) :: {:error, String.t()}
    def long_fail(text), do: {:error, text}
  end

  defmodule Boom do
    @moduledoc false

    use ToolCall

    @doc "Always raise."
    @spec boom() :: no_return()
    def boom, do: raise("boom")
  end

  defmodule Kill do
    @moduledoc false

    use ToolCall

    @doc "Kill the process that runs the call."
    @spec kill() :: no_return()
    def kill, do: Process.exit(self(), :kill)
  end

  defmodule Empty do
    @moduledoc false

    use ToolCall

    @doc "Answer empty text."
    @spec empty() :: {:ok, String.t()}
    def empty, do: {:ok, ""}
  end

  defmodule Huge do
    @moduledoc false

    use ToolCall

    @padding 10_000

    @doc """
    Answer text larger than the default result cap.

    ## Parameters
      * `text` - the prefix
    """
    @spec huge(text :: String.t()) :: {:ok, String.t()}
    def huge(text), do: {:ok, text <> String.duplicate("x", @padding)}
  end

  defmodule Slow do
    @moduledoc false

    use ToolCall

    @doc """
    Sleep before answering.

    ## Parameters
      * `ms` - milliseconds to sleep
    """
    @spec slow(ms :: non_neg_integer()) :: {:ok, String.t()}
    def slow(ms) do
      Process.sleep(ms)
      {:ok, "slept"}
    end
  end

  defmodule Gated do
    @moduledoc false

    use ToolCall, approval: AgentCall.TestTools.GatedApproval

    @doc "Ask for approval. ## Parameters * `text` - text"
    @spec gated(text :: String.t()) :: {:ok, String.t()}
    def gated(text), do: {:ok, text}
  end

  defmodule GatedApproval do
    @moduledoc false

    @behaviour ToolCall.Approval

    @impl true
    def check(_tool, _args, _context), do: {:required, :human}
  end

  defmodule ThrowingApproval do
    @moduledoc """
    An approval policy that throws instead of deciding.

    It stands in for caller code that breaks inside `ToolCall.run/4` after the
    resolve step, which is the dispatcher's `:tool` error rather than a result.
    """

    @behaviour ToolCall.Approval

    @impl true
    @spec check(ToolCall.IR.Tool.t(), map(), term()) :: no_return()
    def check(_tool, _args, _context), do: throw(:approval_policy_threw)
  end

  defmodule Weather do
    @moduledoc false

    use ToolCall

    @doc """
    Forecast for a city.

    ## Parameters
      * `city` - city name
    """
    @spec forecast(city :: String.t()) :: {:ok, %{city: String.t()}}
    def forecast(city), do: {:ok, %{city: city}}
  end

  defmodule Duplicate do
    @moduledoc false

    use ToolCall

    @doc """
    Forecast for a city, from a second module under the same tool name.

    ## Parameters
      * `city` - city name
    """
    @spec forecast(city :: String.t()) :: {:ok, %{city: String.t()}}
    def forecast(city), do: {:ok, %{city: String.trim(city)}}
  end

  defmodule Counter do
    @moduledoc """
    Executions recorded by `AgentCall.TestTools.Counting`.

    A tool that records its own calls is how a dispatch test proves the loop did
    not invoke a call it rendered as an error or left pending. The Agent is named
    after this module, so a test starts one process and reads it back without
    threading a pid through the tool.
    """

    @spec start() :: {:ok, pid()}
    def start, do: Agent.start(fn -> 0 end, name: __MODULE__)

    @spec increment() :: :ok
    def increment, do: Agent.update(__MODULE__, &(&1 + 1))

    @spec calls() :: non_neg_integer()
    def calls, do: Agent.get(__MODULE__, & &1)
  end

  defmodule Counting do
    @moduledoc false

    use ToolCall

    @doc """
    Count the call, then echo the text.

    ## Parameters
      * `text` - text
    """
    @spec count(text :: String.t()) :: {:ok, String.t()}
    def count(text) do
      AgentCall.TestTools.Counter.increment()
      {:ok, text}
    end
  end

  defmodule Ask do
    @moduledoc """
    A marked input tool.

    Inside `AgentCall` a call pauses instead of running, so the function records
    every invocation in `AgentCall.TestTools.Counter`; a test that expects a
    pause fails loudly if the dispatch ran it anyway.
    """

    use AgentCall.Input

    @doc """
    Ask the user to choose.

    ## Parameters
      * `question` - the question
      * `options` - the choices
    """
    @spec ask(question :: String.t(), options :: [String.t()]) :: {:ok, String.t()}
    def ask(question, options) do
      AgentCall.TestTools.Counter.increment()
      {:ok, question <> " -> " <> Enum.join(options, ", ")}
    end
  end

  defmodule Preferences do
    @moduledoc """
    A marked input module with two tools, proving every tool it declares is an
    input tool.

    The tool names do not collide with `TestTools.Ask`'s `ask`, so a test can
    put both modules in one `request.tools`. Each function records an invocation
    in `AgentCall.TestTools.Counter`, so a test that expects a pause fails if the
    dispatch ran either.
    """

    use AgentCall.Input

    @doc "Ask which environment. ## Parameters * `question` - the question"
    @spec environment(question :: String.t()) :: {:ok, String.t()}
    def environment(question) do
      AgentCall.TestTools.Counter.increment()
      {:ok, question}
    end

    @doc "Ask for a confirmation. ## Parameters * `answer` - the answer"
    @spec confirm(answer :: String.t()) :: {:ok, String.t()}
    def confirm(answer) do
      AgentCall.TestTools.Counter.increment()
      {:ok, answer}
    end
  end
end
