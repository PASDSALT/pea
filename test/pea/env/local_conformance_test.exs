defmodule Pea.Env.LocalConformanceTest do
  use ExUnit.Case, async: true

  # Local is the host: the BEAM's environment variables are the env's.
  use Pea.Env.ConformanceTest, env: Pea.Env.Local, isolated: false
end
