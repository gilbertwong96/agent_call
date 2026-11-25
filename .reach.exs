# The public surface of agent_call. Add internal layers and forbidden
# dependency edges here as the internal modules grow.
[
  layers: [
    public: [
      "AgentCall",
      "AgentCall.Result",
      "AgentCall.Pending",
      "AgentCall.Error",
      "AgentCall.Event",
      "AgentCall.Context"
    ]
  ]
]
