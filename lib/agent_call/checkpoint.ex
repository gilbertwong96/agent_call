defmodule AgentCall.Checkpoint do
  @moduledoc """
  The state after a completed tool turn, and the versioned envelope around it.

  A checkpoint is a safe resume point: it carries the request, the
  model-visible transcript after the turn's tool results, the completed model
  turns in `steps`, the completed tool calls in `tool_calls`, and the
  accumulated and last-turn usage. The next model request is step `steps + 1`.
  Unlike `AgentCall.Pending` there is no approval/input payload, no partial turn
  and no response: a pause is a `Pending` and a final answer is an
  `AgentCall.Result`.

  `dump/1` writes a `%AgentCall.Pending{}` or a `%AgentCall.Checkpoint{}` as a
  versioned binary envelope, `%{version: 1, type: :pending | :checkpoint,
  payload: struct}`, encoded with `:erlang.term_to_binary/2` and compressed.
  `load/1` decodes it with `[:safe]` and checks the envelope version and type
  before returning the struct. Another envelope version is
  `{:error, :unsupported_version}`. `{:error, :invalid}` covers a term that is
  not an envelope, a type that does not match its payload, a record that is not
  the exact shape the envelope names (including a `Checkpoint` whose own
  `version` is not the envelope's), or a payload carrying a fun, pid or port.
  `load/1` checks the record's top-level shape, not every nested `LlmCall`
  value; `resume_checkpoint/3` and `resume/3` validate the fields they read
  before a run starts.

  `[:safe]` refuses a binary that would create new atoms or external fun
  references. It still decodes a fun or a process identifier whose atoms already
  exist, so `load/1` also checks the payload is portable data: a fun, pid or port
  is not a record that survives the process.

  There is no JSON or map codec: the record embeds `LlmCall` and `ToolCall`
  structs. While the library is `0.x`, a record is guaranteed to load only in
  the release that wrote it; cross-version resumption is not promised.
  """

  alias AgentCall.Pending

  @version 1

  defstruct [
    :version,
    :run_id,
    :request,
    :transcript,
    :steps,
    :tool_calls,
    :usage,
    :last_usage
  ]

  @type t :: %__MODULE__{
          version: pos_integer(),
          run_id: String.t(),
          request: LlmCall.Request.t(),
          transcript: [LlmCall.Message.t()],
          steps: non_neg_integer(),
          tool_calls: non_neg_integer(),
          usage: LlmCall.Usage.t() | nil,
          last_usage: LlmCall.Usage.t() | nil
        }

  @doc """
  Encodes a `Pending` or a `Checkpoint` as a versioned envelope binary.

  A `Pending` is a pause checkpoint and a `Checkpoint` is a completed tool turn.
  The checkpoint's `version` is set to `version/0` while dumping, so a record
  built by hand with a nil or different version still writes a binary this
  release loads.
  """
  @spec dump(Pending.t() | t()) :: binary()
  def dump(%Pending{} = pending), do: encode(:pending, pending)

  def dump(%__MODULE__{} = checkpoint),
    do: encode(:checkpoint, %{checkpoint | version: @version})

  @doc """
  Decodes an envelope binary.

  Returns the record it carries, `{:error, :unsupported_version}` for an
  envelope version this release does not know, or `{:error, :invalid}` for a
  binary or payload that is not a supported record.
  """
  @spec load(binary()) :: {:ok, Pending.t() | t()} | {:error, :invalid | :unsupported_version}
  def load(binary) when is_binary(binary) do
    case decode(binary) do
      {:ok, %{version: @version} = envelope} -> record(envelope)
      {:ok, %{version: version}} when is_integer(version) -> {:error, :unsupported_version}
      _other -> {:error, :invalid}
    end
  end

  def load(_other), do: {:error, :invalid}

  @doc "The checkpoint record and envelope version this release writes."
  @spec version() :: pos_integer()
  def version, do: @version

  defp encode(type, payload) do
    envelope = %{version: @version, type: type, payload: payload}
    :erlang.term_to_binary(envelope, [:compressed])
  end

  defp decode(binary) do
    {:ok, :erlang.binary_to_term(binary, [:safe])}
  rescue
    ArgumentError -> :error
  end

  defp record(%{type: :pending, payload: %Pending{} = pending}),
    do: accept(pending, %Pending{})

  defp record(%{
         type: :checkpoint,
         payload: %__MODULE__{version: @version} = checkpoint
       }),
       do: accept(checkpoint, %__MODULE__{})

  defp record(_envelope), do: {:error, :invalid}

  defp accept(record, template) do
    if exact_keys?(record, template) and portable?(record),
      do: {:ok, record},
      else: {:error, :invalid}
  end

  # A struct match checks `__struct__` (and a checkpoint's `version`) only, so a
  # decoded map can carry those keys without the rest of the record's fields.
  # Require the record's exact keys so field access cannot raise later.
  defp exact_keys?(record, template) do
    Enum.sort(Map.keys(record)) == Enum.sort(Map.keys(template))
  end

  # `[:safe]` only refuses terms whose atoms are new; a fun, pid or port whose
  # atoms already exist decodes, so reject the non-portable shapes here.
  defp portable?(term) when is_function(term) or is_pid(term) or is_port(term), do: false
  defp portable?([head | tail]), do: portable?(head) and portable?(tail)
  defp portable?(term) when is_tuple(term), do: term |> Tuple.to_list() |> Enum.all?(&portable?/1)

  defp portable?(term) when is_map(term) do
    term
    |> :maps.to_list()
    |> Enum.all?(fn {key, value} -> portable?(key) and portable?(value) end)
  end

  defp portable?(_term), do: true
end
