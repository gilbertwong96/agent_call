defmodule AgentCall.ExampleTest do
  use ExUnit.Case, async: true

  alias AgentCall.Example
  alias LlmCall.{Content, Message, ToolResult}

  defp user(text), do: %Message{role: :user, content: [%Content.Text{text: text}]}

  defp assistant, do: %Message{role: :assistant, content: []}

  defp tool_result do
    %Message{
      role: :user,
      content: [
        %ToolResult{call_id: "call_1", name: "echo", content: "one", is_error: false}
      ]
    }
  end

  test "thread context keeps the old transcript when the recent tail has no clean user turn" do
    messages = [user("old") | List.duplicate(tool_result(), 20)]

    assert {:cont, ^messages} = Example.thread_context(messages, %{})
  end

  test "thread context drops to a clean user turn inside the recent tail" do
    messages = [user("old")] ++ List.duplicate(tool_result(), 20) ++ [user("recent")]

    assert {:cont, [%Message{role: :user, content: [%Content.Text{text: "recent"}]}]} =
             Example.thread_context(messages, %{})
  end

  test "thread context keeps a safe suffix with assistant/tool pairing" do
    tail = [user("recent"), assistant(), tool_result()]
    messages = [user("old")] ++ List.duplicate(tool_result(), 19) ++ tail

    assert {:cont, ^tail} = Example.thread_context(messages, %{})
  end
end
