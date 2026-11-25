# Public surface of agent_call. Task 12 finalizes the internal layers and
# forbidden dependency directions once those modules exist.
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
