# SPDX-License-Identifier: MPL-2.0
defmodule ScriptManager.FundingTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  alias ScriptManager.Funding
  alias ScriptManager.Funding.{Routes, Plan, GitHub}

  @repo "owner/alpha"
  @farm "owner/.git-private-farm"
  @yaml ".github/FUNDING.yml"
  @doc_path "docs/FUNDING.adoc"
  @page "= Support\n\n// funding:routes\n"
  @raw "github: [ada, grace]\ncustom:\n  - \"https://sponsor.test/p#support\"\n"

  defmodule Fake do
    def verify_accounts!(_names), do: :ok

    def init(name, visibility, files) do
      r = %{
        name: name,
        visibility: visibility,
        id: name,
        head: GitHub.hash(name),
        ref: name <> "-main",
        branch: "main",
        skip: nil
      }

      put(r, files)
    end

    def put(r, files) do
      Process.put({:repo, r.name}, r)

      t =
        Map.new(files, fn {p, v} ->
          sha = GitHub.hash(v)
          Process.put({:blob, sha}, v)
          {p, {"100644", sha}}
        end)

      Process.put({:tree, r.head}, t)
    end

    def list("owner") do
      names = ~w(owner/alpha owner/beta owner/.git-private-farm)
      Enum.map(names ++ Process.get(:more, []), &get/1)
    end

    def get(name), do: Process.get({:repo, name}) || raise("missing repo")
    def tree(r), do: Process.get({:tree, r.head}) || raise("missing tree")
    def blob(_, sha), do: Process.get({:blob, sha}) || raise("missing blob")
    def files(r), do: Map.new(tree(r), fn {p, {_, sha}} -> {p, blob(r, sha)} end)

    def parent!(r, title) do
      {^title, parent} = Process.get({:commit, r.head})
      parent
    end

    def commit(r, c, title) do
      if get(r.name) != r, do: raise("changed branch")
      if Process.get(:failure) == r.name, do: raise("write refused")
      Process.put(:writes, Process.get(:writes, []) ++ [r.name])
      head = GitHub.hash(r.head <> title)
      Process.put({:commit, head}, {title, r.head})
      put(%{r | head: head}, Map.merge(files(r), c) |> Map.reject(fn {_, v} -> is_nil(v) end))
      if Process.get(:lost) == r.name, do: raise("lost response")
      head
    end
  end

  setup do
    state =
      Path.join(
        System.tmp_dir!(),
        "funding-test-" <> Base.encode16(:crypto.strong_rand_bytes(10))
      )

    vars = %{"GIT_SCRIPTS_ALLOWED_OWNERS" => "owner", "XDG_STATE_HOME" => state}
    old = Map.take(System.get_env(), Map.keys(vars))
    System.put_env(vars)

    on_exit(fn ->
      Enum.each(Map.keys(vars), &System.delete_env/1)
      System.put_env(old)
      File.rm_rf!(state)
    end)

    Fake.init(@repo, "PUBLIC", %{})
    Fake.init("owner/beta", "PRIVATE", %{})
    Fake.init(@farm, "PRIVATE", %{"funding/FUNDING.yml" => @raw, "funding/FUNDING.adoc" => @page})
    %{state: state}
  end

  defp approve(prompt) do
    case Regex.run(~r/Type (apply [a-f0-9]{20})/, prompt) do
      [_, answer] -> answer
      _ -> "archive"
    end
  end

  defp call(args, expected \\ :ok, ask \\ &approve/1) do
    capture_io(:stderr, fn ->
      capture_io(fn -> assert Funding.run(args, Fake, ask) == expected end)
    end)
  end

  test "both shareable templates are usable, with no active routes in the sample" do
    assert Routes.parse!(File.read!("extras/funding/templates/FUNDING.yml")) == %{}

    page =
      Routes.document(File.read!("extras/funding/templates/FUNDING.adoc"), %{"github" => ["ada"]})

    assert page =~ "github.com/sponsors/ada"
    refute page =~ "// funding:routes"
  end

  test "YAML flow and block lists and literal fragments round trip without comments" do
    data = Routes.parse!("# local note\n" <> @raw <> "thanks_dev: u/gh/ada\nko_fi:\n")
    assert data["github"] == ["ada", "grace"]
    assert data["custom"] == ["https://sponsor.test/p#support"]
    refute Routes.encode(data) =~ "local note"
    assert Routes.parse!(Routes.encode(data)) == Routes.ready!(data)
  end

  test "refuses unsupported, duplicate, malicious and malformed mappings" do
    for yaml <- [
          "bogus: a",
          "github: a\ngithub: b",
          "ko_fi: [a,b]",
          "github: [",
          "github: &g a\npatreon: *g",
          "github: a\n---\npatreon: b",
          "github: [a,b,c,d,e,f]",
          "thanks_dev: ada",
          "custom: 'javascript:alert(1)'",
          "custom: https://x:y@site.test/p",
          "github: [ada, ada]",
          "tidelift: xyz/pkg",
          "custom: ['https://a.test','https://b.test','https://c.test','https://d.test','https://e.test']"
        ] do
      assert_raise RuntimeError, fn -> Routes.parse!(yaml) end
    end

    for yaml <- ["# inactive", "github: GITHUB_USERNAME", "custom: 'https://example.org/support'"] do
      assert_raise RuntimeError, fn -> Routes.parse!(yaml) |> Routes.ready!() end
    end
  end

  test "transfer prompts for each candidate and preserves populated slots" do
    base =
      Routes.parse!(
        "thanks_dev: u/gh/GITHUB_USERNAME\ngithub: [ada,GITHUB_USERNAME_2]\npatreon: existing"
      )

    donor = Routes.parse!("thanks_dev: u/gh/grace\ngithub: grace\npatreon: other")

    data =
      Routes.transfer(base, [{"owner/one (PRIVATE)", donor}], fn prompt ->
        assert prompt =~ "PRIVATE"
        if String.contains?(prompt, "github"), do: "no", else: "yes"
      end)

    assert data["thanks_dev"] == ["u/gh/grace"]
    assert data["github"] == base["github"]
    assert data["patreon"] == ["existing"]
  end

  test "filtering refuses third-party owners and ambiguous scope" do
    for name <- ["other/repo", "owner/../x", "owner/name?ref=bad", "owner/..", "owner"] do
      assert_raise RuntimeError, fn -> GitHub.name!(name) end
    end

    assert GitHub.name!("Owner/Mine") == "owner/mine"

    for args <- [
          ~w(--all --include owner/a),
          ~w(--apply --dry-run),
          ~w(--audit --apply),
          ~w(--add --replace),
          ~w(--apply --transfer --all)
        ] do
      assert_raise RuntimeError, fn -> Funding.parse(args) end
    end

    assert Funding.parse(["--include:owner/alpha"])[:include] == @repo
  end

  test "GraphQL metadata rejects redirects and classifies ineligible repos" do
    row = %{
      "nameWithOwner" => @repo,
      "id" => "1",
      "visibility" => "PUBLIC",
      "isArchived" => false,
      "isFork" => false,
      "isDisabled" => false,
      "viewerPermission" => "WRITE",
      "defaultBranchRef" => %{
        "id" => "branch",
        "name" => "main",
        "target" => %{"oid" => GitHub.hash("x")}
      }
    }

    assert GitHub.metadata!(row, "owner").skip == nil

    for {k, v} <- [
          {"isArchived", true},
          {"isFork", true},
          {"isDisabled", true},
          {"defaultBranchRef", nil},
          {"viewerPermission", "READ"},
          {"visibility", "INTERNAL"}
        ] do
      assert GitHub.metadata!(Map.put(row, k, v), "owner").skip
    end

    assert_raise RuntimeError, fn ->
      GitHub.metadata!(%{row | "nameWithOwner" => "other/alpha"}, "owner")
    end
  end

  test "one mutation includes both additions and deletions and pins the reviewed ref" do
    r = Fake.get(@repo)
    input = GitHub.input(r, %{@yaml => @raw, "FUNDING.md" => nil}, "test")
    assert input.expectedHeadOid == r.head
    assert input.branch.id == r.ref
    assert input.fileChanges.deletions == [%{path: "FUNDING.md"}]
    assert input.fileChanges.additions == [%{path: @yaml, contents: Base.encode64(@raw)}]
  end

  test "recursive search skips managed templates and archives" do
    paths = [
      "other/T/FuNdInG.RST",
      "FUNDING",
      "FUNDING.md",
      ".machine_readable/archive/funding/run/FUNDING.md",
      "extras/funding/templates/FUNDING.yml",
      "NOTFUNDING.yml"
    ]

    assert Plan.paths(Map.new(paths, &{&1, nil})) == Enum.sort(Enum.take(paths, 3))
  end

  test "add preserves lower-case names, old pages and mismatched canonical data" do
    for p <- [".github/funding.yml", @yaml, @doc_path] do
      Fake.init(@repo, "PUBLIC", %{p => "existing"})
      call(["--add", "--include", @repo, "--apply"], :error)
      assert Fake.files(Fake.get(@repo)) == %{p => "existing"}
    end

    refute Process.get(:writes)
  end

  test "symlink parent and unsafe archive paths are refused" do
    assert_raise RuntimeError, fn ->
      Plan.make(%{"docs" => {"120000", "link"}}, %{@doc_path => @page}, :add, "id", nil, nil)
    end

    assert_raise RuntimeError, fn -> Plan.safe!("a/../FUNDING.md") end
  end

  test "audit and dry run never write, excluded recipients are skipped, second add is a no-op" do
    call(~w(--audit --all))
    call(~w(--add --all))
    refute Process.get(:writes)
    call(~w(--add --all --apply --exclude owner/beta))
    assert Process.get(:writes) == [@repo]
    call(~w(--add --all --apply))
    call(~w(--validate --all))
    assert Process.get(:writes) == [@repo, "owner/beta"]
    assert Map.keys(Fake.files(Fake.get(@repo))) |> Enum.sort() == [@yaml, @doc_path]
    refute Fake.files(Fake.get(@repo))[@doc_path] =~ "PRIVATE"
  end

  test "approval is required even with --apply" do
    call(~w(--add --all --apply), :error, fn _ -> "" end)
    refute Process.get(:writes)
  end

  test "untrusted or explicitly excluded farm stops before writing" do
    call(["--all", "--add", "--exclude", @farm, "--apply"], :error)
    Fake.init(@farm, "PUBLIC", %{})
    call(~w(--all --add --apply), :error)
    refute Process.get(:writes)
  end

  test "farm sync precedes targets and private comments are stripped", %{state: state} do
    File.mkdir_p!(state)
    path = Path.join(state, "my funding.yml")
    File.write!(path, "# private note\ngithub: grace\n")
    args = ["--add", "--sync-farm", "--funding-yml", path, "--apply", "--include", @repo]
    Process.put(:failure, @farm)
    call(args, :error)
    refute Process.get(:writes)
    Process.delete(:failure)
    call(args)
    assert Process.get(:writes) == [@farm, @repo]
    assert Fake.files(Fake.get(@repo))[@yaml] == "github: \"grace\"\n"
  end

  test "replace preserves on skip, archives exact bytes on request, and reverts as a new commit",
       %{state: state} do
    files = %{
      "deep/FUNDING.md" => <<0, 255>>,
      ".github/funding.yml" => "github: old\n",
      @doc_path => "old"
    }

    Fake.init(@repo, "PUBLIC", files)
    args = ["--replace", "--include", @repo, "--apply"]
    call(args, :error, fn _ -> "keep" end)
    refute Process.get(:writes)
    call(args)
    [log] = Path.wildcard(state <> "/git-scripts/funding/*.jsonl")
    id = Path.basename(log, ".jsonl")
    out = Fake.files(Fake.get(@repo))
    assert out[".machine_readable/archive/funding/#{id}/deep/FUNDING.md"] == <<0, 255>>
    assert out[".machine_readable/archive/funding/#{id}/docs/FUNDING.adoc"] == "old"
    refute Map.has_key?(out, ".github/funding.yml")
    call(["--rollback", id])
    assert Process.get(:writes) == [@repo]
    call(["--rollback", id, "--apply"])
    assert Fake.files(Fake.get(@repo)) == files
    call(["--rollback", id, "--apply"], :error)
  end

  test "a changed branch stops the write" do
    call(["--add", "--include", @repo, "--apply"], :error, fn prompt ->
      Fake.put(%{Fake.get(@repo) | head: GitHub.hash("changed")}, %{})
      approve(prompt)
    end)

    refute Process.get(:writes)
  end

  test "legacy donor syntax and a yes decision save the value without editing its source" do
    Fake.init(@repo, "PUBLIC", %{".github/funding.yaml" => "thanks_dev: u/gh/ada\n"})

    call(["--transfer", @repo, "--sync-farm", "--apply"], :ok, fn prompt ->
      if prompt =~ "thanks_dev" do
        assert prompt =~ "owner/alpha (PUBLIC)"
        assert prompt =~ ".github/funding.yaml"
        "yes"
      else
        approve(prompt)
      end
    end)

    assert Process.get(:writes) == [@farm]
    assert Fake.files(Fake.get(@farm))["funding/FUNDING.yml"] =~ "u/gh/ada"
  end

  test "an explicitly read-only inventory works with read access and cannot become a write" do
    Fake.put(%{Fake.get(@repo) | skip: "no write permission"}, %{})
    call(["--audit", "--include", @repo])
    call(["--add", "--apply", "--include", @repo], :error)
    refute Process.get(:writes)
  end

  test "declined transfers and exclusions never change the selected donor" do
    Fake.init(@repo, "PUBLIC", %{@yaml => "thanks_dev: u/gh/ada\n"})
    call(["--transfer", "--all", "--exclude", @repo], :ok, fn _ -> flunk("excluded donor") end)
    call(["--transfer", "--include", @repo], :ok, fn _ -> "no" end)
    refute Process.get(:writes)
  end

  test "independent delete and keep decisions leave unrelated files and templates intact" do
    keep = %{"other/FUNDING.rst" => "keep", "extras/funding/templates/FUNDING.yml" => "template"}
    Fake.init(@repo, "PUBLIC", Map.put(keep, "FUNDING.md", "delete"))

    call(["--replace", "--include", @repo, "--apply", "--top-link"], :ok, fn prompt ->
      cond do
        prompt =~ "FUNDING.md" -> "delete"
        prompt =~ "FUNDING.rst" -> "keep"
        true -> approve(prompt)
      end
    end)

    result = Fake.files(Fake.get(@repo))
    assert Map.take(result, Map.keys(keep)) == keep
    assert result["FUNDING.adoc"] =~ "docs/FUNDING.adoc"
    refute result["FUNDING.md"]
  end

  test "one consent covers case variants of a GitHub login and shows every origin" do
    Fake.init(@farm, "PRIVATE", %{
      "funding/FUNDING.yml" => "# No accounts yet\n",
      "funding/FUNDING.adoc" => @page
    })

    Fake.init(@repo, "PUBLIC", %{@yaml => "github: Ada\n"})
    Fake.init("owner/beta", "PRIVATE", %{"nested/FUNDING.yml" => "github: ada\n"})

    call(~w(--transfer --sync-farm --all --apply), :ok, fn prompt ->
      if String.starts_with?(prompt, "Publish github") do
        assert prompt =~ "owner/alpha (PUBLIC)"
        assert prompt =~ "owner/beta (PRIVATE)"
        assert prompt =~ "nested/FUNDING.yml"
        send(self(), :offered)
        "yes"
      else
        approve(prompt)
      end
    end)

    assert_received :offered
    refute_received :offered
    assert Process.get(:writes) == [@farm]
    assert Fake.files(Fake.get(@farm))["funding/FUNDING.yml"] == "github: \"Ada\"\n"
  end

  test "declining a GitHub login also declines case variants while custom paths stay distinct" do
    sources = [
      {"first", %{"github" => ["Ada"], "custom" => ["https://support.test/One"]}},
      {"second", %{"github" => ["ada"], "custom" => ["https://support.test/one"]}}
    ]

    chosen =
      Routes.transfer(%{}, sources, fn prompt ->
        if String.starts_with?(prompt, "Publish github") do
          send(self(), :declined)
          "no"
        else
          "yes"
        end
      end)

    assert_received :declined
    refute_received :declined
    assert chosen == %{"custom" => ["https://support.test/One", "https://support.test/one"]}

    base = %{"github" => ["ADA", "GITHUB_USERNAME"]}
    donor = [{"third", %{"github" => ["ada"]}}]
    assert Routes.transfer(base, donor, fn _ -> flunk("duplicate offer") end) == base
  end

  test "refuses duplicate GitHub logins even with different casing" do
    assert_raise RuntimeError, fn -> Routes.parse!("github: [Ada, ada]") end
  end

  test "refuses rollback of an unrelated path" do
    assert_raise RuntimeError, fn ->
      Plan.undo!(%{"README" => {"100644", GitHub.hash("a")}}, %{}, "run", nil)
    end
  end

  test "bulk delivery cannot change inherited defaults behind an exclusion" do
    Fake.init("owner/.github", "PUBLIC", %{})
    Process.put(:more, ["owner/.github"])
    call(~w(--add --all --exclude owner/beta --apply))
    assert Process.get(:writes) == [@repo]
    call(~w(--add --include owner/.github --apply))
    assert Process.get(:writes) == [@repo, "owner/.github"]
  end

  test "unfinished account labels remain placeholders across common spellings" do
    for value <- ["to-do", "to_do", "To do", "todo"], do: assert(Routes.placeholder?(value))
  end

  test "source code and unknown funding extensions stay out of replacement" do
    files = %{
      "lib/script_manager/funding.ex" => "source",
      "src/FUNDING.rs" => "code",
      "FUNDING.unrecognised" => "manual"
    }

    Fake.init(@repo, "PUBLIC", files)
    tree = Fake.tree(Fake.get(@repo))
    assert Enum.sort(Plan.preserved(tree)) == Enum.sort(Map.keys(files))
    assert Plan.paths(tree) == []

    call(~w(--replace --include owner/alpha --apply), :ok, fn prompt ->
      unless prompt =~ "Type apply", do: flunk("offered a protected file for removal")
      approve(prompt)
    end)

    assert Map.take(Fake.files(Fake.get(@repo)), Map.keys(files)) == files
  end

  test "Git directories and submodules named funding are not documents" do
    assert Plan.paths(%{
             "extras/funding" => {"040000", "tree"},
             "nested/FUNDING" => {"160000", "submodule"},
             "docs/FUNDING.adoc" => {"100644", "file"}
           }) == [@doc_path]
  end

  test "a marker must be the entire line and the rendered output must be readable" do
    routes = Routes.parse!(@raw)

    for page <- [
          "text // funding:routes",
          "// funding:routes extra",
          @page <> @page,
          @page <> String.duplicate("x", 65500)
        ] do
      assert_raise RuntimeError, fn -> Routes.document(page, routes) end
    end

    crlf = Routes.document("= Support\r\n\r\n// funding:routes\r\n", routes)
    refute String.replace(crlf, "\r\n", "") =~ "\n"
    huge = for n <- 1..2, do: "https://support.test/#{n}" <> String.duplicate("a", 9000)
    assert_raise RuntimeError, fn -> Routes.encode(%{"custom" => huge}) end
    assert Routes.parse!(Routes.encode(routes)) == routes
  end

  test "no farm or target writes precede rollback preflight for a later oversized document" do
    for {path, action} <- [{"FUNDING.md", "delete"}, {@doc_path, "replace"}, {@yaml, "archive"}] do
      Fake.init("owner/beta", "PRIVATE", %{path => String.duplicate("x", 65537)})

      call(~w(--sync-farm --replace --all --apply), :error, fn prompt ->
        if prompt =~ "Type apply", do: flunk("prompted to commit"), else: action
      end)
    end

    refute Process.get(:writes)
  end

  test "oversized farm originals cannot be overwritten by local input", %{state: state} do
    Fake.init(@farm, "PRIVATE", %{"funding/FUNDING.yml" => String.duplicate("#", 65537)})
    File.mkdir_p!(state)
    file = Path.join(state, "local.yml")
    File.write!(file, @raw)
    call(["--sync-farm", "--apply", "--funding-yml", file], :error)
    refute Process.get(:writes)
  end

  test "bulk validation uses the same default exceptions as bulk delivery" do
    Fake.init("owner/.github", "PUBLIC", %{})
    Process.put(:more, ["owner/.github"])
    call(~w(--add --all --apply))
    call(~w(--validate --all))
    call(~w(--validate --include owner/.github), :error)
    Fake.put(%{Fake.get(@repo) | skip: "archived"}, %{})
    call(~w(--validate --include owner/alpha --include owner/beta), :error)
  end

  defp journal(state) do
    [log] = Path.wildcard(state <> "/git-scripts/funding/*.jsonl")
    {Path.basename(log, ".jsonl"), log}
  end

  test "recovery includes an accepted write with a lost reply and reverses farm last", %{
    state: state
  } do
    original = Fake.files(Fake.get(@farm))
    Process.put(:lost, "owner/beta")
    call(~w(--sync-farm --add --all --apply), :error)
    {id, log} = journal(state)
    assert length(File.stream!(log) |> Enum.to_list()) == 5
    assert Bitwise.band(File.stat!(log).mode, 0o777) == 0o600
    refute File.read!(log) =~ "sponsor.test"
    Process.delete(:lost)
    call(["--rollback", id])
    call(["--rollback", id, "--apply"])
    assert Process.get(:writes) == [@farm, @repo, "owner/beta", "owner/beta", @repo, @farm]
    assert Fake.files(Fake.get(@farm)) == original
    assert Fake.files(Fake.get(@repo)) == %{}
    assert Fake.files(Fake.get("owner/beta")) == %{}
  end

  test "refusal at an unchanged branch leaves earlier commits recoverable", %{state: state} do
    Process.put(:failure, "owner/beta")
    call(~w(--add --all --apply), :error)
    {id, _} = journal(state)
    call(["--rollback", id, "--apply"])
    assert Process.get(:writes) == [@repo, @repo]
  end

  test "mismatched unacknowledged diff aborts before any restoration", %{state: state} do
    Process.put(:lost, "owner/beta")
    call(~w(--add --all --apply), :error)
    {id, _} = journal(state)
    Process.delete(:lost)
    Fake.put(Fake.get("owner/beta"), %{@yaml => "github: outsider\n"})
    call(["--rollback", id, "--apply"], :error)
    assert Process.get(:writes) == [@repo, "owner/beta"]
  end

  test "a changed branch or mismatched pair blocks all rollback writes", %{state: state} do
    call(~w(--add --all --apply))
    {id, log} = journal(state)
    alpha = Fake.get(@repo)
    Fake.put(%{alpha | head: GitHub.hash("later")}, %{})
    call(["--rollback", id, "--apply"], :error)
    Process.put({:repo, @repo}, alpha)
    File.write!(log, String.replace(File.read!(log), "owner/alpha", "owner/other", global: false))
    call(["--rollback", id, "--apply"], :error)
    assert Process.get(:writes) == [@repo, "owner/beta"]
  end
end
