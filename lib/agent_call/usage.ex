defmodule AgentCall.Usage do
  @moduledoc """
  Nil-preserving token totals.

  `%LlmCall.Usage{}` uses `nil` per field to mean "not reported", so a total
  skips `nil` instead of coercing it to `0`: a field that is `nil` on every side
  stays `nil`, and a run where no step reported usage has `usage: nil`, not a
  zeroed struct.
  """

  # Derived from the dependency's struct so a field `llm_call` adds is summed
  # rather than silently dropped from every total.
  @fields Map.keys(%LlmCall.Usage{}) -- [:__struct__]

  @doc """
  Adds two usage reports field by field, skipping `nil`.

  Returns `nil` when no field on either side was reported, so a provider that
  sends an empty usage object is not mistaken for a zero token count.
  """
  @spec add(LlmCall.Usage.t() | nil, LlmCall.Usage.t() | nil) :: LlmCall.Usage.t() | nil
  def add(nil, nil), do: nil
  def add(nil, %LlmCall.Usage{} = usage), do: normalize(usage)
  def add(%LlmCall.Usage{} = usage, nil), do: normalize(usage)

  def add(%LlmCall.Usage{} = left, %LlmCall.Usage{} = right) do
    sums = Map.new(@fields, fn field -> {field, add_field(left, right, field)} end)

    normalize(struct(LlmCall.Usage, sums))
  end

  @doc """
  Sums any number of usage reports, starting from `nil`.
  """
  @spec sum([LlmCall.Usage.t() | nil]) :: LlmCall.Usage.t() | nil
  def sum(usages) do
    Enum.reduce(usages, nil, &add/2)
  end

  defp normalize(%LlmCall.Usage{} = usage) do
    if Enum.all?(@fields, &is_nil(Map.get(usage, &1))) do
      nil
    else
      usage
    end
  end

  defp add_field(left, right, field) do
    sum_tokens(Map.get(left, field), Map.get(right, field))
  end

  defp sum_tokens(nil, nil), do: nil
  defp sum_tokens(nil, right), do: right
  defp sum_tokens(left, nil), do: left
  defp sum_tokens(left, right), do: left + right
end
