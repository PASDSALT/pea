defmodule Pea.BackgroundTask.ConformanceTest do
  @moduledoc """
  Asserts the `Pea.BackgroundTask` contract against one manager, as an ExUnit suite.

      defmodule MyApp.Task.CounterTest do
        use ExUnit.Case, async: true

        use Pea.BackgroundTask.ConformanceTest,
          task: MyApp.Task.Counter,
          arg: 0
      end

  ## Options

    * `:task` - required. The manager module under test.
    * `:arg` - what `c:Pea.BackgroundTask.init/2` is given. Evaluated once per
      test. Defaults to `nil`.

  ## Tests

    * The behaviour is declared and every required callback is exported.
    * `describe/1` returns a kind and a summary, both strings.
    * `actions/1` lists pairs of strings, and the task lists `stop` and `logs`
      after them.
    * Every listed action answers `{:ok, content}` or `{:error, content}` when
      called with no arguments, from a fresh task each time.
    * `logs` on a fresh task answers.
    * `stop` replies and the process exits with `:shutdown`.
    * An action the task did not list is an error naming the actions.

  The test process stands in for the session. `start/3` starts a task that way
  for a manager's own tests.
  """

  alias Pea.BackgroundTask
  alias Pea.BackgroundTask.Context

  @doc false
  defmacro __using__(opts) do
    task =
      case Keyword.fetch(opts, :task) do
        {:ok, module} ->
          module

        :error ->
          raise ArgumentError,
                "use Pea.BackgroundTask.ConformanceTest expects :task, the module " <>
                  "implementing Pea.BackgroundTask — e.g. task: MyApp.Task.Counter"
      end

    arg = Keyword.get(opts, :arg)

    quote do
      @conformance_task unquote(task)

      defp __conformance_start__ do
        unquote(__MODULE__).start(@conformance_task, unquote(arg), [])
      end

      describe "conformance: the behaviour" do
        test "declares @behaviour Pea.BackgroundTask and exports every callback" do
          Code.ensure_loaded!(@conformance_task)

          assert unquote(BackgroundTask) in (@conformance_task.module_info(:attributes)[
                                               :behaviour
                                             ] || []),
                 "#{inspect(@conformance_task)} does not declare @behaviour Pea.BackgroundTask"

          for {name, arity} <- unquote(__MODULE__).required_callbacks() do
            assert function_exported?(@conformance_task, name, arity),
                   "#{inspect(@conformance_task)} is missing #{name}/#{arity}"
          end
        end
      end

      describe "conformance: describe/1 and actions/1" do
        test "describes itself with a kind and a summary" do
          {:ok, pid} = __conformance_start__()

          assert {:ok, %{id: "t1", kind: kind, summary: summary}} = BackgroundTask.describe(pid)
          assert is_binary(kind) and kind != ""
          assert is_binary(summary)
        end

        test "lists its own actions as pairs of strings, then stop and logs" do
          {:ok, pid} = __conformance_start__()

          assert {:ok, %{actions: actions}} = BackgroundTask.describe(pid)

          for {name, doc} <- actions do
            assert is_binary(name) and name != ""
            assert is_binary(doc) and doc != ""
          end

          names = Enum.map(actions, &elem(&1, 0))
          assert names == Enum.uniq(names)
          assert Enum.take(names, -2) == ["stop", "logs"]
        end
      end

      describe "conformance: actions" do
        test "every listed action answers with a tagged reply" do
          {:ok, pid} = __conformance_start__()
          {:ok, %{actions: actions}} = BackgroundTask.describe(pid)

          for {name, _doc} <- actions do
            {:ok, fresh} = __conformance_start__()
            args = if name == "wait", do: %{"timeout_ms" => 50}, else: %{}

            assert {tag, content} = BackgroundTask.action(fresh, name, args),
                   "#{name} did not answer"

            assert tag in [:ok, :error], "#{name} answered #{inspect(tag)}"

            assert is_binary(content) or is_list(content),
                   "#{name} answered with #{inspect(content)}"
          end
        end

        test "logs answers on a fresh task" do
          {:ok, pid} = __conformance_start__()

          assert {:ok, content} = BackgroundTask.action(pid, "logs", %{})
          assert is_binary(content)
        end

        test "stop replies, and the process exits with :shutdown" do
          {:ok, pid} = __conformance_start__()
          monitor = Process.monitor(pid)

          assert {:ok, content} = BackgroundTask.action(pid, "stop", %{})
          assert is_binary(content)
          assert_receive {:DOWN, ^monitor, :process, ^pid, :shutdown}, 2_000
          assert BackgroundTask.action(pid, "logs", %{}) == {:error, :not_found}
        end

        test "an action the task did not list is an error naming the actions" do
          {:ok, pid} = __conformance_start__()
          {:ok, %{actions: actions}} = BackgroundTask.describe(pid)
          names = BackgroundTask.action_names(actions)

          assert {:error, message} = BackgroundTask.action(pid, "no-such-action", %{})
          assert message == ~s(unknown action "no-such-action". Actions: #{names})
        end
      end
    end
  end

  @doc false
  @spec required_callbacks() :: [{atom(), arity()}]
  def required_callbacks do
    BackgroundTask.behaviour_info(:callbacks) --
      BackgroundTask.behaviour_info(:optional_callbacks)
  end

  @doc """
  Starts a task with the calling process as its session, under a supervisor of
  the test's own.

  The task is `"t1"` of a session with a fresh id. Every effect it performs
  arrives in the caller's mailbox as `{:pea_task, "t1", payload}`. The first
  message is `{:pea_task, "t1", {:started, pid, info}}` and the last is
  `{:pea_task, "t1", {:stopped, reason}}`. `opts` are
  `Pea.BackgroundTask`'s, plus `:context`, fields to set on the
  `Pea.BackgroundTask.Context` the task is given.
  """
  @spec start(module(), term(), keyword()) :: DynamicSupervisor.on_start_child()
  def start(module, arg, opts \\ []) when is_atom(module) and is_list(opts) do
    {fields, opts} = Keyword.pop(opts, :context, [])

    context =
      struct!(
        %Context{
          session: self(),
          session_id: Pea.Session.new_id(),
          task_id: "t1",
          root: File.cwd!(),
          tool_call_id: "call_1"
        },
        fields
      )

    # An id of its own per call, so one test can start several tasks.
    supervisor =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec({DynamicSupervisor, strategy: :one_for_one}, id: make_ref())
      )

    with {:ok, pid} <-
           DynamicSupervisor.start_child(
             supervisor,
             {BackgroundTask, {module, arg, context, opts, self()}}
           ) do
      send(pid, {BackgroundTask, :delivered})

      {:ok, pid}
    end
  end
end
