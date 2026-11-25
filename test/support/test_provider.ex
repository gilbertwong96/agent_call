defmodule AgentCall.TestProvider do
  @moduledoc """
  The provider every integration test points at the fixture server.

  `for_test/1` calls the generated `client/1`; it is a helper, not a second
  client, so it cannot recurse into itself. `codec:` is a call option, not a
  client option: pass it to `LlmCall.complete/3` or `AgentCall.run/3`.
  """

  use LlmCall.Provider,
    base_url: "http://127.0.0.1",
    auth: :bearer,
    codecs: [
      chat: LlmCall.Dialect.OpenAI.Chat,
      anthropic: LlmCall.Dialect.Anthropic.Messages,
      gemini: LlmCall.Dialect.Gemini.GenerateContent,
      responses: LlmCall.Dialect.OpenAI.Responses
    ]

  def for_test(opts \\ []) do
    client(
      Keyword.merge(
        [api_key: "test", base_url: AgentCall.TestHTTPServer.url()],
        opts
      )
    )
  end
end
