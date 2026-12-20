defmodule AgentCall.ChatAliasCodec do
  @moduledoc false

  @behaviour LlmCall.Codec

  defdelegate info, to: LlmCall.Dialect.OpenAI.Chat
  defdelegate encode_request(request, config), to: LlmCall.Dialect.OpenAI.Chat
  defdelegate decode_response(term, config), to: LlmCall.Dialect.OpenAI.Chat
  defdelegate decode_error(payload, config), to: LlmCall.Dialect.OpenAI.Chat
  defdelegate validate_request(request, config), to: LlmCall.Dialect.OpenAI.Chat
  defdelegate init_stream(request, config), to: LlmCall.Dialect.OpenAI.Chat
  defdelegate decode_stream_event(term, config, state), to: LlmCall.Dialect.OpenAI.Chat
  defdelegate finish_stream(state, config), to: LlmCall.Dialect.OpenAI.Chat
  defdelegate capabilities(request, config), to: LlmCall.Dialect.OpenAI.Chat
end
