defmodule AgentCall.Dispatch do
  @moduledoc """
  Builds the dispatch map and runs tool calls in the model's order.

  The map comes from the same modules `llm_call` expands into schemas, so it
  cannot drift from what the model was offered. A duplicate name would make the
  transcript unreplayable, so it is refused before the first request.
  """

  alias AgentCall.{Error, Options}
  alias LlmCall.{ToolResult, ToolSpec}

  @doc """
  Maps each declared tool name to its runner module.

  Accepts the same tool entries as `LlmCall.Request.tools`. A bare
  `%LlmCall.ToolSpec{}` declares a tool with no runner, so it contributes no map
  entry. A malformed entry, a module that is not a `ToolCall` module, a
  `describe/2` raise and a duplicate name are `:configuration` errors.
  """
  @spec map([LlmCall.Request.tool_entry()]) ::
          {:ok, %{String.t() => module()}} | {:error, Error.t()}
  def map(tools) when is_list(tools) do
    Enum.reduce_while(tools, {:ok, %{}}, fn entry, {:ok, map} ->
      with {:ok, described} <- describe(entry),
           {:ok, map} <- add(map, described) do
        {:cont, {:ok, map}}
      else
        {:error, _error} = error -> {:halt, error}
      end
    end)
  end

  def map(tools) do
    {:error, configuration("tools must be a list, got: #{inspect(tools)}")}
  end

  @doc """
  Runs `calls` in order through the modules in `tools`.

  A missing runner becomes an error result the model can read rather than an
  abort. Results keep the call order.
  """
  @spec run_serial([LlmCall.ToolCall.t()], %{String.t() => module()}, Options.t()) ::
          {:ok, [ToolResult.t()]}
          | {:pending, ToolCall.Approval.Request.t(), [ToolResult.t()], [LlmCall.ToolCall.t()]}
          | {:error, Error.t()}
  def run_serial(calls, tools, %Options{} = config) do
    dispatch(calls, tools, config, [])
  end

  defp dispatch([], _tools, _config, results), do: {:ok, Enum.reverse(results)}

  defp dispatch([call | remaining], tools, config, results) do
    case run_one(call, tools, config) do
      {:ok, result} -> dispatch(remaining, tools, config, [result | results])
      {:error, %Error{}} = error -> error
    end
  end

  defp run_one(%LlmCall.ToolCall{name: name} = call, tools, config) do
    case Map.fetch(tools, name) do
      {:ok, module} -> invoke(module, call, config)
      :error -> {:ok, result(call, "no tool named #{inspect(name)} is declared", true)}
    end
  end

  defp invoke(module, %LlmCall.ToolCall{name: name, arguments: arguments} = call, config) do
    case ToolCall.run(module, name, arguments, config.tool_opts) do
      {:ok, value} ->
        case config.format_result.(value) do
          content when is_binary(content) ->
            {:ok, result(call, content, false)}

          other ->
            {:error,
             %Error{
               kind: :tool,
               message:
                 "format_result/1 must return a binary for #{inspect(name)}, " <>
                   "got: #{inspect(other)}"
             }}
        end

      {:error, reason} ->
        {:ok, result(call, inspect(reason), true)}
    end
  end

  defp result(call, content, is_error) do
    %ToolResult{call_id: call.id, name: call.name, content: content, is_error: is_error}
  end

  defp describe(%ToolSpec{}), do: {:ok, []}
  defp describe({module, opts}) when is_atom(module) and is_list(opts), do: describe(module, opts)
  defp describe(module) when is_atom(module), do: describe(module, [])

  defp describe(entry) do
    {:error,
     configuration(
       "a tool entry must be a module, {module, opts} or %LlmCall.ToolSpec{}, " <>
         "got: #{inspect(entry)}"
     )}
  end

  defp describe(module, opts) do
    {:ok, ToolCall.describe(module, opts)}
  rescue
    error ->
      {:error, configuration("cannot describe #{inspect(module)}: #{Exception.message(error)}")}
  end

  defp add(map, described) do
    Enum.reduce_while(described, {:ok, map}, fn %{module: module, name: name}, {:ok, map} ->
      case Map.fetch(map, name) do
        :error ->
          {:cont, {:ok, Map.put(map, name, module)}}

        {:ok, existing} ->
          {:halt,
           {:error,
            configuration(
              "duplicate tool name #{inspect(name)} declared by " <>
                "#{inspect(existing)} and #{inspect(module)}"
            )}}
      end
    end)
  end

  defp configuration(message), do: %Error{kind: :configuration, message: message}
end
