defmodule AgentCall.TypesTest do
  use ExUnit.Case, async: true

  test "Result defaults describe a run that has not started" do
    assert %AgentCall.Result{} = r = %AgentCall.Result{}
    assert r.run_id == nil
    assert r.response == nil
    assert r.transcript == []
    assert r.usage == nil
    assert r.steps == 0
    assert r.tool_calls == 0
    assert r.stop_reason == nil
    assert r.halt_reason == nil
  end

  test "Pending keeps the pause kind and payload, counters and last usage" do
    assert %AgentCall.Pending{} = p = %AgentCall.Pending{}
    assert p.kind == nil
    assert p.run_id == nil
    assert p.approval == nil
    assert p.input == nil
    assert p.transcript == []
    assert p.results == []
    assert p.remaining == []
    assert p.steps == 0
    assert p.tool_calls == 0
    assert p.usage == nil
    assert p.last_usage == nil
    assert Map.has_key?(p, :request)
  end

  test "Error and Event carry the documented shapes" do
    assert %AgentCall.Error{kind: nil, message: nil, cause: nil} = %AgentCall.Error{}

    assert %AgentCall.Event{type: nil, step: nil, run_id: nil, data: nil} =
             %AgentCall.Event{}
  end
end
