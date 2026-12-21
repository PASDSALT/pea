defmodule Pea.Runtime.TelemetryTest do
  @moduledoc """
  The event names and payloads, asserted one function at a time.

  `:telemetry_test.attach_event_handlers/2` is the whole apparatus: `:telemetry` calls
  handlers in the process that emitted the event, so a handler that forwards to `self()`
  turns each event into a message that has already arrived by the time the emitting call
  returns — no mock, and no wait. `Pea.Runtime.ServerTest` is where the events are
  checked to fire from a real turn; this file is where their shape is pinned.
  """

  use ExUnit.Case, async: true

  alias Pea.Runtime.Telemetry

  # Every event this module can emit, listed here because this is the file that pins
  # them: an event added to `Pea.Runtime.Telemetry` and not to this list has no test.
  @events [
    [:pea, :session, :turn, :start],
    [:pea, :session, :turn, :stop],
    [:pea, :session, :steering, :released],
    [:pea, :session, :tools, :died],
    [:pea, :session, :call, :start],
    [:pea, :session, :call, :stop],
    [:pea, :session, :call, :retried],
    [:pea, :session, :task, :start],
    [:pea, :session, :task, :stop],
    [:pea, :storage, :flush, :stop],
    [:pea, :storage, :sweep, :stop]
  ]

  setup do
    %{ref: :telemetry_test.attach_event_handlers(self(), @events)}
  end

  describe "a turn" do
    test "starts with both clocks, and reports the monotonic one back", %{ref: ref} do
      started_at = Telemetry.turn_started("s1")

      assert_received {[:pea, :session, :turn, :start], ^ref, measurements,
                       %{session_id: "s1"} = metadata}

      assert metadata == %{session_id: "s1"}
      assert measurements.monotonic_time == started_at

      assert_in_delta measurements.system_time,
                      System.system_time(),
                      System.convert_time_unit(1, :second, :native)
    end

    test "stops with the duration since that answer, and the reason it ended", %{ref: ref} do
      started_at = Telemetry.turn_started("s1")
      assert_received {[:pea, :session, :turn, :start], ^ref, _measurements, %{session_id: "s1"}}

      :ok = Telemetry.turn_stopped("s1", started_at, :stop)

      assert_received {[:pea, :session, :turn, :stop], ^ref, measurements,
                       %{session_id: "s1"} = metadata}

      assert metadata == %{session_id: "s1", reason: :stop}
      assert measurements.duration == measurements.monotonic_time - started_at
      assert measurements.duration >= 0
    end

    test "carries the halt reason whatever it is, including an error", %{ref: ref} do
      error = Pea.Error.new(:protocol, message: "nope")

      :ok = Telemetry.turn_stopped("s1", System.monotonic_time(), {:error, error})

      assert_received {[:pea, :session, :turn, :stop], ^ref, _measurements,
                       %{session_id: "s1"} = metadata}

      assert metadata.reason == {:error, error}
    end

    # The clause that exists for the turn nobody started. A missing measurement beats
    # arithmetic on `nil` inside a session process — see the function's own doc.
    test "with no recorded start emits nothing", %{ref: ref} do
      assert Telemetry.turn_stopped("s1", nil, :stop) == :ok

      refute_received {[:pea, :session, :turn, :stop], ^ref, _measurements, _metadata}
    end
  end

  # Its own block rather than one of the recoveries below: the messages this counts were
  # all answered, and it is here for how many waited.
  describe "a model call" do
    test "starts with the model, the provider and the attempt", %{ref: ref} do
      model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b", credentials: :secret)

      started_at = Telemetry.call_started("s1", model, 2)

      assert_received {[:pea, :session, :call, :start], ^ref, measurements,
                       %{session_id: "s1"} = metadata}

      assert metadata == %{
               session_id: "s1",
               model: "qwen3-8b",
               provider: Pea.API.LocalMessages,
               attempt: 2
             }

      assert measurements.monotonic_time == started_at
    end

    test "stops with the duration and how the message ended", %{ref: ref} do
      model = Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b")
      error = Pea.Error.new(:timeout, message: "no content for 100ms")
      message = %{Pea.Message.assistant([], []) | stop_reason: :error, error: error}

      started_at = Telemetry.call_started("s1", model, 1)
      :ok = Telemetry.call_stopped("s1", started_at, model, 1, message)

      assert_received {[:pea, :session, :call, :stop], ^ref, measurements,
                       %{session_id: "s1"} = metadata}

      assert metadata == %{
               session_id: "s1",
               model: "qwen3-8b",
               provider: Pea.API.LocalMessages,
               attempt: 1,
               stop_reason: :error,
               error: error
             }

      assert measurements.duration == measurements.monotonic_time - started_at
    end
  end

  describe "steering" do
    test "a release counts the messages that were delivered", %{ref: ref} do
      :ok = Telemetry.steering_released("s1", 9)

      assert_received {[:pea, :session, :steering, :released], ^ref, measurements,
                       %{session_id: "s1"} = metadata}

      assert measurements == %{released: 9}

      # No message: each one reaches a subscriber as an entry, and this audience wants
      # the number rather than the conversation.
      assert metadata == %{session_id: "s1"}
    end
  end

  describe "background tasks" do
    test "a start returns the time a stop is measured from", %{ref: ref} do
      started_at = Telemetry.task_started("s1", "t1", "bash")

      assert_received {[:pea, :session, :task, :start], ^ref, measurements,
                       %{session_id: "s1"} = metadata}

      assert measurements.monotonic_time == started_at
      assert is_integer(measurements.system_time)
      assert metadata == %{session_id: "s1", task_id: "t1", kind: "bash"}

      :ok = Telemetry.task_stopped("s1", "t1", "bash", started_at, :shutdown)

      assert_received {[:pea, :session, :task, :stop], ^ref, measurements,
                       %{session_id: "s1"} = metadata}

      assert measurements.duration >= 0
      assert measurements.monotonic_time >= started_at

      assert metadata == %{
               session_id: "s1",
               task_id: "t1",
               kind: "bash",
               reason: :shutdown
             }
    end
  end

  describe "the events that report a recovery" do
    test "a dead tool run counts its calls, and carries them for their ids", %{ref: ref} do
      calls = [Pea.Content.tool_call("c1", "read", %{}), Pea.Content.tool_call("c2", "ls", %{})]

      :ok = Telemetry.tools_died("s1", calls, :killed)

      assert_received {[:pea, :session, :tools, :died], ^ref, measurements,
                       %{session_id: "s1"} = metadata}

      assert measurements == %{calls: 2}
      assert metadata == %{session_id: "s1", reason: :killed, calls: calls}
    end

    # The error entry a subscriber sees says what failed. This says the session is
    # waiting, and for how long, which no entry records.
    test "a retried call carries the attempt, the wait and the error", %{ref: ref} do
      error = Pea.Error.new(:overloaded, status: 529, provider_code: "overloaded_error")

      :ok = Telemetry.call_retried("s1", 3, 4_250, error)

      assert_received {[:pea, :session, :call, :retried], ^ref, measurements,
                       %{session_id: "s1"} = metadata}

      assert measurements == %{attempt: 3, delay_ms: 4_250}
      assert metadata == %{session_id: "s1", error: error}
    end
  end

  describe "a buffer" do
    test "reports a flush's count, its queue and its result", %{ref: ref} do
      started_at = System.monotonic_time()

      :ok = Telemetry.flush_stopped(MyLog, started_at, 7, %{pending: 3, result: :ok})

      # Other tests' sessions flush too, and the handler forwards their events.
      assert_received {[:pea, :storage, :flush, :stop], ^ref, measurements,
                       %{name: MyLog} = metadata}

      assert metadata == %{name: MyLog, result: :ok}
      assert measurements.written == 7
      assert measurements.pending == 3
      assert measurements.duration >= 0
    end

    test "carries the failure a refused flush kept its queue for", %{ref: ref} do
      reason = {:error, {:storage_failure, :econnrefused}}

      :ok =
        Telemetry.flush_stopped(MyLog, System.monotonic_time(), 0, %{pending: 12, result: reason})

      assert_received {[:pea, :storage, :flush, :stop], ^ref, measurements,
                       %{name: MyLog} = metadata}

      assert metadata == %{name: MyLog, result: reason}
      assert measurements.pending == 12
    end

    test "reports how many sessions a sweep dropped", %{ref: ref} do
      :ok = Telemetry.sweep_stopped(MyLog, System.monotonic_time(), 4)

      assert_received {[:pea, :storage, :sweep, :stop], ^ref, measurements,
                       %{name: MyLog} = metadata}

      assert metadata == %{name: MyLog}
      assert measurements.evicted == 4
      assert measurements.duration >= 0
    end
  end
end
