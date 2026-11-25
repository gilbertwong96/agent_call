defmodule AgentCall do
  @moduledoc """
  A stateless tool loop over `LlmCall`.

  See `docs/design.md` for the contract.
  """

  @doc """
  Renders a tool's return value as the text the model sees.

  A binary is rendered verbatim; everything else is inspected without printable
  or collection limits, because a truncated map is a different bug than a large
  one.
  """
  @spec default_format(term()) :: String.t()
  def default_format(value) when is_binary(value), do: value

  def default_format(value) do
    inspect(value, printable_limit: :infinity, limit: :infinity)
  end
end
