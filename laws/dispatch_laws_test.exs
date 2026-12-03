defmodule Laws.DispatchLawsTest do
  use ExUnit.Case, async: false
  use Lynx.Case

  laws "dispatch lookups" do
    law absent_name(name),
      requires: is_binary(name),
      expects: AgentCall.Dispatch.module(%{}, name) == nil,
      proof: ~LEAN"""
      have h : AgentCall.Dispatch.«module/2» (Lynx.Term.map []) name =
          .ok (Lynx.Term.atom "nil") := by
        simp [AgentCall.Dispatch.«module/2», Erlang.maps.«find/2», Lynx.Term.mapLookup]
      simp [«absent_name:ensures/1», h, Erlang.erlang.«==/2»]
      """

    law declared_owner(owner),
      requires: is_nil(owner) or is_atom(owner),
      expects:
        AgentCall.Dispatch.module(%{"echo" => Laws.Support.tool(owner, nil, false)}, "echo") ==
          owner,
      proof: ~LEAN"""
      simp [«declared_owner:ensures/1», AgentCall.Dispatch.«module/2», Laws.Support.«tool/3»,
        Erlang.maps.«find/2», Lynx.Term.mapLookup, Lynx.Term.equalExact,
        Lynx.Term.getMapKeys, Erlang.erlang.«==/2», Erlang.erlang.«is_atom/1»]
      """
  end

  test "every law holds for a concrete sample" do
    assert absent_name("echo")
    assert declared_owner(nil)
    assert declared_owner(:owner)
  end
end
