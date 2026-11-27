# The public surface of agent_call. No architectural constraints are encoded
# yet: this one layer and the absence of forbidden edges mean `reach.check
# --arch` guards the config's shape, not a dependency boundary between internal
# modules. Add layers and forbidden edges here when a boundary needs enforcing.
[
  layers: [
    public: [
      "AgentCall",
      "AgentCall.Result",
      "AgentCall.Pending",
      "AgentCall.Checkpoint",
      "AgentCall.Error",
      "AgentCall.Event",
      "AgentCall.Context",
      "AgentCall.Input",
      "AgentCall.Thread",
      "AgentCall.Cancel",
      "AgentCall.AgentTool"
    ]
  ]
]
