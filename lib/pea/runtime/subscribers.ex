defmodule Pea.Runtime.Subscribers do
  @moduledoc false

  # Duplicate-key Registry mapping session_id to subscriber pids. Entries are
  # owned by the subscriber process, so subscriptions survive session restarts.

  @doc """
  Subscribes the calling process to `session_id`. Subscribing twice has no extra effect.
  """
  @spec subscribe(String.t()) :: :ok
  def subscribe(session_id) when is_binary(session_id) do
    if subscribed?(session_id) do
      :ok
    else
      {:ok, _registry} = Registry.register(__MODULE__, session_id, nil)
      :ok
    end
  end

  @doc "Ends the calling process's subscription to `session_id`, if it has one."
  @spec unsubscribe(String.t()) :: :ok
  def unsubscribe(session_id) when is_binary(session_id) do
    Registry.unregister(__MODULE__, session_id)
  end

  @doc "Returns whether the calling process is subscribed to `session_id`."
  @spec subscribed?(String.t()) :: boolean()
  def subscribed?(session_id) when is_binary(session_id) do
    session_id in Registry.keys(__MODULE__, self())
  end

  @doc "Sends `message` to every process subscribed to `session_id`."
  @spec dispatch(String.t(), term()) :: :ok
  def dispatch(session_id, message) when is_binary(session_id) do
    Registry.dispatch(__MODULE__, session_id, fn entries ->
      for {pid, _value} <- entries, do: send(pid, message)
    end)
  end

  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(_opts), do: Registry.child_spec(keys: :duplicate, name: __MODULE__)
end
