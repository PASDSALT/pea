defmodule Pea.Storage.Buffer.Lock do
  @moduledoc false

  alias Pea.Storage
  alias Pea.Storage.Buffer

  # All multi-session operations acquire locks in the same order. Callers holding
  # these locks must never synchronously call the writer.
  @doc false
  @spec sessions(Buffer.config(), [Storage.session_id()], (-> result)) :: result
        when result: var
  def sessions(config, session_ids, fun) do
    acquire(config.name, Enum.sort(Enum.uniq(session_ids)), fun)
  end

  defp acquire(_name, [], fun), do: fun.()

  defp acquire(name, [session_id | rest], fun) do
    :global.trans(
      {{__MODULE__, name, session_id}, self()},
      fn ->
        acquire(name, rest, fun)
      end,
      [node()]
    )
  end
end
