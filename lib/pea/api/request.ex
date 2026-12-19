defmodule Pea.API.Request do
  @moduledoc false

  use GenServer, restart: :temporary

  alias Pea.{Config, Error, Model}
  alias Pea.API.{Context, HTTP}

  @max_error_body 65_536

  defmodule State do
    @moduledoc false

    @enforce_keys [
      :ref,
      :provider,
      :model,
      :decoder_module,
      :decoder,
      :translator_module,
      :translator,
      :owner
    ]
    defstruct [
      :ref,
      :provider,
      :model,
      :decoder_module,
      :decoder,
      :translator_module,
      :translator,
      :owner,
      :http_pid,
      :status,
      :headers,
      :request_id,
      :content_timeout,
      :content_timer,
      error_body: <<>>,
      terminated?: false
    ]

    @type t :: %__MODULE__{
            ref: reference(),
            provider: module(),
            model: Model.t(),
            decoder_module: module(),
            decoder: Pea.API.Decoder.state(),
            translator_module: module(),
            translator: Pea.API.Translator.state(),
            owner: pid(),
            http_pid: pid() | nil,
            status: non_neg_integer() | nil,
            headers: [{String.t(), String.t()}] | nil,
            request_id: String.t() | nil,
            content_timeout: timeout(),
            content_timer: reference() | nil,
            error_body: binary(),
            terminated?: boolean()
          }
  end

  @doc false
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc false
  @spec cancel(pid()) :: :ok
  def cancel(pid) do
    if Process.alive?(pid), do: GenServer.cast(pid, :cancel)
    :ok
  end

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)

    model = Keyword.fetch!(opts, :model)
    provider = Keyword.fetch!(opts, :provider)
    owner = Keyword.fetch!(opts, :owner)

    Process.monitor(owner)

    {decoder_module, decoder} = provider.decoder(model)
    {translator_module, translator} = provider.translator(model)

    state = %State{
      ref: Keyword.fetch!(opts, :ref),
      provider: provider,
      model: model,
      decoder_module: decoder_module,
      decoder: decoder,
      translator_module: translator_module,
      translator: translator,
      owner: owner,
      content_timeout: Keyword.get_lazy(model.opts, :content_timeout, &Config.content_timeout/0)
    }

    {:ok, arm_content_timer(state), {:continue, {:start_http, opts}}}
  end

  @impl GenServer
  def handle_continue({:start_http, opts}, state) do
    {:noreply, start_http(state, opts)}
  end

  defp start_http(state, opts) do
    %Context{} = context = Keyword.fetch!(opts, :context)
    %Model{} = model = Keyword.fetch!(opts, :model)
    credentials = Keyword.fetch!(opts, :credentials)

    parent = self()
    ref = state.ref
    provider = state.provider

    pid =
      spawn_link(fn ->
        request = provider.request(context, model, credentials)

        forward = fn chunk, acc ->
          send(parent, {:http, ref, chunk})
          {:cont, acc}
        end

        result = HTTP.stream(request, model.opts, :ok, forward)

        case result do
          {:ok, _acc} -> send(parent, {:http_done, ref})
          {:error, error, _acc} -> send(parent, {:http_failed, ref, error})
        end
      end)

    %{state | http_pid: pid}
  end

  @impl GenServer
  def handle_cast(:cancel, state) do
    finish(state, Error.new(:aborted, message: "cancelled by caller"))
  end

  @impl GenServer
  def handle_info({:timeout, timer, :content_timeout}, %State{content_timer: timer} = state) do
    finish(
      state,
      Error.new(:timeout, message: "no content for #{state.content_timeout}ms")
    )
  end

  def handle_info({:http, ref, chunk}, %State{ref: ref} = state) do
    handle_chunk(state, chunk)
  end

  def handle_info({:http_done, ref}, %State{ref: ref, status: 200} = state) do
    {trailing, decoder} = state.decoder_module.flush(state.decoder)
    {state, error} = translate(%{state | decoder: decoder}, trailing)

    finish(state, error)
  end

  def handle_info({:http_done, ref}, %State{ref: ref} = state) do
    error = state.provider.http_error(state.status, state.headers || [], state.error_body)

    finish(state, %{error | request_id: state.request_id})
  end

  def handle_info({:http_failed, ref, error}, %State{ref: ref} = state) do
    finish(state, error)
  end

  def handle_info({:EXIT, pid, reason}, %State{http_pid: pid} = state) do
    if reason == :normal do
      {:noreply, state}
    else
      finish(
        state,
        Error.new(:crash,
          message: "the process reading the response died",
          detail: %{reason: reason}
        )
      )
    end
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info({:DOWN, _monitor, :process, pid, _reason}, %State{owner: pid} = state) do
    finish(state, Error.new(:aborted, message: "the owner exited"))
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp handle_chunk(state, {:status, status}) do
    {:noreply, %{state | status: status}}
  end

  defp handle_chunk(state, {:headers, headers}) do
    request_id = state.provider.request_id(state.model, headers)
    translator = state.translator_module.put_request_id(state.translator, request_id)

    {:noreply, %{state | translator: translator, headers: headers, request_id: request_id}}
  end

  defp handle_chunk(%State{status: 200} = state, {:data, data}), do: decode(state, data)

  defp handle_chunk(%State{error_body: body} = state, {:data, data}) do
    keep = @max_error_body - byte_size(body)

    body =
      if keep <= 0 do
        body
      else
        body <> binary_part(data, 0, min(keep, byte_size(data)))
      end

    {:noreply, %{state | error_body: body}}
  end

  defp decode(state, data) do
    case state.decoder_module.decode(state.decoder, data) do
      {:ok, events, decoder} ->
        case translate(%{state | decoder: decoder}, events) do
          {state, nil} -> {:noreply, state}
          {state, error} -> finish(state, error)
        end

      {:error, error, events, decoder} ->
        {state, _translate_error} = translate(%{state | decoder: decoder}, events)

        finish(state, error)
    end
  end

  defp translate(state, protocol_events) do
    case state.translator_module.translate(state.translator, protocol_events) do
      {:ok, events, translator} ->
        state = %{state | translator: translator}
        Enum.each(events, &send_event(state, &1))

        {restart_content_timer(state, events), nil}

      {:error, error, translator} ->
        {%{state | translator: translator}, error}
    end
  end

  # Restarted by events only. Pings and partial frames leave it running.
  defp restart_content_timer(state, []), do: state
  defp restart_content_timer(%State{content_timer: nil} = state, _events), do: state

  defp restart_content_timer(state, _events) do
    _remaining = :erlang.cancel_timer(state.content_timer)
    arm_content_timer(state)
  end

  # A stale timeout carries an old timer ref and falls through to the catch-all.
  defp arm_content_timer(%State{content_timeout: :infinity} = state), do: state

  defp arm_content_timer(state) do
    %{state | content_timer: :erlang.start_timer(state.content_timeout, self(), :content_timeout)}
  end

  defp finish(%State{terminated?: true} = state, _error), do: {:stop, :normal, state}

  defp finish(state, error) do
    kill_http(state)
    send_event(state, state.translator_module.finish(state.translator, error))

    {:stop, :normal, %{state | terminated?: true}}
  end

  defp kill_http(%State{http_pid: nil}), do: :ok

  defp kill_http(%State{http_pid: pid}) do
    Process.unlink(pid)
    Process.exit(pid, :kill)
    :ok
  end

  defp send_event(%State{owner: owner, ref: ref}, event), do: send(owner, {:pea, ref, event})
end
