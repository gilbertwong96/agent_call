defmodule AgentCall.Error do
  @moduledoc """
  The single error type at the boundary.

  `:configuration` means the caller's inputs cannot be run; `:llm` means
  `llm_call` refused or failed the call, with the `%LlmCall.Error{}` in `cause`;
  `:tool` means the dispatcher itself is broken. Retryability is a property of
  the cause, not of this wrapper.
  """

  defstruct [:kind, :message, :cause]

  @type kind :: :configuration | :llm | :tool

  @type t :: %__MODULE__{kind: kind(), message: String.t() | nil, cause: term()}
end
