defmodule AgentCall.Options do
  @moduledoc """
  The validated options of a run or a resumed run.

  `run/1` fills in the defaults from design §9.1, §23.1 and §23.2; `resume/1`
  additionally requires exactly one decision for the pause, `approval:` or
  `input:`. Every key is checked against the documented set here rather than
  forwarded: `llm_call` would reject an unknown key as a provider `:validation`
  error, which reads as the wrong thing.

  `run/1` generates a `run_id:` when none is given; `resume/1` and
  `checkpoint/1` do not accept one, because a resumed run keeps the record's id.
  `checkpoint/1` also rejects the approval/input decision a pause takes: a
  checkpoint never paused.

  `max_steps:` is a positive integer or `:infinity`. `:infinity` removes the
  cap, which leaves the `context:` and `cancel_when:` policies as the only stops;
  the loop itself never ends a run the caller did not bound.

  `resume/1` and `checkpoint/1` also accept `tools:`, the
  `%AgentCall.RuntimeTool{}` entries whose runners a stored request has lost.
  `run/1` does not: at run time the tools are the request's own.

  `provider_on_event:` is the raw provider stream: it is forwarded to
  `LlmCall.stream/3` as `on_event:` and fires only with `stream: true`, because
  the other reading mode calls `LlmCall.complete/3`, which takes no hook. A
  raise, throw or exit from it is caught and ignored, like `on_event:`: an
  observer cannot change a run's outcome.
  """

  alias AgentCall.Error

  @base_options [
    :max_steps,
    :max_concurrency,
    :stream,
    :tool_opts,
    :max_result_bytes,
    :format_result,
    :on_event,
    :provider_on_event,
    :context,
    :prompt,
    :cancel_when,
    :codec,
    :headers
  ]

  @run_options [:run_id | @base_options]

  # `tools:` re-supplies the runtime tools a paused run was started with. It is
  # not a run option: `run/3` takes its tools from `request.tools`, which are the
  # entries the model is offered, and only a stored request has lost the runners.
  @resume_options [:approval, :input, :tools | @base_options]

  @checkpoint_options [:tools | @base_options]

  defstruct max_steps: 8,
            max_concurrency: 1,
            stream: false,
            tool_opts: [],
            max_result_bytes: 8_192,
            format_result: &AgentCall.default_format/2,
            on_event: nil,
            provider_on_event: nil,
            context: nil,
            prompt: nil,
            cancel_when: nil,
            run_id: nil,
            codec: nil,
            headers: [],
            approval: nil,
            input: nil,
            tools: nil

  @type approval :: :granted | :denied
  @type input :: {:answer, term()} | {:cancel, term()}

  @type t :: %__MODULE__{
          max_steps: pos_integer() | :infinity,
          max_concurrency: pos_integer(),
          stream: boolean(),
          tool_opts: keyword(),
          max_result_bytes: non_neg_integer(),
          format_result: (term() -> String.t()) | (term(), non_neg_integer() -> String.t()),
          on_event: (AgentCall.Event.t() -> any()) | nil,
          provider_on_event: (LlmCall.StreamEvent.t() -> any()) | nil,
          context:
            ([LlmCall.Message.t()], AgentCall.Context.info() -> AgentCall.Context.decision())
            | nil,
          prompt: (AgentCall.Input.info() -> AgentCall.Input.decision()) | nil,
          cancel_when: (AgentCall.Cancel.info() -> AgentCall.Cancel.decision()) | nil,
          run_id: String.t() | nil,
          codec: atom() | nil,
          headers: [{String.t(), String.t()}] | nil,
          approval: approval() | nil,
          input: input() | nil,
          tools: [AgentCall.RuntimeTool.t()] | nil
        }

  @doc """
  Validates the options of a run and gives it a run id.

  A supplied `run_id:` is kept; `nil` generates one, so every accepted run has a
  string id on its result, pending pause and events.
  """
  @spec run(keyword()) :: {:ok, t()} | {:error, Error.t()}
  def run(opts) do
    with :ok <- validate(opts, @run_options) do
      config = struct(__MODULE__, opts)
      {:ok, %{config | run_id: config.run_id || generated_run_id()}}
    end
  end

  @doc """
  Validates the options of a resumed run.

  Exactly one of `approval:` (`:granted` or `:denied`) or `input:`
  (`{:answer, term}` or `{:cancel, term}`) is required: a resumed run continues
  the pause with the caller's decision, so there is no meaningful default.
  Which decision is valid depends on `Pending.kind`; `AgentCall.resume/3` matches
  the two and refuses a decision the pause did not ask for.
  """
  @spec resume(keyword()) :: {:ok, t()} | {:error, Error.t()}
  def resume(opts) do
    with :ok <- validate(opts, @resume_options),
         :ok <- validate_decision(opts) do
      {:ok, struct(__MODULE__, opts)}
    end
  end

  @doc """
  Validates the options of a run resumed from a checkpoint.

  A checkpoint never paused, so it accepts the run options of `run/3` except
  `run_id:` and takes no approval/input decision. The checkpoint supplies its
  own `run_id`.
  """
  @spec checkpoint(keyword()) :: {:ok, t()} | {:error, Error.t()}
  def checkpoint(opts) do
    with :ok <- validate(opts, @checkpoint_options) do
      {:ok, struct(__MODULE__, opts)}
    end
  end

  @doc false
  # `LlmCall.complete/3` accepts only these two options; the rest of `Options` is
  # the loop's own and would be rejected as a provider validation error. The two
  # reading modes get their own keyword because `stream/3` also accepts
  # `on_event:`, and a key `complete/3` refuses must never reach it.
  @spec call_options(t()) :: keyword()
  def call_options(%__MODULE__{codec: codec, headers: headers}) do
    Enum.reject([codec: codec, headers: headers], fn {_key, value} -> is_nil(value) end)
  end

  @doc false
  @spec stream_options(t()) :: keyword()
  def stream_options(%__MODULE__{} = config) do
    case observer(config.provider_on_event) do
      nil -> call_options(config)
      fun -> [{:on_event, fun} | call_options(config)]
    end
  end

  # The provider observer is isolated here, at the seam that hands `llm_call` its
  # options. Forwarded raw, a raise would surface as an `:llm` transport error,
  # blame the provider for the caller's bug and discard the turn with its results.
  # Isolation keeps the observer contract the loop already makes for `on_event:`.
  # Each event is caught on its own, so a callback that always fails is still
  # called for every later event.
  defp observer(nil), do: nil

  defp observer(fun) when is_function(fun, 1) do
    fn event ->
      try do
        fun.(event)
      rescue
        _exception -> :ok
      catch
        _kind, _value -> :ok
      end
    end
  end

  defp validate(opts, allowed) do
    with :ok <- validate_keyword(opts),
         :ok <- validate_keys(opts, allowed) do
      validate_values(opts)
    end
  end

  defp validate_keyword(opts) do
    if Keyword.keyword?(opts) do
      :ok
    else
      {:error, configuration("options must be a keyword list, got: #{inspect(opts)}")}
    end
  end

  defp validate_keys(opts, allowed) do
    case Enum.reject(Keyword.keys(opts), &(&1 in allowed)) do
      [] -> :ok
      [key | _] -> {:error, configuration("unknown option: #{inspect(key)}")}
    end
  end

  defp validate_values(opts) do
    Enum.reduce_while(opts, :ok, fn {key, value}, :ok ->
      case validate_value(key, value) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp validate_value(:max_steps, :infinity), do: :ok

  defp validate_value(:max_steps, value) when is_integer(value) and value > 0, do: :ok

  defp validate_value(:max_steps, value) do
    {:error,
     configuration("max_steps: must be a positive integer or :infinity, got: #{inspect(value)}")}
  end

  defp validate_value(:tools, nil), do: :ok

  defp validate_value(:tools, value) when is_list(value), do: :ok

  defp validate_value(:tools, value) do
    {:error, configuration("tools: must be a list or nil, got: #{inspect(value)}")}
  end

  defp validate_value(:max_concurrency, value) when is_integer(value) and value > 0, do: :ok

  defp validate_value(:max_concurrency, value) do
    {:error, configuration("max_concurrency: must be a positive integer, got: #{inspect(value)}")}
  end

  defp validate_value(:max_result_bytes, value) when is_integer(value) and value >= 0, do: :ok

  defp validate_value(:max_result_bytes, value) do
    {:error,
     configuration("max_result_bytes: must be a non-negative integer, got: #{inspect(value)}")}
  end

  defp validate_value(:stream, value) when is_boolean(value), do: :ok

  defp validate_value(:stream, value) do
    {:error, configuration("stream: must be a boolean, got: #{inspect(value)}")}
  end

  defp validate_value(:tool_opts, value) do
    if Keyword.keyword?(value) do
      :ok
    else
      {:error, configuration("tool_opts: must be a keyword list, got: #{inspect(value)}")}
    end
  end

  defp validate_value(:format_result, value) when is_function(value, 1), do: :ok
  defp validate_value(:format_result, value) when is_function(value, 2), do: :ok

  defp validate_value(:format_result, value) do
    {:error,
     configuration("format_result: must be a 1- or 2-arity function, got: #{inspect(value)}")}
  end

  defp validate_value(:on_event, value) when is_nil(value) or is_function(value, 1), do: :ok

  defp validate_value(:on_event, value) do
    {:error, configuration("on_event: must be a 1-arity function or nil, got: #{inspect(value)}")}
  end

  defp validate_value(:provider_on_event, value) when is_nil(value) or is_function(value, 1),
    do: :ok

  defp validate_value(:provider_on_event, value) do
    {:error,
     configuration("provider_on_event: must be a 1-arity function or nil, got: #{inspect(value)}")}
  end

  defp validate_value(:context, value) when is_nil(value) or is_function(value, 2), do: :ok

  defp validate_value(:context, value) do
    {:error, configuration("context: must be a 2-arity function or nil, got: #{inspect(value)}")}
  end

  defp validate_value(:prompt, value) when is_nil(value) or is_function(value, 1), do: :ok

  defp validate_value(:prompt, value) do
    {:error, configuration("prompt: must be a 1-arity function or nil, got: #{inspect(value)}")}
  end

  defp validate_value(:cancel_when, value) when is_nil(value) or is_function(value, 1), do: :ok

  defp validate_value(:cancel_when, value) do
    {:error,
     configuration("cancel_when: must be a 1-arity function or nil, got: #{inspect(value)}")}
  end

  defp validate_value(:run_id, value) when is_nil(value), do: :ok

  defp validate_value(:run_id, value) when is_binary(value) and value != "", do: :ok

  defp validate_value(:run_id, value) do
    {:error, configuration("run_id: must be a non-empty string or nil, got: #{inspect(value)}")}
  end

  defp validate_value(:approval, value) when value in [:granted, :denied], do: :ok

  defp validate_value(:approval, value) do
    {:error, configuration("approval: must be :granted or :denied, got: #{inspect(value)}")}
  end

  defp validate_value(:input, {:answer, _answer}), do: :ok
  defp validate_value(:input, {:cancel, _reason}), do: :ok

  defp validate_value(:input, value) do
    {:error,
     configuration("input: must be {:answer, term} or {:cancel, term}, got: #{inspect(value)}")}
  end

  defp validate_value(:codec, value) when is_atom(value), do: :ok

  defp validate_value(:codec, value) do
    {:error, configuration("codec: must be an atom or nil, got: #{inspect(value)}")}
  end

  defp validate_value(:headers, nil), do: :ok

  defp validate_value(:headers, value) when is_list(value) do
    if valid_headers?(value) do
      :ok
    else
      {:error,
       configuration(
         "headers: must be a list of {binary, binary} pairs or nil, got: #{inspect(value)}"
       )}
    end
  end

  defp validate_value(:headers, value) do
    {:error,
     configuration(
       "headers: must be a list of {binary, binary} pairs or nil, got: #{inspect(value)}"
     )}
  end

  defp valid_headers?([]), do: true

  defp valid_headers?([{name, value} | rest]) when is_binary(name) and is_binary(value),
    do: valid_headers?(rest)

  defp valid_headers?(_other), do: false

  # The decision must match `Pending.kind`; `AgentCall.resume/3` matches it,
  # because it has the pause. Here the decision is exactly one, shaped like a
  # decision, and not repeated, so the kind check sees a real value rather than
  # a masked one (`Keyword.get/3` would keep the first of a repeated key).
  defp validate_decision(opts) do
    with :ok <- validate_unique_decision(opts) do
      case {Keyword.has_key?(opts, :approval), Keyword.has_key?(opts, :input)} do
        {true, false} ->
          :ok

        {false, true} ->
          :ok

        {false, false} ->
          {:error,
           configuration(
             "resume needs one decision: approval: (:granted or :denied) or " <>
               "input: ({:answer, term} or {:cancel, term})"
           )}

        {true, true} ->
          {:error, configuration("resume takes exactly one of approval: or input:, not both")}
      end
    end
  end

  defp validate_unique_decision(opts) do
    case Enum.find([:approval, :input], fn key ->
           match?([_first, _second | _], Keyword.get_values(opts, key))
         end) do
      nil -> :ok
      key -> {:error, configuration("duplicate option: #{inspect(key)}")}
    end
  end

  defp configuration(message), do: %Error{kind: :configuration, message: message}

  @doc false
  # A `Pending` built by this library always has an id; one handed in with a nil
  # id is normalized on resume so its result and events still carry a string.
  @spec generated_run_id() :: String.t()
  def generated_run_id do
    "run_" <>
      Integer.to_string(System.system_time(:nanosecond), 36) <>
      "-" <> Integer.to_string(:erlang.unique_integer([:positive, :monotonic]), 36)
  end
end
