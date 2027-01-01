# SPDX-License-Identifier: MPL-2.0
defmodule ScriptManager.Funding.Gists do
  @moduledoc "Publish only the two reviewed, unfilled community templates."
  alias ScriptManager.Funding.GitHub

  @templates [
    {"FUNDING.yml", "GitHub funding routes template", "9f5c28d33ecab3a0cd646b0f1ee32fbe5ec627a7"},
    {"FUNDING.adoc", "Project funding page template", "77321d4bc31afe0e22647861f0c0fb74586019ed"}
  ]

  def run(args, api \\ &request/1, dir \\ "extras/funding/templates") do
    files =
      for {name, desc, oid} <- @templates do
        body = File.read!(Path.join(dir, name))

        unless GitHub.hash(body) == oid,
          do: raise("Changed template #{name}. Publication refused")

        {name, desc, body}
      end

    case args do
      [] ->
        for {name, _, body} <- files, do: IO.puts("PREVIEW · #{name}\n#{body}")

        IO.puts(
          "To publish both unfilled files publicly, run just funding-gists --publish-as LOGIN"
        )

      ["--publish-as", login] ->
        %{"login" => ^login} = api.(:user)
        listings = api.(:list) |> Enum.concat()
        # Resolve both names before the first POST. Never edit an existing Gist.
        prepared = Enum.map(files, &prepare(&1, login, listings, api))

        Enum.each(prepared, fn {name, desc, body, url} ->
          url =
            url ||
              api.(
                {:create, %{public: true, description: desc, files: %{name => %{content: body}}}}
              )
              |> verify!(login, name, body)

          IO.puts("#{name} · #{url}")
        end)

      _ ->
        raise "Use just funding-gists [--publish-as LOGIN]"
    end

    :ok
  end

  defp prepare({name, desc, body}, login, listings, api) do
    candidates = Enum.filter(listings, &(&1["description"] == desc))

    url =
      case candidates do
        [] ->
          nil

        [%{"id" => id}] ->
          unless Regex.match?(~r/\A[a-f0-9]+\z/, id), do: raise("Unexpected Gist ID")
          verify!(api.({:get, id}), login, name, body)

        _ ->
          raise "Multiple matching Gists for #{name}. Review manually"
      end

    {name, desc, body, url}
  end

  defp verify!(gist, login, name, body) do
    case gist do
      %{
        "owner" => %{"login" => ^login},
        "public" => true,
        "html_url" => url,
        "files" => %{^name => %{"content" => ^body}} = files
      }
      when map_size(files) == 1 ->
        unless String.starts_with?(url, "https://gist.github.com/"),
          do: raise("Unexpected Gist URL")

        url

      _ ->
        raise "Conflicting or incomplete Gist for #{name}. Review manually"
    end
  end

  defp request(:user), do: gh(["user"])
  defp request(:list), do: gh(["--paginate", "--slurp", "gists?per_page=100"])
  defp request({:get, id}), do: gh(["gists/" <> id])

  defp request({:create, payload}) do
    path =
      Path.join(
        System.tmp_dir!(),
        "funding-gist-" <> Base.url_encode64(:crypto.strong_rand_bytes(16))
      )

    File.write!(path, JSON.encode!(payload), [:exclusive])

    try do
      gh(["--method", "POST", "gists", "--input", path])
    after
      File.rm(path)
    end
  end

  defp gh(args) do
    case System.cmd("gh", ["api", "--hostname", "github.com" | args],
           stderr_to_stdout: true,
           env: [{"GH_DEBUG", nil}, {"GH_PROMPT_DISABLED", "1"}]
         ) do
      {json, 0} -> JSON.decode!(json)
      _ -> raise "Gist request failed. Check gh access and existing Gists before retrying"
    end
  end
end
