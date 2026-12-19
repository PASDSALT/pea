defmodule Pea.API.Stream do
  @moduledoc """
  Handle to an in-flight streaming model call, returned by `Pea.API.stream/2`.

  Events arrive as `{:pea, stream.ref, event}` (see `Pea.API.Event`), and
  `:monitor` watches the request process `:pid`.

      # state is %{stream: stream, result: nil}
      def handle_info(
            {:pea, ref, {:message_end, _stop_reason, message}},
            %{stream: %Pea.API.Stream{ref: ref} = stream} = state
          ) do
        Pea.API.Stream.demonitor(stream)
        {:noreply, %{state | result: {:ok, message}}}
      end

      def handle_info(
            {:pea, ref, {:error, _kind, _partial, error}},
            %{stream: %Pea.API.Stream{ref: ref} = stream} = state
          ) do
        Pea.API.Stream.demonitor(stream)
        {:noreply, %{state | result: {:error, error}}}
      end

      def handle_info(
            {:DOWN, monitor, :process, _pid, reason},
            %{stream: %Pea.API.Stream{monitor: monitor}} = state
          ) do
        {:noreply, %{state | result: {:error, Pea.API.Stream.crashed(reason)}}}
      end

      def handle_info({:pea, ref, _event}, %{stream: %Pea.API.Stream{ref: ref}} = state) do
        {:noreply, state}
      end
  """

  alias Pea.Error

  @enforce_keys [:ref, :pid, :monitor]
  defstruct [:ref, :pid, :monitor]

  @typedoc """
  One in-flight generation. `ref` tags its events, `pid` is the request process,
  `monitor` is the caller's monitor on it.
  """
  @type t :: %__MODULE__{ref: reference(), pid: pid(), monitor: reference()}

  @doc """
  Retires the monitor and flushes its `:DOWN`.

  ## Examples

      iex> stream = %Pea.API.Stream{ref: make_ref(), pid: self(), monitor: Process.monitor(self())}
      iex> Pea.API.Stream.demonitor(stream)
      :ok
  """
  @spec demonitor(t()) :: :ok
  def demonitor(%__MODULE__{monitor: monitor}) do
    Process.demonitor(monitor, [:flush])

    :ok
  end

  @doc """
  Builds a `Pea.Error` for a crashed request process.

  Sets `:type` to `:crash` and `detail.reason` to `reason`.

  ## Examples

      iex> error = Pea.API.Stream.crashed(:killed)
      iex> {error.type, error.detail.reason}
      {:crash, :killed}
  """
  @spec crashed(term()) :: Error.t()
  def crashed(reason) do
    Error.new(:crash,
      message: "the request process died without terminating the stream",
      detail: %{reason: reason}
    )
  end
end
