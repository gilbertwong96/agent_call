defmodule AgentCallTest do
  use ExUnit.Case
  doctest AgentCall

  test "greets the world" do
    assert AgentCall.hello() == :world
  end
end
