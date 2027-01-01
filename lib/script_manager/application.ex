# SPDX-License-Identifier: MPL-2.0
# Copyright (c) Jonathan D.A. Jewell <j.d.a.jewell@open.ac.uk>
defmodule ScriptManager.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    if web_disabled?() or not ScriptManager.WebApp.available?() do
      opts = [strategy: :one_for_one, name: ScriptManager.Supervisor]
      Supervisor.start_link([], opts)
    else
      # Ensure directories exist
      ScriptManager.WebApp.ensure_directories()

      children = [
        # Start the web interface when the application starts
        {Task, fn -> ScriptManager.WebApp.start() end}
      ]

      # See https://hexdocs.pm/elixir/Supervisor.html
      # for other strategies and supported options
      opts = [strategy: :one_for_one, name: ScriptManager.Supervisor]
      Supervisor.start_link(children, opts)
    end
  end

  defp web_disabled? do
    match?(["funding" | _], System.argv()) or
      System.get_env("SCRIPT_MANAGER_DISABLE_WEB") in ["1", "true", "TRUE"]
  end
end
