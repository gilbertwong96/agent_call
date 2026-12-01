defmodule AgentCall.RuntimeTool do
  @moduledoc """
  A tool whose schema exists only at runtime, with the function that runs it.

  `tool_call` derives a tool's schema from `@spec` and `@doc` inside
  `@before_compile`, reading the `Docs` and `Dbgi` chunks — the two `mix release`
  strips. A tool that comes from an MCP server or an extension manifest therefore
  has no module to derive anything from: its schema is finished JSON Schema the
  caller already holds, and its runner is a function the caller already owns.
  This struct is that pair, and it is the only entry form that is `AgentCall`'s
  own rather than `LlmCall.Request`'s.

  `spec` is the `%LlmCall.ToolSpec{}` the model is offered, verbatim; nothing
  here derives, rewrites or validates it against a type. The entry is lowered to
  that spec before a request is built, so `%AgentCall.Pending{}` and
  `%AgentCall.Checkpoint{}` carry specs only and stay serializable. A resumed
  run re-supplies its runtime tools with `tools:`.

  `run` is called as `run.(name, arguments, tool_opts)` and answers what
  `ToolCall.run/4` answers:

    * `{:ok, term}` - rendered by `format_result:` exactly as a module's result;
    * `{:error, term}` - rendered as an `is_error` result the model can read;
    * `{:pending, %ToolCall.Approval.Request{}}` - pauses the run on the
      approval path; `AgentCall.resume/3` then re-invokes the same runner with
      `approval:` in `tool_opts`, so a runner decides whether a call needs a
      human and sees the answer.

  A raise, throw or exit from `run` becomes an `is_error` result carrying the
  reason, as a raising tool function does: the model can react to it, and the
  run is not lost to a caller's bug.

  `module` is an optional owner identifier, reported in `:tool_call_started` and
  carried in an approval request. The library never dispatches on it, and `nil`
  is the honest value for a tool that has no module.
  """

  @enforce_keys [:spec, :run]
  defstruct [:spec, :run, :module]

  @typedoc """
  What `run` answers: the same three outcomes `ToolCall.run/4` can produce.
  """
  @type outcome ::
          {:ok, term()} | {:error, term()} | {:pending, ToolCall.Approval.Request.t()}

  @typedoc """
  The runner: the tool's name, the decoded argument map, and the call options
  (`tool_opts:` plus a resume's `approval:`).
  """
  @type run :: (String.t(), map(), keyword() -> outcome())

  @type t :: %__MODULE__{
          spec: LlmCall.ToolSpec.t(),
          run: run(),
          module: module() | nil
        }

  @doc """
  Builds a runtime tool from its spec and its runner.

  The spec's `name` is the call's name and must be a non-empty binary; a runner
  that is not a 3-arity function is refused here rather than at the first call,
  because there is nothing the model could do with either mistake. `opts` accepts
  `module:` and nothing else: a misspelled owner would otherwise be dropped
  silently and reported as "no owner" later.
  """
  @spec new(LlmCall.ToolSpec.t(), run(), keyword()) :: t()
  def new(%LlmCall.ToolSpec{} = spec, run, opts \\ []) when is_function(run, 3) do
    %__MODULE__{spec: spec, run: run, module: Keyword.validate!(opts, [:module])[:module]}
  end
end
