defmodule Pea.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      Pea.API.HTTP,
      {DynamicSupervisor, name: Pea.API.RequestSupervisor, strategy: :one_for_one},
      Pea.Runtime.Registry,
      Pea.Runtime.Subscribers,
      {Pea.Storage.Buffer, name: Pea.Storage.Default},
      {DynamicSupervisor, name: Pea.Runtime.Sessions, strategy: :one_for_one}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Pea.Supervisor)
  end
end
