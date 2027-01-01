# SPDX-License-Identifier: MPL-2.0
defmodule ScriptManager.FundingGistsTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  alias ScriptManager.Funding.Gists

  defp api(:user), do: %{"login" => "tester"}
  defp api(:list), do: [Map.values(Process.get(:gists, %{}))]
  defp api({:get, id}), do: Process.get(:gists)[id]

  defp api({:create, payload}) do
    assert payload.public
    existing = Process.get(:gists, %{})
    id = Integer.to_string(map_size(existing) + 1)
    remote = payload |> JSON.encode!() |> JSON.decode!()

    row =
      Map.merge(remote, %{
        "owner" => %{"login" => "tester"},
        "id" => id,
        "html_url" => "https://gist.github.com/tester/" <> id
      })

    Process.put(:gists, Map.put(existing, id, row))
    row
  end

  test "preview and a changed template never make a request" do
    offline = fn _ -> flunk("unexpected API call") end
    assert capture_io(fn -> Gists.run([], offline) end) =~ "PREVIEW"

    dir =
      Path.join(System.tmp_dir!(), "gist-test-" <> Base.encode16(:crypto.strong_rand_bytes(10)))

    File.mkdir!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    File.write!(Path.join(dir, "FUNDING.yml"), "github: filled-in\n")

    assert_raise RuntimeError, ~r/Changed template/, fn ->
      Gists.run(["--publish-as", "tester"], offline, dir)
    end
  end

  test "two independent public Gists, account check and idempotent replay after interruption" do
    assert_raise MatchError, fn -> Gists.run(["--publish-as", "other"], &api/1) end
    args = ["--publish-as", "tester"]

    capture_io(fn ->
      assert_raise RuntimeError, ~r/interrupted/, fn ->
        Gists.run(args, fn
          {:create, %{files: %{"FUNDING.adoc" => _}}} -> raise("interrupted")
          op -> api(op)
        end)
      end
    end)

    assert map_size(Process.get(:gists)) == 1
    output = capture_io(fn -> Gists.run(args, &api/1) end)
    assert capture_io(fn -> Gists.run(args, &api/1) end) == output
    assert map_size(Process.get(:gists)) == 2

    for {id, path} <- [{"1", "FUNDING.yml"}, {"2", "FUNDING.adoc"}] do
      assert Map.keys(Process.get(:gists)[id]["files"]) == [path]
      assert output =~ "https://gist.github.com/tester/#{id}"
    end

    Process.put(:gists, put_in(Process.get(:gists), ["1", "public"], false))
    assert_raise RuntimeError, ~r/Conflicting/, fn -> Gists.run(args, &api/1) end
    assert map_size(Process.get(:gists)) == 2
  end
end
