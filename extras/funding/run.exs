# SPDX-License-Identifier: MPL-2.0
# Isolate this extra from the optional web server and unrelated application dependencies.
File.cd!(Path.expand("../..", __DIR__))

unless Code.ensure_loaded?(:yamerl_constr) do
  Mix.install([{:yamerl, "== 0.10.0"}], lockfile: Path.join(__DIR__, "mix.lock"))
end

for path <- ~w(ownership_guard funding/git_hub funding/gists funding/plan funding/routes funding) do
  Code.require_file("lib/script_manager/#{path}.ex")
end

case System.argv() do
  ["--self-test"] ->
    ExUnit.start()
    Code.require_file("test/funding_test.exs")
    Code.require_file("test/funding_git_test.exs")
    Code.require_file("test/funding_gists_test.exs")

  args ->
    ScriptManager.Funding.main(args)
end
