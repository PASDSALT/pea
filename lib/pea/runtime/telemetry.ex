defmodule Pea.Runtime.Telemetry do
  @moduledoc """
  Telemetry events emitted by `Pea.Runtime.Server` and `Pea.Storage.Buffer`.

      :telemetry.attach(
        "pea-turns",
        [:pea, :session, :turn, :stop],
        fn _event, %{duration: duration}, %{reason: reason}, _config ->
          ms = System.convert_time_unit(duration, :native, :millisecond)
          Logger.info("turn ended \#{inspect(reason)} in \#{ms}ms")
        end,
        nil
      )

  `:duration` and `:monotonic_time` measurements are in `:native` time units.

  ## Session events

  Every session event includes `session_id: String.t()` in its metadata.

    * `[:pea, :session, :turn, :start]` - a turn started. Measurements:
      `%{system_time: integer(), monotonic_time: integer()}`.
    * `[:pea, :session, :turn, :stop]` - a turn ended. Measurements:
      `%{duration: integer(), monotonic_time: integer()}`. Additional metadata:
      `%{reason: t:Pea.Core.Effect.halt_reason/0}`.
    * `[:pea, :session, :steering, :released]` - queued user messages or
      notifications were appended to the log before a model call. Measurements:
      `%{released: pos_integer()}`.
    * `[:pea, :session, :tools, :died]` - a tool batch task exited abnormally and
      its tool calls were recorded as error results. Measurements:
      `%{calls: pos_integer()}`. Additional metadata:
      `%{reason: term(), calls: [t:Pea.Content.ToolCall.t/0]}`.
    * `[:pea, :session, :call, :start]` - a model call went out. Measurements:
      `%{system_time: integer(), monotonic_time: integer()}`. Additional
      metadata: `%{model: String.t(), provider: module(), attempt: pos_integer()}`.
    * `[:pea, :session, :call, :stop]` - a model call ended. Measurements:
      `%{duration: integer(), monotonic_time: integer()}`. Additional metadata:
      `%{model: String.t(), provider: module(), attempt: pos_integer(),
      stop_reason: t:Pea.Message.stop_reason/0, error: t:Pea.Error.t/0 | nil}`.
    * `[:pea, :session, :call, :retried]` - a model call failed and is scheduled
      for retry. Measurements:
      `%{attempt: pos_integer(), delay_ms: non_neg_integer()}`. Additional
      metadata: `%{error: t:Pea.Error.t/0}`.
    * `[:pea, :session, :task, :start]` - a background task started.
      Measurements: `%{system_time: integer(), monotonic_time: integer()}`.
      Additional metadata: `%{task_id: String.t(), kind: String.t()}`.
    * `[:pea, :session, :task, :stop]` - a background task exited. Measurements:
      `%{duration: integer(), monotonic_time: integer()}`. Additional metadata:
      `%{task_id: String.t(), kind: String.t(), reason: term()}`.

  ## Storage buffer events

    * `[:pea, :storage, :flush, :stop]` - a `Pea.Storage.Buffer` flush finished.
      Measurements: `%{written: non_neg_integer(), pending: non_neg_integer(),
      duration: integer()}` (`:written` is the number of entries written;
      `:pending` is the number still queued). Metadata:
      `%{name: atom(), result: :ok | {:error, term()}}`.
    * `[:pea, :storage, :sweep, :stop]` - a `Pea.Storage.Buffer` TTL sweep
      finished. Measurements: `%{evicted: non_neg_integer(), duration: integer()}`.
      Metadata: `%{name: atom()}`.
  """

  alias Pea.{Content, Error, Message, Model}
  alias Pea.Core.Effect

  @typedoc "A session id."
  @type key :: String.t()

  @doc """
  Emits `[:pea, :session, :turn, :start]` and returns the monotonic start time
  for `turn_stopped/3`.
  """
  @spec turn_started(key()) :: integer()
  def turn_started(key) do
    monotonic_time = System.monotonic_time()

    :telemetry.execute(
      [:pea, :session, :turn, :start],
      %{system_time: System.system_time(), monotonic_time: monotonic_time},
      meta(key)
    )

    monotonic_time
  end

  @doc """
  Emits `[:pea, :session, :turn, :stop]` with duration measured from `started_at`.

  Does nothing when `started_at` is `nil`.
  """
  @spec turn_stopped(key(), integer() | nil, Effect.halt_reason()) :: :ok
  def turn_stopped(key, started_at, reason)

  def turn_stopped(_key, nil, _reason), do: :ok

  def turn_stopped(key, started_at, reason) when is_integer(started_at) do
    monotonic_time = System.monotonic_time()

    :telemetry.execute(
      [:pea, :session, :turn, :stop],
      %{duration: monotonic_time - started_at, monotonic_time: monotonic_time},
      meta(key, %{reason: reason})
    )
  end

  @doc """
  Emits `[:pea, :session, :steering, :released]` for `count` queued messages
  appended before a model call.
  """
  @spec steering_released(key(), pos_integer()) :: :ok
  def steering_released(key, count) when is_integer(count) and count > 0 do
    :telemetry.execute([:pea, :session, :steering, :released], %{released: count}, meta(key))
  end

  @doc """
  Emits `[:pea, :session, :tools, :died]` when a tool batch exits with `reason`.
  """
  @spec tools_died(key(), [Content.ToolCall.t()], term()) :: :ok
  def tools_died(key, calls, reason) when is_list(calls) do
    :telemetry.execute(
      [:pea, :session, :tools, :died],
      %{calls: length(calls)},
      meta(key, %{reason: reason, calls: calls})
    )
  end

  @doc """
  Emits `[:pea, :session, :call, :start]` and returns the monotonic start time
  for `call_stopped/5`.

  `attempt` counts calls for one request, from 1. The metadata carries the
  model's id and provider.
  """
  @spec call_started(key(), Model.t(), pos_integer()) :: integer()
  def call_started(key, %Model{} = model, attempt) when is_integer(attempt) and attempt > 0 do
    started_at = System.monotonic_time()

    :telemetry.execute(
      [:pea, :session, :call, :start],
      %{system_time: System.system_time(), monotonic_time: started_at},
      meta(key, call_meta(model, attempt))
    )

    started_at
  end

  @doc """
  Emits `[:pea, :session, :call, :stop]` with duration measured from `started_at`.

  The metadata adds the message's `stop_reason` and `error`.
  """
  @spec call_stopped(key(), integer(), Model.t(), pos_integer(), Message.Assistant.t()) :: :ok
  def call_stopped(key, started_at, %Model{} = model, attempt, %Message.Assistant{} = message)
      when is_integer(started_at) and is_integer(attempt) and attempt > 0 do
    now = System.monotonic_time()

    :telemetry.execute(
      [:pea, :session, :call, :stop],
      %{duration: now - started_at, monotonic_time: now},
      meta(
        key,
        Map.merge(call_meta(model, attempt), %{
          stop_reason: message.stop_reason,
          error: message.error
        })
      )
    )
  end

  @doc """
  Emits `[:pea, :session, :call, :retried]`.

  `attempt` is the consecutive failure count (1-based), `delay_ms` is the
  backoff delay in milliseconds, and `error` is the `t:Pea.Error.t/0` that
  triggered the retry.
  """
  @spec call_retried(key(), pos_integer(), non_neg_integer(), Error.t()) :: :ok
  def call_retried(key, attempt, delay_ms, %Error{} = error)
      when is_integer(attempt) and attempt > 0 and is_integer(delay_ms) and delay_ms >= 0 do
    :telemetry.execute(
      [:pea, :session, :call, :retried],
      %{attempt: attempt, delay_ms: delay_ms},
      meta(key, %{error: error})
    )
  end

  @doc """
  Emits `[:pea, :session, :task, :start]` and returns the monotonic start time
  for `task_stopped/5`.
  """
  @spec task_started(key(), String.t(), String.t()) :: integer()
  def task_started(key, task_id, kind) when is_binary(task_id) and is_binary(kind) do
    started_at = System.monotonic_time()

    :telemetry.execute(
      [:pea, :session, :task, :start],
      %{system_time: System.system_time(), monotonic_time: started_at},
      meta(key, %{task_id: task_id, kind: kind})
    )

    started_at
  end

  @doc """
  Emits `[:pea, :session, :task, :stop]` with duration measured from `started_at`.
  """
  @spec task_stopped(key(), String.t(), String.t(), integer(), term()) :: :ok
  def task_stopped(key, task_id, kind, started_at, reason)
      when is_binary(task_id) and is_binary(kind) and is_integer(started_at) do
    now = System.monotonic_time()

    :telemetry.execute(
      [:pea, :session, :task, :stop],
      %{duration: now - started_at, monotonic_time: now},
      meta(key, %{task_id: task_id, kind: kind, reason: reason})
    )
  end

  @doc """
  Emits `[:pea, :storage, :flush, :stop]` with duration measured from `started_at`.

  `written` is the number of entries written to the backing store, and `meta`
  carries `:pending` and `:result`.
  """
  @spec flush_stopped(atom(), integer(), non_neg_integer(), map()) :: :ok
  def flush_stopped(name, started_at, written, meta)
      when is_atom(name) and is_integer(started_at) and is_integer(written) and is_map(meta) do
    :telemetry.execute(
      [:pea, :storage, :flush, :stop],
      %{written: written, pending: meta.pending, duration: System.monotonic_time() - started_at},
      %{name: name, result: meta.result}
    )
  end

  @doc """
  Emits `[:pea, :storage, :sweep, :stop]` with duration measured from `started_at`.

  `evicted` is the number of expired sessions removed from the buffer's ETS tables.
  """
  @spec sweep_stopped(atom(), integer(), non_neg_integer()) :: :ok
  def sweep_stopped(name, started_at, evicted)
      when is_atom(name) and is_integer(started_at) and is_integer(evicted) do
    :telemetry.execute(
      [:pea, :storage, :sweep, :stop],
      %{evicted: evicted, duration: System.monotonic_time() - started_at},
      %{name: name}
    )
  end

  # The id and provider only. `model.opts` can hold credentials.
  defp call_meta(%Model{id: id, provider: provider}, attempt) do
    %{model: id, provider: provider, attempt: attempt}
  end

  defp meta(session_id, extra \\ %{}) when is_binary(session_id) do
    Map.merge(%{session_id: session_id}, extra)
  end
end
