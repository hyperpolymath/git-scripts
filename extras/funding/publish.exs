# SPDX-License-Identifier: MPL-2.0
try do
  ScriptManager.Funding.Gists.run(System.argv())
rescue
  e in RuntimeError ->
    IO.puts(:stderr, Exception.message(e))
    System.halt(1)

  _ ->
    IO.puts(:stderr, "Check the requested GitHub login, gh access, templates and response.")
    System.halt(1)
end
