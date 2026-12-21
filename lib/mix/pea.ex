defmodule Mix.Pea do
  @moduledoc false

  # Shared by `mix pea.capture` and `mix pea.session`, which both take `--provider`
  # on the command line and hand Pea a module. Pea itself never turns a name into a
  # module — a `t:Pea.Model.t/0` carries the module — so the bridge lives here, with
  # the tasks, rather than in `Pea.API.Provider`.
  #
  # Two spellings are accepted. A bare name (`local_messages`, `anthropic`) is camelized
  # under `Pea.API`, which reaches `Pea.API.LocalMessages` and any `Pea.API.*` provider
  # a package on the code path adds, without a table to keep in step with them. A
  # dotted name (`My.Provider`) is taken as the module itself, which is how a
  # provider outside that namespace is named.
  #
  # `Module.concat/1` creates an atom from the argument. That is the trade a command
  # line makes: the name is typed once by an operator, not read off a network, and
  # the process ends when the task does.

  @spec provider!(String.t() | nil) :: module()
  def provider!(nil) do
    Mix.raise(
      "--provider is required: a module implementing Pea.API.Provider, as `local_messages` " <>
        "for one under Pea.API or `My.Provider` for one of your own"
    )
  end

  def provider!(name) when is_binary(name) do
    module = resolve(name)

    # Checked against the names on the code path, spelled exactly, rather than asked
    # of the loader: on a case-insensitive filesystem the loader finds `LocalMessages.beam`
    # for `Localmessages`, logs the mismatch, and a typo reads as a corrupt build.
    if available?(module) do
      Code.ensure_loaded!(module)
      implements!(module, name)
    else
      Mix.raise(
        "--provider #{name}: no module #{inspect(module)} in this build. A provider under " <>
          "Pea.API is named bare (local_messages, or acme for Pea.API.Acme once its package " <>
          "is a dependency); one of your own by its full module name."
      )
    end
  end

  defp available?(module) do
    name = Atom.to_charlist(module)

    Enum.any?(:code.all_available(), fn {available, _path, _loaded} -> available == name end)
  end

  defp resolve(name) do
    if String.contains?(name, ".") do
      Module.concat([name])
    else
      Module.concat([Pea.API, Macro.camelize(name)])
    end
  end

  defp implements!(module, name) do
    behaviours =
      module.module_info(:attributes)
      |> Keyword.get_values(:behaviour)
      |> List.flatten()

    if Pea.API.Provider in behaviours do
      module
    else
      Mix.raise(
        "--provider #{name}: #{inspect(module)} does not declare @behaviour Pea.API.Provider"
      )
    end
  end
end
