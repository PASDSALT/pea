defmodule Pea.API do
  @moduledoc """
  Streams and collects model responses from `Pea.API.Provider` implementations.

      defmodule Printer do
        use GenServer

        def start_link(model), do: GenServer.start_link(__MODULE__, model)

        @impl true
        def init(model) do
          context = Pea.API.Context.new(messages: [Pea.Message.user("What is a fold?")])
          {:ok, stream} = Pea.API.stream(context, model)
          {:ok, %{stream: stream}}
        end

        @impl true
        def handle_info(
              {:pea, ref, {:text_delta, _index, delta}},
              %{stream: %Pea.API.Stream{ref: ref}} = state
            ) do
          IO.write(delta)
          {:noreply, state}
        end

        def handle_info(
              {:pea, ref, {:message_end, _stop_reason, _message}},
              %{stream: %Pea.API.Stream{ref: ref} = stream} = state
            ) do
          Pea.API.Stream.demonitor(stream)
          {:noreply, state}
        end

        def handle_info(
              {:pea, ref, {:error, _kind, _partial, error}},
              %{stream: %Pea.API.Stream{ref: ref} = stream} = state
            ) do
          Pea.API.Stream.demonitor(stream)
          IO.puts(error.message || inspect(error.type))
          {:noreply, state}
        end

        def handle_info({:pea, ref, _event}, %{stream: %Pea.API.Stream{ref: ref}} = state) do
          {:noreply, state}
        end
      end

      {:ok, _printer} = Printer.start_link(Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M"))

  ## Providers

  A provider is any module implementing `Pea.API.Provider`. `Pea.API.LocalMessages`
  ships with Pea and streams from Splash, `llama-server`, or another server
  supporting the Anthropic Messages API.

  ## Errors

  A failure before the request is sent returns `{:error, %Pea.Error{}}` from
  `stream/2`. After that, every failure arrives as a terminal
  `{:error, kind, partial, error}` event. A started stream ends with exactly
  one terminal event.

  See [How to call a model directly](how-to-call-a-model-directly.md).
  """

  alias Pea.{Config, Content, Error, Message, Model}
  alias Pea.API.{Context, Request, Stream}

  @doc """
  Starts a generation and returns a handle.

  Events go to the calling process, which owns the generation. The request is
  cancelled if the owner exits. A request process that crashes is not retried.

  If `Pea.Model.input?(model, :image)` is `false`, contiguous
  `Pea.Content.Image` blocks in `context` are replaced with a single text
  placeholder before sending.

  Returns `{:error, %Pea.Error{}}` when the provider cannot resolve credentials
  or the request process cannot be started.
  """
  @spec stream(Context.t(), Model.t()) :: {:ok, Stream.t()} | {:error, Error.t()}
  def stream(%Context{} = context, %Model{provider: provider} = model) do
    with {:ok, credentials} <- provider.credentials(model) do
      start_request(for_model(context, model), model, credentials)
    end
  end

  @image_placeholder "[image omitted: the model does not take images]"

  defp for_model(context, model) do
    if Model.input?(model, :image),
      do: context,
      else: %{context | messages: Enum.map(context.messages, &without_images/1)}
  end

  defp without_images(%{content: content} = message) do
    content =
      content
      |> Enum.chunk_by(&is_struct(&1, Content.Image))
      |> Enum.flat_map(fn
        [%Content.Image{} | _] -> [Content.text(@image_placeholder)]
        blocks -> blocks
      end)

    %{message | content: content}
  end

  defp start_request(context, model, credentials) do
    ref = make_ref()

    request_opts = [
      ref: ref,
      context: context,
      model: model,
      provider: model.provider,
      credentials: credentials,
      owner: self()
    ]

    case DynamicSupervisor.start_child(Pea.API.RequestSupervisor, {Request, request_opts}) do
      {:ok, pid} ->
        {:ok, %Stream{ref: ref, pid: pid, monitor: Process.monitor(pid)}}

      {:error, reason} ->
        {:error,
         Error.new(:crash,
           message: "the request process could not be started",
           detail: %{reason: reason}
         )}
    end
  end

  @doc """
  Cancels a generation.

  Closes the connection. The stream still terminates, with
  `{:error, :aborted, partial, error}`. Idempotent and safe on a finished stream.

  ## Examples

      :ok = Pea.API.cancel(stream)
      {:error, %Pea.Error{type: :aborted}} = Pea.API.await(stream)
  """
  @spec cancel(Stream.t()) :: :ok
  def cancel(%Stream{pid: pid}), do: Request.cancel(pid)

  @doc """
  Blocks until the generation ends and returns the assembled message.

  Returns `{:error, %Pea.Error{}}` on failure, with the partial message in
  `error.partial`. A timeout cancels the generation and returns
  `{:error, %Pea.Error{type: :timeout}}`. A request process that exits without
  a terminal event returns `{:error, %Pea.Error{type: :crash}}`.
  """
  @spec await(Stream.t(), timeout()) :: {:ok, Message.Assistant.t()} | {:error, Error.t()}
  def await(%Stream{} = stream, timeout \\ :infinity) do
    receive do
      {:pea, ref, {:message_end, _stop_reason, message}} when ref == stream.ref ->
        Stream.demonitor(stream)
        {:ok, message}

      {:pea, ref, {:error, _kind, _message, error}} when ref == stream.ref ->
        Stream.demonitor(stream)
        {:error, error}

      {:pea, ref, _event} when ref == stream.ref ->
        await(stream, timeout)

      {:DOWN, monitor, :process, _pid, reason} when monitor == stream.monitor ->
        {:error, Stream.crashed(reason)}
    after
      timeout ->
        cancel(stream)
        {:error, Error.new(:timeout, message: "await timed out after #{timeout}ms")}
    end
  end

  @doc """
  Makes a model call synchronously.

  `stream/2` followed by `await/2`.

  ## Options

    * `:timeout` - how long to wait for the whole generation. Defaults to five
      times `Pea.Config.receive_timeout/0`.

  Any other key raises `FunctionClauseError`.

  ## Examples

      context = Pea.API.Context.new(messages: [Pea.Message.user("What is a fold?")])
      model = Pea.Model.new(Pea.API.LocalMessages, "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M")
      {:ok, message} = Pea.API.collect(context, model)
      Pea.Message.text(message)
  """
  @spec collect(Context.t(), Model.t(), [{:timeout, timeout()}]) ::
          {:ok, Message.Assistant.t()} | {:error, Error.t()}
  def collect(context, model, opts \\ [])

  def collect(%Context{} = context, %Model{} = model, []) do
    collect(context, model, timeout: default_collect_timeout())
  end

  def collect(%Context{} = context, %Model{} = model, timeout: timeout) do
    with {:ok, stream} <- stream(context, model) do
      await(stream, timeout)
    end
  end

  # The configured timeout is per-chunk; a whole generation is many chunks.
  defp default_collect_timeout do
    case Config.receive_timeout() do
      :infinity -> :infinity
      timeout -> timeout * 5
    end
  end
end
