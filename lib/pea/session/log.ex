defmodule Pea.Session.Log do
  @moduledoc """
  Orders and validates the `t:Pea.Session.Entry.t/0` list of a session log.

  A log is valid when its `:seq` values run contiguously from `0` with no gaps
  or duplicates.

      {:ok, entries} = Pea.Storage.read_session(storage, "s1")
      {:ok, ordered} = Pea.Session.Log.order(entries)
      true = Pea.Session.Log.valid?(ordered)
  """

  alias Pea.Session.Entry

  @typedoc "Reason why a list of entries could not be ordered into a contiguous log."
  @type order_error :: {:gap, Entry.seq()} | {:duplicate_seq, Entry.seq()}

  @doc """
  Sorts `entries` by `:seq` and verifies that `:seq` runs from `0` with no gaps
  or duplicates.

  Accepts `entries` in any order. Returns `{:ok, ordered}` or
  `{:error, reason}`:

    * `{:gap, seq}` - no entry has `seq`, and an entry with a higher `:seq`
      exists.
    * `{:duplicate_seq, seq}` - more than one entry has `seq`.

  ## Examples

      iex> first = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      iex> second = Pea.Session.Entry.user_message(
      ...>   session_id: "s1", seq: 1, message: Pea.Message.user("again")
      ...> )
      iex> {:ok, ordered} = Pea.Session.Log.order([second, first])
      iex> Enum.map(ordered, &Pea.Message.text(&1.message))
      ["hi", "again"]

      iex> Pea.Session.Log.order([])
      {:ok, []}

      iex> late = Pea.Session.Entry.user_message(
      ...>   session_id: "s1", seq: 2, message: Pea.Message.user("hi")
      ...> )
      iex> Pea.Session.Log.order([late])
      {:error, {:gap, 0}}
  """
  @spec order([Entry.t()]) :: {:ok, [Entry.t()]} | {:error, order_error()}
  def order(entries) when is_list(entries) do
    ordered = Enum.sort_by(entries, & &1.seq)

    case contiguous(ordered, 0) do
      :ok -> {:ok, ordered}
      error -> {:error, error}
    end
  end

  defp contiguous([], _expected), do: :ok
  defp contiguous([%{seq: seq} | rest], seq), do: contiguous(rest, seq + 1)
  defp contiguous([%{seq: seq} | _rest], expected) when seq < expected, do: {:duplicate_seq, seq}
  defp contiguous([_entry | _rest], expected), do: {:gap, expected}

  @doc """
  Returns the entries of a session log in seq order, or raises.

  See `order/1`. Raises `ArgumentError` for a log `order/1` refuses.

  ## Examples

      iex> entry = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      iex> Pea.Session.Log.order!([entry]) == [entry]
      true
  """
  @spec order!([Entry.t()]) :: [Entry.t()]
  def order!(entries) do
    case order(entries) do
      {:ok, ordered} ->
        ordered

      {:error, {:gap, seq}} ->
        raise ArgumentError, "no entry with seq #{seq}"

      {:error, {:duplicate_seq, seq}} ->
        raise ArgumentError, "more than one entry with seq #{seq}"
    end
  end

  @doc """
  Returns `true` when `entries` is a whole log in seq order.

  The first seq is `0`, and each one after is the one before plus one.

  ## Examples

      iex> root = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      iex> reply = Pea.Session.Entry.user_message(
      ...>   session_id: "s1", seq: 1, message: Pea.Message.user("a")
      ...> )
      iex> Pea.Session.Log.valid?([root, reply])
      true
      iex> Pea.Session.Log.valid?([reply, root])
      false
      iex> Pea.Session.Log.valid?([reply])
      false

      iex> Pea.Session.Log.valid?([])
      true
  """
  @spec valid?([Entry.t()]) :: boolean()
  def valid?(entries) when is_list(entries) do
    entries
    |> Enum.with_index()
    |> Enum.all?(fn {entry, index} -> entry.seq == index end)
  end

  @doc """
  Returns `entries` when `valid?/1` holds, or raises `ArgumentError`.

  ## Examples

      iex> root = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      iex> Pea.Session.Log.validate!([root]) == [root]
      true

      iex> root = Pea.Session.Entry.user_message(session_id: "s1", message: Pea.Message.user("hi"))
      iex> late = Pea.Session.Entry.user_message(
      ...>   session_id: "s1", seq: 2, message: Pea.Message.user("a")
      ...> )
      iex> Pea.Session.Log.validate!([root, late])
      ** (ArgumentError) entries must be in seq order from 0, as Pea.Session.Log.order/1 returns; entry 1 has seq 2
  """
  @spec validate!([Entry.t()]) :: [Entry.t()]
  def validate!(entries) when is_list(entries) do
    entries
    |> Enum.with_index()
    |> Enum.each(fn {entry, index} ->
      if entry.seq != index do
        raise ArgumentError,
              "entries must be in seq order from 0, as Pea.Session.Log.order/1 returns; " <>
                "entry #{index} has seq #{entry.seq}"
      end
    end)

    entries
  end
end
