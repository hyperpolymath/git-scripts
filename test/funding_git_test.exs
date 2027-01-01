# SPDX-License-Identifier: MPL-2.0
defmodule ScriptManager.FundingGitTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  alias ScriptManager.Funding

  @farm "owner/.git-private-farm"
  @public "owner/alpha"
  @private "owner/beta"
  @repos [@farm, @public, @private]
  @yaml ".github/FUNDING.yml"
  @doc_path "docs/FUNDING.adoc"
  @farm_yaml "funding/FUNDING.yml"
  @farm_doc "funding/FUNDING.adoc"
  @source "# private farm note\ngithub: ada\n"
  @published "github: \"ada\"\n"
  @template "= Support\n\n// funding:routes\n"

  defmodule LocalGit do
    @ref "refs/heads/main"
    @env [
      {"GIT_CONFIG_NOSYSTEM", "1"},
      {"GIT_CONFIG_GLOBAL", "/dev/null"},
      {"GIT_CONFIG_COUNT", "0"},
      {"GIT_CONFIG_PARAMETERS", nil},
      {"GIT_DIR", nil},
      {"GIT_COMMON_DIR", nil},
      {"GIT_INDEX_FILE", nil},
      {"GIT_OBJECT_DIRECTORY", nil},
      {"GIT_ALTERNATE_OBJECT_DIRECTORIES", nil},
      {"GIT_WORK_TREE", nil},
      {"GIT_AUTHOR_NAME", "Funding pilot"},
      {"GIT_AUTHOR_EMAIL", "funding-pilot@example.test"},
      {"GIT_COMMITTER_NAME", "Funding pilot"},
      {"GIT_COMMITTER_EMAIL", "funding-pilot@example.test"}
    ]

    def init(root, name, visibility) do
      dir = Path.join(root, Path.basename(name) <> ".git")

      command([
        "init",
        "--bare",
        "--quiet",
        "--initial-branch=main",
        "--object-format=sha1",
        "--template=",
        dir
      ])

      repo = %{name: name, visibility: visibility, id: name, ref: @ref, branch: "main", skip: nil}
      Process.put(__MODULE__, Map.put(repos(), name, {repo, dir}))
      commit(Map.put(repo, :head, nil), %{"README.adoc" => name <> "\n"}, "Seed")
    end

    def list("owner"), do: repos() |> Map.keys() |> Enum.map(&get/1)

    def get(name) do
      {repo, dir} = Map.fetch!(repos(), name)
      Map.put(repo, :head, git(dir, ["rev-parse", repo.ref]) |> String.trim())
    end

    def verify_accounts!(["ada"]), do: :ok

    def tree(repo) do
      git(directory(repo), ["ls-tree", "-rtz", repo.head])
      |> String.split(<<0>>, trim: true)
      |> Map.new(fn entry ->
        [meta, path] = String.split(entry, "\t", parts: 2)
        [mode, _type, sha] = String.split(meta, " ")
        {path, {mode, sha}}
      end)
    end

    def blob(repo, sha), do: git(directory(repo), ["cat-file", "blob", sha])

    def bytes(name, path) do
      repo = get(name)
      {"100644", sha} = Map.fetch!(tree(repo), path)
      blob(repo, sha)
    end

    def parent!(repo, title) do
      dir = directory(repo)

      if git(dir, ["show", "-s", "--format=%s", repo.head]) != title <> "\n",
        do: raise("Unexpected commit title")

      [_, parent] = git(dir, ["rev-list", "--parents", "-n1", repo.head]) |> String.split()
      parent
    end

    def commit(repo, changes, title) do
      dir = directory(repo)
      scratch = Path.join(dir, "pilot-#{System.unique_integer([:positive])}")
      File.mkdir!(scratch)
      index = [{"GIT_INDEX_FILE", Path.join(scratch, "index")}, {"GIT_WORK_TREE", scratch}]
      file = Path.join(scratch, "blob")

      try do
        git(dir, ["read-tree", repo.head || "--empty"], index)

        for {path, bytes} <- changes do
          if is_nil(bytes) do
            git(dir, ["update-index", "--force-remove", "--", path], index)
          else
            File.write!(file, bytes)
            sha = git(dir, ["hash-object", "-w", "--no-filters", "--", file]) |> String.trim()
            git(dir, ["update-index", "--add", "--cacheinfo", "100644", sha, path], index)
          end
        end

        tree = git(dir, ["write-tree"], index) |> String.trim()
        parent = if repo.head, do: ["-p", repo.head], else: []
        head = git(dir, ["commit-tree", tree, "-m", title] ++ parent) |> String.trim()
        git(dir, ["update-ref", repo.ref, head, repo.head || String.duplicate("0", 40)])
        head
      after
        File.rm_rf!(scratch)
      end
    end

    defp repos, do: Process.get(__MODULE__, %{})
    defp directory(repo), do: repos() |> Map.fetch!(repo.name) |> elem(1)

    defp git(dir, args, env \\ []), do: command(["--git-dir", dir | args], env)

    defp command(args, env \\ []) do
      env = Map.merge(Map.new(@env), Map.new(env)) |> Map.to_list()

      case System.cmd("git", args, env: env, stderr_to_stdout: true) do
        {out, 0} -> out
        {out, _} -> raise "Git command failed: #{out}"
      end
    end
  end

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "funding-git-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    state = Path.join(root, "state")
    vars = %{"GIT_SCRIPTS_ALLOWED_OWNERS" => "owner", "XDG_STATE_HOME" => state}
    previous = Map.take(System.get_env(), Map.keys(vars))
    File.mkdir!(root)
    System.put_env(vars)

    on_exit(fn ->
      Enum.each(Map.keys(vars), &System.delete_env/1)
      System.put_env(previous)
      File.rm_rf!(root)
    end)

    LocalGit.init(root, @farm, "PRIVATE")
    LocalGit.init(root, @public, "PUBLIC")
    LocalGit.init(root, @private, "PRIVATE")
    %{root: root, state: state}
  end

  test "preview is read only and apply commits the private farm before both recipients",
       context do
    yaml = Path.join(context.root, "source.yml")
    doc = Path.join(context.root, "source.adoc")
    File.write!(yaml, @source)
    File.write!(doc, @template)
    args = ~w(--add --all --top-link --sync-farm --funding-yml) ++ [yaml, "--funding-adoc", doc]
    before = heads()

    call(args, :ok, &unexpected_prompt/1)
    assert heads() == before
    assert logs(context.state) == []

    call(args ++ ["--apply"])
    [log] = logs(context.state)
    entries = File.stream!(log) |> Enum.map(&JSON.decode!/1)
    assert Enum.map(entries, & &1["name"]) == Enum.flat_map(@repos, &[&1, &1])

    confirmed = for entry <- entries, entry["after"], do: {entry["name"], entry["after"]}
    assert confirmed == Enum.map(@repos, &{&1, LocalGit.get(&1).head})

    title = "chore: reconcile funding [#{Path.basename(log, ".jsonl")}]"

    for name <- @repos do
      assert LocalGit.parent!(LocalGit.get(name), title) == before[name]
      assert LocalGit.bytes(name, "README.adoc") == name <> "\n"
    end

    assert LocalGit.bytes(@farm, @farm_yaml) == @published
    assert LocalGit.bytes(@farm, @farm_doc) == @template

    for name <- [@public, @private] do
      assert LocalGit.bytes(name, @yaml) == @published
      assert LocalGit.bytes(name, @doc_path) =~ "https://github.com/sponsors/ada"
      assert LocalGit.bytes(name, "FUNDING.adoc") =~ "link:docs/FUNDING.adoc["
    end

    assert LocalGit.bytes(@public, @doc_path) == LocalGit.bytes(@private, @doc_path)
    after_apply = heads()
    call(args ++ ["--apply"], :ok, &unexpected_prompt/1)
    call(~w(--validate --all --top-link), :ok, &unexpected_prompt/1)
    assert heads() == after_apply
    assert logs(context.state) == [log]
  end

  test "legacy archive, delete and keep choices roll back to the exact Git tree", %{state: state} do
    seed_farm()

    LocalGit.commit(
      LocalGit.get(@public),
      %{
        ".github/funding.yml" => "github: legacy\n",
        "deep/FUNDING.md" => <<0, 255, 10>>,
        "elsewhere/FUNDING.rst" => "Keep this page\n",
        @doc_path => "Legacy page\n"
      },
      "Seed legacy files"
    )

    repo = LocalGit.get(@public)
    before = LocalGit.tree(repo)
    args = ["--replace", "--include", @public, "--apply"]
    call(args, :error, fn _ -> "keep" end)
    assert LocalGit.get(@public) == repo
    assert logs(state) == []

    call(args, :ok, fn prompt ->
      cond do
        prompt =~ ".github/funding.yml" -> "delete"
        prompt =~ "elsewhere/FUNDING.rst" -> "keep"
        prompt =~ "deep/FUNDING.md" or prompt =~ @doc_path -> "archive"
        true -> approve(prompt)
      end
    end)

    [log] = logs(state)
    run = Path.basename(log, ".jsonl")
    replaced = LocalGit.get(@public)
    tree = LocalGit.tree(replaced)
    archive = ".machine_readable/archive/funding/#{run}/"
    assert LocalGit.bytes(@public, @yaml) == @published
    assert LocalGit.bytes(@public, @doc_path) =~ "https://github.com/sponsors/ada"
    assert tree[archive <> "deep/FUNDING.md"] == before["deep/FUNDING.md"]
    assert tree[archive <> @doc_path] == before[@doc_path]
    assert tree["elsewhere/FUNDING.rst"] == before["elsewhere/FUNDING.rst"]
    refute Map.has_key?(tree, ".github/funding.yml")
    refute Map.has_key?(tree, "deep/FUNDING.md")

    call(["--rollback", run], :ok, &unexpected_prompt/1)
    assert LocalGit.get(@public) == replaced
    call(["--rollback", run, "--apply"])
    rolled_back = LocalGit.get(@public)
    assert rolled_back.head != repo.head
    assert LocalGit.tree(rolled_back) == before
    call(["--rollback", run, "--apply"], :error, &unexpected_prompt/1)
    assert LocalGit.get(@public) == rolled_back
  end

  test "a stale recipient interrupts apply without replacing its newer branch head", %{
    state: state
  } do
    seed_farm()
    before = heads()

    call(~w(--add --all --apply), :error, fn prompt ->
      LocalGit.commit(
        LocalGit.get(@private),
        %{"notes.txt" => "Concurrent work\n"},
        "Concurrent work"
      )

      approve(prompt)
    end)

    assert LocalGit.get(@farm).head == before[@farm]
    assert LocalGit.get(@public).head != before[@public]
    assert LocalGit.bytes(@public, @yaml) == @published
    assert LocalGit.parent!(LocalGit.get(@private), "Concurrent work") == before[@private]
    assert LocalGit.bytes(@private, "notes.txt") == "Concurrent work\n"
    refute Map.has_key?(LocalGit.tree(LocalGit.get(@private)), @yaml)

    [log] = logs(state)

    [public_attempt, public_result, private_attempt] =
      File.stream!(log) |> Enum.map(&JSON.decode!/1)

    assert public_attempt["head"] == before[@public]
    assert public_result["after"] == LocalGit.get(@public).head
    assert private_attempt["name"] == @private
    assert private_attempt["head"] == before[@private]
    refute private_attempt["after"]
  end

  defp seed_farm do
    LocalGit.commit(
      LocalGit.get(@farm),
      %{@farm_yaml => @source, @farm_doc => @template},
      "Seed farm"
    )
  end

  defp heads, do: Map.new(@repos, &{&1, LocalGit.get(&1).head})
  defp logs(state), do: Path.wildcard(Path.join(state, "git-scripts/funding/*.jsonl"))

  defp call(args, expected \\ :ok, ask \\ &approve/1) do
    {{actual, output}, errors} =
      with_io(:stderr, fn -> with_io(fn -> Funding.run(args, LocalGit, ask) end) end)

    assert actual == expected, "Expected #{expected}, got #{actual}\n#{output}#{errors}"
  end

  defp approve(prompt) do
    [_, answer] = Regex.run(~r/Type (apply [0-9a-f]{20})/, prompt)
    answer
  end

  defp unexpected_prompt(prompt), do: flunk("Unexpected funding prompt: #{inspect(prompt)}")
end
