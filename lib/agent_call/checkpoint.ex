defmodule AgentCall.Checkpoint do
  @moduledoc """
  The state after a completed tool turn, and the versioned envelope around it.

  A checkpoint is a safe resume point: it carries the request, the
  model-visible transcript after the turn's tool results, the completed model
  turns in `steps`, the completed tool calls in `tool_calls`, and the
  accumulated and last-turn usage. The next model request is step `steps + 1`.
  A `context:` redirect stores the request it chose in `request` and not its
  client, which is why `resume_checkpoint/3` still takes one.
  Unlike `AgentCall.Pending` there is no approval/input payload, no partial turn
  and no response: a pause is a `Pending` and a final answer is an
  `AgentCall.Result`.

  `dump/1` writes a `%AgentCall.Pending{}`, a `%AgentCall.Checkpoint{}` or an
  `%AgentCall.Result{}` as a versioned binary envelope,
  `%{version: 1, type: :pending | :checkpoint | :result, payload: struct}`,
  encoded with `:erlang.term_to_binary/2`.
  `load/1` decodes it with `[:safe]` and checks the envelope version and type
  before returning the struct. Another envelope version is
  `{:error, :unsupported_version}`. `{:error, :invalid}` covers a term that is
  not an envelope, a type that does not match its payload, a record that is not
  the exact shape the envelope names (including a `Checkpoint` whose own
  `version` is not the envelope's), or a payload carrying a fun, pid, port or
  reference. `load/1` validates the record recursively, including every nested
  struct; `resume_checkpoint/3` and `resume/3` repeat the check for hand-built
  records before a run starts.

  `validate_term/1` exposes that same recursive portable-shape check on its
  own, so a caller whose envelope wraps transcript messages or other nested
  `LlmCall`/`AgentCall` structs can validate them with the same rules without
  copying this module's checks.

  Compression is decided per record. A transcript that carries a media source
  (`Content.Image`, `Content.File`, `Content.Video`) is already-transparent
  base64, and deflating it costs time proportional to the payload while saving
  under a quarter of the bytes; such a record is written uncompressed, quickly.
  A text-only record deflates well and is written compressed, which is what a
  long transcript needs. `dump/2` takes `compress:` to force either choice or
  name a zlib level (0-9); `compress: 0` writes uncompressed, and any other
  level compresses at that level. Both encodings load through `load/1` because
  the envelope does not record the choice.

  `[:safe]` refuses a binary that would create new atoms or external fun
  references. It still decodes a fun or a process identifier whose atoms already
  exist, so `load/1` also checks the payload is portable data: a fun, pid, port
  or reference is not a record that survives the process.

  There is no JSON or map codec: the record embeds `LlmCall` and `ToolCall`
  structs. While the library is `0.x`, a record is guaranteed to load only in
  the release that wrote it; cross-version resumption is not promised.
  """

  alias AgentCall.{Pending, Result}

  @version 1

  @stop_reasons [
    # Mirrors the `LlmCall.stop_reason()` union; update when llm_call adds one.
    :end_turn,
    :tool_calls,
    :max_tokens,
    :stop_sequence,
    :content_filter,
    :error,
    :unknown
  ]

  @content_parts [
    LlmCall.Content.Text,
    LlmCall.Content.Image,
    LlmCall.Content.File,
    LlmCall.Content.Video,
    LlmCall.Content.Thinking,
    LlmCall.Content.Raw,
    LlmCall.ToolCall,
    LlmCall.ToolResult
  ]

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
  Encodes a `Pending`, a `Checkpoint` or a `Result` as a versioned envelope
  binary.

  A `Pending` is a pause checkpoint, a `Checkpoint` is a completed tool turn,
  and a `Result` is the terminal record of a run. The checkpoint's `version` is
  set to `version/0` while dumping, so a record built by hand with a nil or
  different version still writes a binary this release loads.

  The record is validated recursively before encoding. A hand-built record with
  a fake nested struct, a `Usage` field that is not `nil` or a non-negative
  integer, a `ToolResult` whose content is not text or whose `is_error` is not a
  boolean, a `Message` with invalid role/content, an invalid `Content` field
  (`Text.text`, image/file/video source, `Thinking.text/signature/id`, `Raw` data),
  a request with invalid `system`/`tool_choice`, a `ToolSpec` with invalid
  `parameters`, a `ToolCall` with invalid nullable fields, a `Result` whose
  fields, transcript or response have the wrong shape or whose
  response/stop_reason or truncation state is inconsistent, or a non-portable
  value raises `ArgumentError`; it would otherwise write a binary `load/1`
  rejects.
  `ToolResult`/`ToolCall` identifiers may be `nil`; the protocol adapter decides
  which identifier it needs.

  See `dump/2` for the compressed and uncompressed choices.
  """
  @spec dump(Pending.t() | t() | Result.t()) :: binary()
  def dump(record), do: dump(record, [])

  @doc """
  Encodes a record like `dump/1`, with an explicit compression decision.

  `compress:` is `:auto` (the default, see the module doc), `false` for
  uncompressed, `true` for the default zlib level, or a zlib level `1..9`. Any
  other value raises `ArgumentError`, as does an unknown option. A record that
  fails validation raises before the compression level matters.

  The level is not stored in the envelope: `load/1` reads both encodings.
  """
  @spec dump(Pending.t() | t() | Result.t(), keyword()) :: binary()
  def dump(record, opts) do
    compress = compression(opts)

    case validate(record) do
      :ok ->
        encode(record, compress)

      {:error, reason} ->
        raise ArgumentError,
              "invalid checkpoint record: #{inspect(reason, limit: 20, printable_limit: 200)}"
    end
  end

  @compress_options [:compress]
  @zlib_levels 1..9

  defp compression(opts) do
    if Keyword.keyword?(opts) do
      case Keyword.keys(opts) -- @compress_options do
        [] -> compression_level(Keyword.get(opts, :compress, :auto))
        [key | _] -> raise ArgumentError, "unknown dump option: #{inspect(key)}"
      end
    else
      raise ArgumentError, "dump options must be a keyword list, got: #{inspect(opts)}"
    end
  end

  defp compression_level(:auto), do: :auto
  defp compression_level(false), do: :none
  defp compression_level(true), do: :default
  defp compression_level(level) when level in @zlib_levels, do: level

  defp compression_level(other) do
    raise ArgumentError,
          "compress: must be :auto, false (uncompressed), true or a zlib level 1-9, " <>
            "got: #{inspect(other)}"
  end

  @doc """
  Decodes an envelope binary.

  Returns the record it carries
  (`%AgentCall.Pending{}`, `%AgentCall.Checkpoint{}` or `%AgentCall.Result{}`),
  `{:error, :unsupported_version}` for an envelope version this release does
  not know, or `{:error, :invalid}` for a binary or payload that is not a
  supported record.

  The record is validated recursively: every nested struct must have exactly
  the fields of its module, `Usage` fields must be `nil` or non-negative
  integers, `ToolResult` content must be text and `is_error` a boolean, a
  `Message` must have a `:user`/`:assistant` role and content parts, and content
  fields (`Text.text`, media source, `Thinking.text/signature/id`, `Raw` data) and
  a `ToolCall`'s nullable fields must have their declared types.
  `Request.model/provider_options/system/tool_choice/output/modalities/reasoning/
  params/stream` and all `ToolSpec` fields are checked as well. A `Result`'s
  `run_id`, `response`, `transcript`, `usage`, counters, stop/halt reasons and
  `truncated?` flag are checked, as is its `Response`'s content, usage, raw map
  and `stop_reason`; `response` and `stop_reason` must agree (both nil or the
  response's own stop reason), and `truncated?: true` requires a response with
  `stop_reason: :unknown` and a `{:cancelled, _}` halt reason. A tool-target
  `Input` also checks `source`, `spec` and `inserted_at`. A fun, pid, port or reference is
  rejected. `ToolResult`/`ToolCall` identifiers may be `nil`; the protocol
  adapter decides which identifier it needs.
  `resume_checkpoint/3` and `resume/3` repeat the check for hand-built records,
  so a malformed record is a `:configuration` error rather than a crash.
  """
  @spec load(binary()) ::
          {:ok, Pending.t() | t() | Result.t()} | {:error, :invalid | :unsupported_version}
  def load(binary) when is_binary(binary) do
    with {:ok, decoded} <- decode(binary),
         :ok <- envelope_version(decoded),
         {:ok, record} <- record(decoded),
         :ok <- validate(record) do
      {:ok, record}
    else
      {:error, :unsupported_version} -> {:error, :unsupported_version}
      _other -> {:error, :invalid}
    end
  end

  def load(_other), do: {:error, :invalid}

  @doc "The checkpoint record and envelope version this release writes."
  @spec version() :: pos_integer()
  def version, do: @version

  @doc false
  @spec validate(Pending.t() | t() | Result.t()) :: :ok | {:error, term()}
  def validate(%Pending{} = record), do: shape(record, true)
  def validate(%__MODULE__{} = record), do: shape(record, true)
  def validate(%Result{} = record), do: shape(record, true)
  def validate(_other), do: {:error, :not_a_record}

  @doc """
  Checks a term with the recursive, portable-shape rules `load/1` applies to
  a record.

  Returns `:ok` for a well-formed term, or `{:error, reason}` where `reason`
  is a diagnostic term: `:not_portable`, `:improper_list`, `{:shape, module}`,
  or a tagged tuple carrying the enclosing malformed value (for example
  `{:result, result}`). The reason shapes are diagnostic and not part of the
  persisted format.

  Every nested struct must have exactly the fields of its module; a malformed
  `Message`, `Request`, `Response`, `Result`, `Usage`, `ToolCall`, `ToolResult`
  or content field is rejected, as is a non-portable value (a fun, pid, port
  or reference). A `Result` whose `response`/`stop_reason` disagree or whose
  truncation state is inconsistent is rejected as well.

  A caller whose own envelope wraps transcript messages or other nested
  `LlmCall`/`AgentCall` structs can call this before writing or after reading,
  so those values are checked with the same rules `dump/1` and `load/1` use.
  """
  @spec validate_term(term()) :: :ok | {:error, term()}
  def validate_term(term), do: shape(term, true)

  @doc false
  @spec validate_live(term()) :: :ok | {:error, term()}
  def validate_live(term), do: shape(term, false)

  defp shape(%LlmCall.Usage{} = usage, _portable?) do
    if same_keys?(usage, %LlmCall.Usage{}) and
         Enum.all?(Map.from_struct(usage), fn {_field, value} ->
           is_nil(value) or (is_integer(value) and value >= 0)
         end) do
      :ok
    else
      {:error, {:usage, usage}}
    end
  end

  defp shape(%ToolCall.Approval.Request{} = approval, portable?) do
    if same_keys?(approval, ToolCall.Approval.Request.__struct__()) and is_binary(approval.id) and
         is_atom(approval.module) and is_binary(approval.tool) and is_map(approval.args) and
         is_struct(approval.inserted_at, DateTime) and
         shape_values(Map.from_struct(approval), portable?) == :ok do
      :ok
    else
      {:error, {:approval, approval}}
    end
  end

  defp shape(%LlmCall.ToolResult{} = result, portable?) do
    if same_keys?(result, %LlmCall.ToolResult{}) and
         (is_nil(result.call_id) or is_binary(result.call_id)) and
         (is_nil(result.name) or is_binary(result.name)) and
         is_boolean(result.is_error) and valid_tool_result_content?(result.content, portable?) do
      :ok
    else
      {:error, {:tool_result, result}}
    end
  end

  defp shape(%LlmCall.Content.Text{} = content, _portable?) do
    if same_keys?(content, %LlmCall.Content.Text{}) and is_binary(content.text) do
      :ok
    else
      {:error, {:content, content}}
    end
  end

  defp shape(%LlmCall.ToolCall{} = call, portable?) do
    if same_keys?(call, %LlmCall.ToolCall{}) and valid_tool_call?(call, portable?) do
      :ok
    else
      {:error, {:tool_call, call}}
    end
  end

  defp shape(%LlmCall.Content.Image{} = content, _portable?) do
    if same_keys?(content, %LlmCall.Content.Image{}) and
         valid_source?(content.source) and optional_binary?(content.media_type) do
      :ok
    else
      {:error, {:content, content}}
    end
  end

  defp shape(%LlmCall.Content.File{} = content, _portable?) do
    if same_keys?(content, %LlmCall.Content.File{}) and
         valid_source?(content.source) and optional_binary?(content.media_type) and
         optional_binary?(content.filename) do
      :ok
    else
      {:error, {:content, content}}
    end
  end

  defp shape(%LlmCall.Content.Video{} = content, _portable?) do
    if same_keys?(content, %LlmCall.Content.Video{}) and
         valid_source?(content.source) and optional_binary?(content.media_type) do
      :ok
    else
      {:error, {:content, content}}
    end
  end

  defp shape(%LlmCall.Content.Raw{} = content, portable?) do
    if same_keys?(content, %LlmCall.Content.Raw{}) and optional_binary?(content.type) and
         is_map(content.data) and shape(content.data, portable?) == :ok do
      :ok
    else
      {:error, {:content, content}}
    end
  end

  defp shape(%LlmCall.Content.Thinking{} = content, _portable?) do
    if same_keys?(content, %LlmCall.Content.Thinking{}) and is_binary(content.text) and
         optional_binary?(content.signature) and optional_binary?(content.id) do
      :ok
    else
      {:error, {:content, content}}
    end
  end

  defp shape(%LlmCall.ToolSpec{} = spec, portable?) do
    if same_keys?(spec, %LlmCall.ToolSpec{}) and
         (is_nil(spec.parameters) or is_map(spec.parameters)) and
         valid_tool_spec_fields?(spec) and shape_values(Map.from_struct(spec), portable?) == :ok do
      :ok
    else
      {:error, {:tool_spec, spec}}
    end
  end

  defp shape(%LlmCall.Request{} = request, portable?) do
    if same_keys?(request, %LlmCall.Request{}) and valid_request_fields?(request) and
         shape_values(Map.from_struct(request), portable?) == :ok do
      :ok
    else
      {:error, {:request, request}}
    end
  end

  defp shape(%LlmCall.Reasoning{} = reasoning, portable?) do
    if same_keys?(reasoning, %LlmCall.Reasoning{}) and valid_reasoning_fields?(reasoning) and
         shape_values(Map.from_struct(reasoning), portable?) == :ok do
      :ok
    else
      {:error, {:reasoning, reasoning}}
    end
  end

  defp shape(%LlmCall.Response{} = response, portable?) do
    if same_keys?(response, %LlmCall.Response{}) and valid_response_fields?(response, portable?) and
         shape(response.usage, portable?) == :ok and shape(response.raw, portable?) == :ok do
      :ok
    else
      {:error, {:response, response}}
    end
  end

  defp shape(%LlmCall.Message{} = message, portable?) do
    if same_keys?(message, %LlmCall.Message{}) and
         message.role in [:user, :assistant] and
         valid_message_content?(message.content, portable?) do
      :ok
    else
      {:error, {:message, message}}
    end
  end

  defp shape(%Result{} = result, portable?) do
    if same_keys?(result, %Result{}) and valid_result_fields?(result) and
         valid_result_transcript?(result.transcript, portable?) and
         shape(result.response, portable?) == :ok and
         shape(result.usage, portable?) == :ok and
         shape(result.halt_reason, portable?) == :ok do
      :ok
    else
      {:error, {:result, result}}
    end
  end

  defp shape(%{__struct__: module} = record, portable?) when is_atom(module) do
    with true <- Code.ensure_loaded?(module),
         true <- function_exported?(module, :__struct__, 0),
         template when is_map(template) <- module.__struct__(),
         true <- same_keys?(record, template),
         :ok <- shape_values(Map.from_struct(record), portable?) do
      :ok
    else
      _other -> {:error, {:shape, module}}
    end
  end

  defp shape(%{} = map, portable?), do: map |> :maps.to_list() |> shape_values(portable?)

  defp shape(list, portable?) when is_list(list), do: shape_list(list, portable?)

  defp shape(tuple, portable?) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> shape_list(portable?)

  defp shape(value, true)
       when is_function(value) or is_pid(value) or is_port(value) or is_reference(value),
       do: {:error, :not_portable}

  defp shape(_value, _portable?), do: :ok

  defp valid_tool_call?(call, portable?) do
    optional_binary?(call.id) and
      optional_binary?(call.name) and
      valid_arguments?(call.arguments, portable?) and
      optional_binary?(call.raw_arguments) and
      valid_arguments_error?(call.arguments_error) and
      valid_index?(call.index)
  end

  defp valid_tool_result_content?(content, _portable?) when is_binary(content), do: true

  defp valid_tool_result_content?(content, portable?) when is_list(content) do
    case shape(content, portable?) do
      :ok -> Enum.all?(content, &is_struct(&1, LlmCall.Content.Text))
      _other -> false
    end
  end

  defp valid_tool_result_content?(_content, _portable?), do: false

  defp valid_message_content?(content, portable?) when is_list(content) do
    case shape(content, portable?) do
      :ok -> Enum.all?(content, &content_part?/1)
      _other -> false
    end
  end

  defp valid_message_content?(_content, _portable?), do: false

  defp valid_result_fields?(result) do
    valid_run_id?(result.run_id) and valid_result_response?(result.response) and
      valid_usage?(result.usage) and valid_result_counters?(result) and
      valid_result_reasons?(result)
  end

  defp valid_result_reasons?(result) do
    valid_stop_reason?(result.stop_reason) and valid_halt_reason?(result.halt_reason) and
      is_boolean(result.truncated?) and valid_result_consistency?(result)
  end

  defp valid_result_consistency?(result) do
    valid_stop_reason_pair?(result) and valid_truncation?(result)
  end

  defp valid_stop_reason_pair?(%Result{response: nil, stop_reason: nil}), do: true

  defp valid_stop_reason_pair?(%Result{
         response: %LlmCall.Response{stop_reason: reason},
         stop_reason: reason
       }),
       do: true

  defp valid_stop_reason_pair?(_result), do: false

  defp valid_truncation?(%Result{truncated?: false}), do: true

  defp valid_truncation?(%Result{
         truncated?: true,
         response: %LlmCall.Response{},
         stop_reason: :unknown,
         halt_reason: {:cancelled, _reason}
       }),
       do: true

  defp valid_truncation?(_result), do: false

  defp valid_result_response?(nil), do: true
  defp valid_result_response?(response), do: is_struct(response, LlmCall.Response)

  defp valid_result_counters?(result) do
    non_negative_integer?(result.steps) and non_negative_integer?(result.tool_calls)
  end

  defp non_negative_integer?(value), do: is_integer(value) and value >= 0

  defp valid_response_fields?(response, portable?) do
    optional_binary?(response.id) and optional_binary?(response.model) and
      response.stop_reason in @stop_reasons and
      valid_message_content?(response.content, portable?) and
      (is_nil(response.raw) or is_map(response.raw)) and valid_usage?(response.usage)
  end

  defp valid_run_id?(run_id), do: is_binary(run_id) and run_id != ""

  defp valid_result_transcript?(transcript, portable?) when is_list(transcript) do
    case shape(transcript, portable?) do
      :ok -> Enum.all?(transcript, &is_struct(&1, LlmCall.Message))
      _other -> false
    end
  end

  defp valid_result_transcript?(_transcript, _portable?), do: false

  defp valid_usage?(nil), do: true
  defp valid_usage?(usage), do: is_struct(usage, LlmCall.Usage)

  defp valid_stop_reason?(nil), do: true
  defp valid_stop_reason?(reason), do: reason in @stop_reasons

  defp valid_halt_reason?(nil), do: true
  defp valid_halt_reason?(:budget), do: true
  defp valid_halt_reason?({:context, _reason}), do: true
  defp valid_halt_reason?({:input, _reason}), do: true
  defp valid_halt_reason?({:cancelled, _reason}), do: true
  defp valid_halt_reason?(_halt_reason), do: false

  defp optional_binary?(nil), do: true
  defp optional_binary?(value), do: is_binary(value)

  defp valid_source?(source) when is_binary(source), do: true
  defp valid_source?({:url, value}), do: is_binary(value)
  defp valid_source?({:base64, value}), do: is_binary(value)
  defp valid_source?({:file_id, value}), do: is_binary(value)
  defp valid_source?({:uri, value}), do: is_binary(value)
  defp valid_source?(_source), do: false

  defp valid_arguments?(nil, _portable?), do: true

  defp valid_arguments?(arguments, portable?) when is_map(arguments),
    do: shape(arguments, portable?) == :ok

  defp valid_arguments?(_arguments, _portable?), do: false

  defp valid_index?(nil), do: true
  defp valid_index?(value), do: is_integer(value) and value >= 0

  defp valid_request_fields?(request) do
    valid_model?(request.model) and valid_provider_options?(request.provider_options) and
      valid_system?(request.system) and valid_tool_choice?(request.tool_choice) and
      valid_output?(request.output) and valid_modalities?(request.modalities) and
      valid_reasoning?(request.reasoning) and valid_params?(request.params) and
      valid_stream?(request.stream)
  end

  defp valid_model?(model) when is_binary(model), do: true
  defp valid_model?(_model), do: false

  defp valid_provider_options?(options) when is_map(options), do: true
  defp valid_provider_options?(_options), do: false

  defp valid_system?(nil), do: true
  defp valid_system?(system) when is_binary(system), do: true

  defp valid_system?(system) when is_list(system) do
    case shape(system, false) do
      :ok -> Enum.all?(system, &system_part?/1)
      _other -> false
    end
  end

  defp valid_system?(_system), do: false

  defp system_part?(%LlmCall.Content.Text{}), do: true
  defp system_part?(%LlmCall.Content.Raw{}), do: true
  defp system_part?(_part), do: false

  defp valid_tool_choice?(choice) when choice in [:auto, :none, :required], do: true
  defp valid_tool_choice?({:tool, name}), do: is_binary(name)

  defp valid_tool_choice?({:allowed, names}) when is_list(names) do
    case shape(names, false) do
      :ok -> Enum.all?(names, &is_binary/1)
      _other -> false
    end
  end

  defp valid_tool_choice?(_choice), do: false

  defp valid_output?(:text), do: true
  defp valid_output?(:json_object), do: true

  defp valid_output?({:json_schema, name, schema, strict}) do
    is_binary(name) and is_map(schema) and (is_nil(strict) or is_boolean(strict))
  end

  defp valid_output?(_output), do: false

  defp valid_modalities?(modalities) when is_list(modalities) do
    case shape(modalities, false) do
      :ok -> Enum.all?(modalities, &(&1 in [:text, :image, :video]))
      _other -> false
    end
  end

  defp valid_modalities?(_modalities), do: false

  defp valid_reasoning?(nil), do: true
  defp valid_reasoning?(%LlmCall.Reasoning{} = reasoning), do: shape(reasoning, false) == :ok
  defp valid_reasoning?(_reasoning), do: false

  defp valid_reasoning_fields?(reasoning) do
    reasoning.effort in [nil, :none, :minimal, :low, :medium, :high, :xhigh, :max] and
      (is_nil(reasoning.budget_tokens) or
         (is_integer(reasoning.budget_tokens) and reasoning.budget_tokens > 0)) and
      reasoning.summary in [nil, :auto, :concise, :detailed] and
      is_map(reasoning.provider_options)
  end

  defp valid_params?(params) when is_map(params) do
    Enum.all?(params, fn {_key, value} -> valid_param_value?(value) end)
  end

  defp valid_params?(_params), do: false

  defp valid_stream?(stream) when is_boolean(stream), do: true
  defp valid_stream?(_stream), do: false

  defp valid_param_value?(nil), do: true

  defp valid_param_value?(value) when is_boolean(value) or is_number(value) or is_binary(value),
    do: true

  defp valid_param_value?(values) when is_list(values) do
    case shape(values, false) do
      :ok -> Enum.all?(values, &is_binary/1)
      _other -> false
    end
  end

  defp valid_param_value?(_value), do: false

  defp valid_tool_spec_fields?(spec) do
    spec.kind in [:function, :builtin] and optional_binary?(spec.name) and
      optional_binary?(spec.description) and
      (is_nil(spec.strict) or is_boolean(spec.strict)) and is_map(spec.provider_options)
  end

  defp valid_arguments_error?(nil), do: true
  defp valid_arguments_error?({:invalid_json, reason}), do: is_binary(reason)
  defp valid_arguments_error?({:too_large, bytes}), do: is_integer(bytes) and bytes > 0
  defp valid_arguments_error?(:no_json_decoder), do: true
  defp valid_arguments_error?(_error), do: false

  defp content_part?(%{__struct__: module}) when module in @content_parts, do: true
  defp content_part?(_content), do: false

  defp shape_values(values, portable?) do
    Enum.reduce_while(values, :ok, fn value, _acc ->
      case shape_value(value, portable?) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp shape_value({key, value}, portable?) do
    with :ok <- shape(key, portable?), do: shape(value, portable?)
  end

  # Struct equality here means "exactly the fields of its module": a struct
  # carrying one field too many is a different shape and must be refused.
  #
  # Comparing sorted key lists works but sorts twice per call, and every Message
  # and every content part goes through it — a 3,000-message record is tens of
  # thousands of those. Comparing sizes first rejects most mismatches in one
  # step, and `is_map_key/2` over the smaller map decides the rest.
  defp same_keys?(left, right) do
    map_size(left) == map_size(right) and
      Enum.all?(:maps.keys(left), &is_map_key(right, &1))
  end

  defp shape_list([], _portable?), do: :ok

  defp shape_list([head | tail], portable?) do
    with :ok <- shape(head, portable?), do: shape_list(tail, portable?)
  end

  defp shape_list(_improper, _portable?), do: {:error, :improper_list}

  defp encode(%Pending{} = pending, compress), do: encode_envelope(:pending, pending, compress)

  defp encode(%__MODULE__{} = checkpoint, compress),
    do: encode_envelope(:checkpoint, %{checkpoint | version: @version}, compress)

  defp encode(%Result{} = result, compress), do: encode_envelope(:result, result, compress)

  defp encode_envelope(type, payload, compress) do
    envelope = %{version: @version, type: type, payload: payload}
    :erlang.term_to_binary(envelope, term_options(compress, payload))
  end

  # A media source is base64 over already-compressed bytes: deflating it spends
  # time proportional to the payload for a small saving, so it is written as-is.
  # Everything else is text and deflates; the default term encoding is zlib's
  # level 6.
  defp term_options(:auto, payload) do
    if media_source?(payload), do: [], else: [:compressed]
  end

  defp term_options(:none, _payload), do: []
  defp term_options(:default, _payload), do: [:compressed]
  defp term_options(level, _payload), do: [{:compressed, level}]

  defp media_source?(%LlmCall.Content.Image{}), do: true
  defp media_source?(%LlmCall.Content.File{}), do: true
  defp media_source?(%LlmCall.Content.Video{}), do: true
  defp media_source?(%LlmCall.Message{content: content}), do: media_source?(content)

  defp media_source?(%LlmCall.Request{} = request),
    do: media_source?(request.messages) or media_source?(request.system)

  defp media_source?(%LlmCall.Response{content: content}), do: media_source?(content)

  defp media_source?(%Pending{input: input, request: request, transcript: transcript}),
    do: media_source?(input) or media_source?(request) or media_source?(transcript)

  defp media_source?(%__MODULE__{request: request, transcript: transcript}),
    do: media_source?(request) or media_source?(transcript)

  defp media_source?(%Result{response: response, transcript: transcript}),
    do: media_source?(response) or media_source?(transcript)

  defp media_source?(list) when is_list(list), do: Enum.any?(list, &media_source?/1)

  # A caller payload on a policy pause is opaque: a record that carries one is
  # treated as text, since nothing here can know what it holds.
  defp media_source?(_other), do: false

  defp envelope_version(%{version: @version}), do: :ok

  defp envelope_version(%{version: version}) when is_integer(version),
    do: {:error, :unsupported_version}

  defp envelope_version(_other), do: {:error, :invalid}

  defp decode(binary) do
    {:ok, :erlang.binary_to_term(binary, [:safe])}
  rescue
    ArgumentError -> :error
  end

  defp record(%{type: :pending, payload: %Pending{} = pending}), do: {:ok, pending}

  defp record(%{type: :checkpoint, payload: %__MODULE__{version: @version} = checkpoint}),
    do: {:ok, checkpoint}

  defp record(%{type: :result, payload: %Result{} = result}), do: {:ok, result}

  defp record(_envelope), do: {:error, :invalid}
end
