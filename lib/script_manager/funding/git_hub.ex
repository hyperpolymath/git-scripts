# SPDX-License-Identifier: MPL-2.0
defmodule ScriptManager.Funding.GitHub do
  @moduledoc "GitHub.com transport. Reads are pinned to an immutable tree. One mutation per branch."
  alias ScriptManager.OwnershipGuard

  @fields """
  id nameWithOwner visibility isArchived isDisabled isFork viewerPermission
  defaultBranchRef { id name target { oid } }
  """
  @list """
  query($owner:String!, $cursor:String) {
    repositoryOwner(login:$owner) {
      login repositories(first:100, after:$cursor, ownerAffiliations:[OWNER], orderBy:{field:NAME,direction:ASC}) {
        pageInfo { hasNextPage endCursor }
        nodes { #{@fields} }
      }
    }
  }
  """
  @one """
  query($owner:String!, $name:String!) {
    repository(owner:$owner, name:$name) { #{@fields} }
  }
  """
  @write """
  mutation($input:CreateCommitOnBranchInput!) {
    createCommitOnBranch(input:$input) { commit { oid } }
  }
  """

  def owner!(s) do
    unless is_binary(s) and Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9-]{0,38}\z/, s) and
             OwnershipGuard.owner_allowed?(s),
           do: raise("Owner outside config/owners.config or invalid owner")

    String.downcase(s)
  end

  def name!(s) do
    case String.split(s, "/") do
      [owner, repo] when repo not in [".", ".."] ->
        unless Regex.match?(~r/\A[a-zA-Z0-9._-]{1,100}\z/, repo),
          do: raise("Invalid repository name")

        owner!(owner) <> "/" <> String.downcase(repo)

      _ ->
        raise "Expected OWNER/REPO"
    end
  end

  def list(owner), do: pages(owner!(owner), nil, [])

  defp pages(owner, cursor, acc) do
    %{
      "repositoryOwner" => %{
        "login" => login,
        "repositories" => %{"nodes" => nodes, "pageInfo" => info}
      }
    } =
      graphql(@list, %{owner: owner, cursor: cursor})

    if String.downcase(login) != owner, do: raise("Owner redirect refused")
    items = Enum.map(nodes, &metadata!(&1, owner))

    case info do
      %{"hasNextPage" => false} ->
        Enum.reverse([items | acc]) |> List.flatten()

      %{"hasNextPage" => true, "endCursor" => next} when is_binary(next) and next != cursor ->
        pages(owner, next, [items | acc])

      _ ->
        raise "Incomplete repository pagination"
    end
  end

  def get(repo) do
    expected = name!(repo)
    [owner, name] = String.split(expected, "/")
    %{"repository" => row} = graphql(@one, %{owner: owner, name: name})
    r = metadata!(row, owner)
    if r.name != expected, do: raise("Renamed or transferred repository refused")
    r
  end

  def metadata!(
        %{
          "nameWithOwner" => full,
          "id" => id,
          "visibility" => vis,
          "isFork" => fork,
          "isArchived" => archived,
          "isDisabled" => disabled,
          "viewerPermission" => perm,
          "defaultBranchRef" => ref
        },
        owner
      )
      when is_boolean(fork) and is_boolean(archived) and is_boolean(disabled) and is_binary(id) do
    name = name!(full)
    unless String.starts_with?(name, owner!(owner) <> "/"), do: raise("Repository owner mismatch")

    {rid, branch, head} =
      case ref do
        nil ->
          {nil, nil, nil}

        %{"id" => rid, "name" => b, "target" => %{"oid" => h}}
        when is_binary(rid) and is_binary(b) ->
          {rid, b, oid!(h)}
      end

    reason =
      cond do
        archived -> "archived"
        disabled -> "disabled"
        fork -> "fork"
        vis not in ["PUBLIC", "PRIVATE"] -> "unsupported visibility"
        is_nil(head) -> "empty"
        perm not in ["ADMIN", "MAINTAIN", "WRITE"] -> "no write permission"
        true -> nil
      end

    %{name: name, id: id, visibility: vis, ref: rid, branch: branch, head: head, skip: reason}
  end

  def metadata!(_, _), do: raise("Missing repository metadata")

  def verify_accounts!(names) do
    kinds =
      Enum.map(names, fn login ->
        case request(["users/" <> login]) do
          %{"login" => actual, "type" => kind} when kind in ["User", "Organization"] ->
            if String.downcase(actual) != String.downcase(login),
              do: raise("Renamed sponsor account")

            kind

          _ ->
            raise "Cannot verify sponsor account"
        end
      end)

    if Enum.count(kinds, &(&1 == "User")) > 4 or Enum.count(kinds, &(&1 == "Organization")) > 1,
      do: raise("GitHub allows four developers and one organisation")

    :ok
  end

  def tree(r) do
    case request(["repos/#{name!(r.name)}/git/trees/#{oid!(r.head)}?recursive=1"]) do
      %{"truncated" => false, "tree" => items} when is_list(items) ->
        Map.new(items, fn %{"path" => p, "mode" => mode, "sha" => sha} ->
          {p, {mode, oid!(sha)}}
        end)

      _ ->
        raise "Incomplete Git tree. No changes planned"
    end
  end

  def blob(r, sha) do
    case request(["repos/#{name!(r.name)}/git/blobs/#{oid!(sha)}"]) do
      %{"encoding" => "base64", "content" => s, "sha" => ^sha, "size" => n} when n <= 65536 ->
        bytes = Base.decode64!(s, ignore: :whitespace)
        if byte_size(bytes) != n or hash(bytes) != sha, do: raise("Blob integrity mismatch")
        bytes

      _ ->
        raise "Unavailable or oversized funding document"
    end
  end

  def hash(bytes) do
    :crypto.hash(:sha, ["blob ", Integer.to_string(byte_size(bytes)), <<0>>, bytes])
    |> Base.encode16(case: :lower)
  end

  def parent!(r, title) do
    case request(["repos/#{name!(r.name)}/git/commits/#{oid!(r.head)}"]) do
      %{"parents" => [%{"sha" => sha}], "message" => msg} ->
        if String.trim(msg) != title, do: raise("Commit does not match funding run")
        oid!(sha)

      _ ->
        raise "Cannot verify parent"
    end
  end

  def commit(r, changes, title) do
    if get(r.name) != r or r.skip != nil, do: raise("Repository changed since review. Re-plan")
    input = input(r, changes, title)
    %{"createCommitOnBranch" => %{"commit" => %{"oid" => oid}}} = graphql(@write, %{input: input})
    oid!(oid)
  end

  def input(r, changes, title) do
    %{
      branch: %{id: r.ref},
      expectedHeadOid: r.head,
      message: %{headline: title},
      fileChanges: %{
        additions:
          for(
            {path, bytes} <- changes,
            is_binary(bytes),
            do: %{path: path, contents: Base.encode64(bytes)}
          ),
        deletions: for({path, nil} <- changes, do: %{path: path})
      }
    }
  end

  defp oid!(s) do
    unless is_binary(s) and Regex.match?(~r/\A[0-9a-f]{40}\z/, s),
      do: raise("Invalid Git object id")

    s
  end

  defp graphql(query, vars) do
    # Keep the mutation body out of process listings and logs.
    dir =
      Path.join(System.tmp_dir!(), "funding-" <> Base.url_encode64(:crypto.strong_rand_bytes(18)))

    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    path = Path.join(dir, "body.json")

    try do
      File.write!(path, JSON.encode!(%{query: query, variables: vars}), [:exclusive])
      result = request(["graphql", "--input", path])
      if Map.has_key?(result, "errors"), do: raise("GitHub GraphQL request failed")
      Map.fetch!(result, "data")
    after
      File.rm(path)
      File.rmdir(dir)
    end
  end

  defp request(args) do
    case System.cmd("gh", ["api", "--hostname", "github.com" | args],
           stderr_to_stdout: true,
           env: [{"GH_DEBUG", nil}, {"GH_PROMPT_DISABLED", "1"}]
         ) do
      {s, 0} ->
        JSON.decode!(s)

      {s, _} ->
        reason =
          cond do
            String.contains?(s, ["rate limit", "429"]) ->
              "rate limit"

            String.contains?(s, ["401", "403", "auth login"]) ->
              "authentication or permission denied"

            String.contains?(s, "404") ->
              "inaccessible repository or object"

            true ->
              "network, branch policy or API error"
          end

        raise "GitHub request failed (#{reason}). Check the branch before retrying"
    end
  rescue
    ErlangError -> raise "Install gh and authenticate with github.com"
  end
end
