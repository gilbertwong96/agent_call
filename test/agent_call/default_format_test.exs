defmodule AgentCall.DefaultFormatTest do
  use ExUnit.Case, async: true

  test "renders a binary verbatim, including empty and whitespace-only" do
    assert AgentCall.default_format("hello") == "hello"
    assert AgentCall.default_format("") == ""
    assert AgentCall.default_format(" \n\t") == " \n\t"
  end

  test "inspects everything else without printable or collection limits" do
    long = String.duplicate("a", 5_000)
    value = 1..100 |> Map.new(&{&1, &1}) |> Map.put(:text, long)

    rendered = AgentCall.default_format(value)

    assert rendered =~ long
    assert rendered =~ "100 => 100"
    refute rendered =~ "..."
  end
end
