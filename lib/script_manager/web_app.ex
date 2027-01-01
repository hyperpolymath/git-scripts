# SPDX-License-Identifier: MPL-2.0
# Copyright (c) Jonathan D.A. Jewell <j.d.a.jewell@open.ac.uk>
defmodule ScriptManager.WebApp do
  @moduledoc """
  Main web application entry point
  Starts the Gossamer web server
  """

  @doc "The CLI distribution may be installed without a web server."
  def available?(adapter \\ Gossamer) do
    Code.ensure_loaded?(adapter) and function_exported?(adapter, :start, 1)
  end

  @doc """
  Start the web application
  """
  def start(adapter \\ Gossamer) do
    IO.puts("🌐 Starting Script Manager Web Interface...")
    IO.puts("======================================")

    # Start Gossamer web server
    port = 4000

    adapter.start(
      port: port,
      routes: ScriptManager.WebInterface.routes(),
      static_dir: "priv/static",
      template_dir: "priv/templates"
    )

    IO.puts("✅ Web interface started on http://localhost:#{port}")
    IO.puts("Press Ctrl+C to stop")
  end

  @doc """
  Create necessary directories
  """
  def ensure_directories do
    File.mkdir_p("priv/static")
    File.mkdir_p("priv/templates")
    File.mkdir_p("reports")
  end
end
