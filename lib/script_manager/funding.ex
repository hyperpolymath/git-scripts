# SPDX-License-Identifier: MPL-2.0
defmodule ScriptManager.Funding do
  @moduledoc "Funding preview, approved transfers and per-repository commits."
  alias ScriptManager.Funding.{GitHub, Plan, Routes}
  alias ScriptManager.OwnershipGuard

  @keys [
    owner: :keep,
    include: :keep,
    exclude: :keep,
    all: :boolean,
    farm: :string,
    audit: :boolean,
    status: :boolean,
    validate: :boolean,
    add: :boolean,
    replace: :boolean,
    sync_farm: :boolean,
    transfer: :boolean,
    transfer_from: :string,
    top_link: :boolean,
    funding_yml: :string,
    funding_adoc: :string,
    rollback: :string,
    dry_run: :boolean,
    apply: :boolean,
    help: :boolean
  ]
  @farm_yaml "funding/FUNDING.yml"
  @farm_doc "funding/FUNDING.adoc"
  @help """
  Funding extra 0.2.0-rc.2 · GitHub.com
    just funding --audit --all [--owner OWNER] [--exclude OWNER/REPO]
    just funding --sync-farm --funding-yml FILE [--funding-adoc FILE]
    just funding --transfer --include OWNER/REPO [--sync-farm]
    just funding --add|--replace --include OWNER/REPO [--top-link]
    just funding --validate --all
    just funding --rollback RUN-ID
  Repeat --include or --exclude. --include:OWNER/REPO is accepted.
  --all uses the configured owners unless --owner narrows the list.
  --farm OWNER/.git-private-farm selects the private source when needed.
  --transfer-from OWNER/REPO selects a single donor. --transfer scans the selection.
  --dry-run is the default. --apply still requires interactive confirmation.
  """

  def main(argv) do
    if run(argv) != :ok, do: System.halt(1)
  end

  def menu do
    case answer("Funding audit · OWNER/REPO (blank cancels) ") do
      "" -> :ok
      name -> run(["--audit", "--include", name])
    end
  end

  def answer(prompt) do
    case IO.gets(prompt) do
      s when is_binary(s) -> String.trim(s)
      _ -> raise "Input closed. Review cancelled"
    end
  end

  def run(argv, api \\ GitHub, ask \\ &answer/1) do
    opts = parse(argv)

    cond do
      opts[:help] || argv == [] -> IO.puts(@help)
      opts[:rollback] -> rollback(opts, api, ask)
      true -> execute(opts, api, ask)
    end
  rescue
    e in [RuntimeError, File.Error, OptionParser.ParseError, ArgumentError] ->
      IO.puts(:stderr, "Funding stopped · " <> Exception.message(e))
      :error

    _ ->
      IO.puts(
        :stderr,
        "Funding stopped · incomplete response or unexpected data. Inspect the run log before retrying."
      )

      :error
  end

  def parse(argv) do
    argv =
      Enum.flat_map(argv, fn
        "--include:" <> s -> if s == "", do: ["--include"], else: ["--include", s]
        "--exclude:" <> s -> if s == "", do: ["--exclude"], else: ["--exclude", s]
        arg -> [arg]
      end)

    {opts, rest} = OptionParser.parse!(donor_args(argv), strict: @keys)

    if rest != [] or Enum.any?(opts, fn {_, v} -> v == false end),
      do: raise("Unexpected argument. See --help")

    if opts[:apply] && opts[:dry_run], do: raise("Choose --dry-run or --apply")

    if opts[:rollback] && Keyword.drop(opts, [:rollback, :dry_run, :apply]) != [],
      do: raise("Rollback takes only a run ID and preview/apply")

    if Enum.count([:audit, :status, :validate, :add, :replace], &opts[&1]) > 1,
      do: raise("Choose a single operation")

    if (opts[:audit] || opts[:status] || opts[:validate]) &&
         (opts[:apply] || opts[:sync_farm] || opts[:transfer] || opts[:transfer_from]),
       do: raise("Read-only operation")

    if opts[:transfer_from] && opts[:transfer], do: raise("Choose one transfer source")

    if (opts[:funding_yml] || opts[:funding_adoc]) && !opts[:sync_farm],
      do: raise("Local files require --sync-farm")

    if opts[:apply] && !(opts[:sync_farm] || opts[:add] || opts[:replace] || opts[:rollback]),
      do: raise("Name the write operation explicitly")

    if (opts[:transfer] || opts[:transfer_from]) && opts[:apply] && !opts[:sync_farm],
      do: raise("Use --sync-farm to save approved transfers")

    if opts[:owner] && !opts[:all], do: raise("Use --owner with --all")
    if opts[:all] && opts[:include], do: raise("Choose --all or explicit includes")
    opts
  end

  # Preserve the original --transfer OWNER/REPO spelling alongside --transfer --all.
  defp donor_args(["--transfer", "-" <> _ = flag | tail]),
    do: ["--transfer" | donor_args([flag | tail])]

  defp donor_args(["--transfer", repo | tail]), do: ["--transfer-from", repo | donor_args(tail)]
  defp donor_args([arg | tail]), do: [arg | donor_args(tail)]
  defp donor_args([]), do: []

  defp selected(opts, api) do
    excludes = Keyword.get_values(opts, :exclude) |> Enum.map(&GitHub.name!/1)
    includes = Keyword.get_values(opts, :include) |> Enum.map(&GitHub.name!/1)
    owners = Keyword.get_values(opts, :owner) |> Enum.map(&GitHub.owner!/1)
    owners = if owners == [], do: OwnershipGuard.allowed_owners(), else: owners

    repos =
      if opts[:all] do
        Enum.flat_map(owners, &api.list(GitHub.owner!(&1)))
      else
        includes |> Enum.uniq() |> Enum.reject(&(&1 in excludes)) |> Enum.map(&api.get/1)
      end

    items =
      repos
      |> Enum.uniq_by(& &1.name)
      |> Enum.reject(fn r ->
        GitHub.name!(r.name) in excludes or String.ends_with?(r.name, "/.git-private-farm")
      end)
      |> Enum.map(fn r ->
        # An owner-wide default could also affect repositories excluded from this run.
        if String.ends_with?(r.name, "/.github") &&
             (opts[:add] || opts[:replace] || opts[:validate]) do
          if opts[:all] do
            %{r | skip: "owner defaults require explicit --include"}
          else
            IO.puts("CAUTION · #{r.name} can affect every inheriting repository for this owner")
            r
          end
        else
          r
        end
      end)
      |> Enum.sort_by(& &1.name)

    audit? = opts[:audit] || opts[:status] || false

    {ok, skip} =
      Enum.split_with(items, &(is_nil(&1.skip) or (audit? and &1.skip == "no write permission")))

    Enum.each(skip, &IO.puts("SKIP #{&1.name} · #{&1.skip}"))
    IO.puts("#{length(ok)} eligible · #{length(skip)} ineligible")

    if opts[:validate] && opts[:include] && skip != [],
      do: raise("Cannot validate all explicitly selected repositories")

    if ok == [] &&
         (opts[:all] || opts[:include] || opts[:add] || opts[:replace] || opts[:transfer] ||
            opts[:validate]),
       do: raise("No eligible repositories")

    {ok, excludes}
  end

  defp farm!(opts, repos, excluded, api) do
    owners = Enum.uniq(Enum.map(repos, &hd(String.split(&1.name, "/"))))
    owners = if owners == [], do: OwnershipGuard.allowed_owners(), else: owners

    name =
      case {opts[:farm], owners} do
        {nil, [owner]} -> GitHub.name!(owner <> "/.git-private-farm")
        {nil, _} -> raise "Select one --farm OWNER/.git-private-farm"
        {s, _} -> GitHub.name!(s)
      end

    unless String.ends_with?(name, "/.git-private-farm") and name not in excluded,
      do: raise("Invalid or excluded farm")

    r = api.get(name)

    if r.visibility != "PRIVATE" or r.skip != nil,
      do: raise("Private, writable, non-fork farm required")

    IO.puts("Source #{name} @ #{r.head}")
    {r, api.tree(r)}
  end

  defp execute(opts, api, ask) do
    {repos, excluded} = selected(opts, api)
    if !opts[:apply], do: IO.puts("PREVIEW · no remote changes")

    mode =
      cond do
        opts[:replace] -> :replace
        opts[:add] -> :add
        opts[:validate] -> :validate
        opts[:sync_farm] || opts[:transfer] || opts[:transfer_from] -> :sync
        true -> :audit
      end

    if mode == :audit do
      if repos == [], do: raise("Select --all or --include OWNER/REPO")
      audit(repos, api)
    else
      {farm, ft} = farm!(opts, repos, excluded, api)
      seed = opts[:sync_farm] || opts[:transfer] || opts[:transfer_from]
      raw = source(farm, ft, @farm_yaml, opts[:funding_yml], seed, api)
      template = source(farm, ft, @farm_doc, opts[:funding_adoc], seed, api)
      base = Routes.parse!(raw)

      inputs =
        if mode != :sync || opts[:transfer] do
          Enum.map(repos, fn r -> {r, Plan.inventory(api.tree(r))} end)
        else
          []
        end

      donors =
        cond do
          opts[:transfer_from] ->
            name = GitHub.name!(opts[:transfer_from])

            if name in excluded or String.ends_with?(name, "/.git-private-farm"),
              do: raise("Excluded or reserved transfer source")

            donor = api.get(name)
            if donor.skip, do: raise("Ineligible transfer source")
            [{donor, api.tree(donor)}]

          opts[:transfer] ->
            inputs

          true ->
            []
        end

      routes =
        Routes.transfer(base, Enum.flat_map(donors, &donations(&1, api)), ask) |> Routes.ready!()

      yaml = Routes.encode(routes)
      page = Routes.document(template, routes)

      if opts[:apply] || mode == :validate,
        do: api.verify_accounts!(Map.get(routes, "github", []))

      desired = Plan.targets(yaml, page, opts[:top_link])
      run = new_id()

      fc =
        if opts[:sync_farm],
          do:
            Plan.make(
              ft,
              %{@farm_yaml => yaml, @farm_doc => template},
              :farm,
              run,
              reader(farm, ft, api),
              nil
            ),
          else: %{}

      if match?({:conflict, _}, fc), do: raise("Conflicting farm paths")

      if mode != :validate do
        IO.puts("Proposed publication\n" <> yaml <> "\n" <> page)
        if map_size(fc) > 0, do: IO.puts("Farm update · " <> Enum.join(Map.keys(fc), ", "))
      end

      plans =
        if mode == :sync,
          do: [],
          else:
            Enum.map(inputs, fn {r, t} ->
              IO.puts("#{r.name} · #{r.visibility} @ #{r.head}")

              changes =
                Plan.make(
                  t,
                  desired,
                  if(mode == :replace, do: :replace, else: :add),
                  run,
                  reader(r, t, api),
                  ask
                )

              show(changes, t)
              {r, changes}
            end)

      conflicts = Enum.count(plans, fn {_, c} -> not is_map(c) end)
      changes = for {r, c} <- plans, is_map(c) and map_size(c) > 0, do: {r, c}

      IO.puts(
        "#{length(changes)} would change · #{conflicts} preserved · #{length(plans) - length(changes) - conflicts} current"
      )

      if opts[:apply] && (changes != [] || map_size(fc) > 0) do
        approve!(ask, run)
        if api.get(farm.name) != farm, do: raise("Farm changed since preview")
        if map_size(fc) > 0, do: write(farm, fc, run, api)
        Enum.each(changes, fn {r, c} -> write(r, c, run, api) end)
      end

      if conflicts > 0 or (mode == :validate and changes != []), do: :error, else: :ok
    end
  end

  defp source(r, t, p, local, seed, api) do
    cond do
      local -> File.read!(local)
      Map.has_key?(t, p) -> reader(r, t, api).(p)
      seed -> File.read!(Path.join("extras/funding/templates", Path.basename(p)))
      true -> raise "Missing #{p}. Use --sync-farm first"
    end
  end

  defp reader(r, t, api), do: fn p -> api.blob(r, Plan.regular!(t, p)) end

  defp donations({r, t}, api) do
    for p <- Plan.paths(t), Regex.match?(~r/\.ya?ml$/i, p) do
      raw = reader(r, t, api).(p)
      origin = "#{r.name} (#{r.visibility}) #{inspect(p)} @ #{r.head}"

      try do
        {origin, Routes.parse!(raw)}
      rescue
        RuntimeError ->
          IO.puts("No import · review malformed or unsupported YAML in #{origin}")
          {origin, %{}}
      end
    end
  end

  defp audit(repos, api) do
    counts =
      Enum.frequencies_by(repos, fn r ->
        t = api.tree(r)
        paths = Plan.paths(t)

        for p <- Enum.sort(Plan.preserved(t)) do
          IO.puts("Unmanaged · #{r.name} · #{inspect(p)} (preserved)")
        end

        status =
          cond do
            paths == [] -> "missing"
            ".github/FUNDING.yml" not in paths -> "noncanonical"
            "docs/FUNDING.adoc" not in paths -> "missing page"
            true -> "both paths"
          end

        IO.puts("#{r.name} · #{r.visibility} · #{status} · #{inspect(paths)}")
        status
      end)

    IO.puts(JSON.encode!(counts))
  end

  defp show({:conflict, p}, _),
    do: IO.puts("PRESERVE entire repository · #{inspect(p)} conflicts")

  defp show(changes, t) do
    for {p, v} <- changes do
      verb =
        cond do
          is_nil(v) -> "REMOVE"
          Map.has_key?(t, p) -> "UPDATE"
          true -> "CREATE"
        end

      IO.puts("#{verb} #{inspect(p)}")
    end
  end

  defp new_id, do: Base.encode16(:crypto.strong_rand_bytes(10), case: :lower)
  defp title(run), do: "chore: reconcile funding [#{run}]"

  defp approve!(ask, run) do
    if ask.(
         "Confirm recipient identities, visibility and changes above. Type apply #{run} to commit: "
       ) != "apply " <> run, do: raise("Cancelled before writing")
  end

  defp logdir,
    do:
      Path.join(
        System.get_env("XDG_STATE_HOME") || Path.expand("~/.local/state"),
        "git-scripts/funding"
      )

  defp record(run, row) do
    path = Path.join(logdir(), run <> ".jsonl")
    File.mkdir_p!(logdir())
    File.chmod!(logdir(), 0o700)
    File.write!(path, [JSON.encode!(row), "\n"], [:append, :sync])
    File.chmod!(path, 0o600)
  end

  # Hash a canonical list of paths and resulting Git blob IDs, including deletions.
  # Keep payment data and file contents out of the receipt.
  defp fingerprint(paths, lookup) do
    rows = for p <- Enum.sort(paths), do: [p, lookup.(p)]
    :crypto.hash(:sha256, JSON.encode!(rows)) |> Base.encode16(case: :lower)
  end

  defp write(r, c, run, api, archive_run \\ nil) do
    digest = fingerprint(Map.keys(c), fn p -> if c[p], do: GitHub.hash(c[p]) end)

    row = %{
      name: r.name,
      id: r.id,
      head: r.head,
      ref: r.ref,
      visibility: r.visibility,
      plan: digest,
      archive_run: archive_run || run
    }

    IO.puts("Writing #{r.name} · recovery run #{run}")
    record(run, row)
    after_sha = api.commit(r, c, title(run))
    record(run, Map.put(row, :after, after_sha))
    IO.puts("COMMITTED #{r.name} #{after_sha} · run #{run}")
  end

  defp receipts(path) do
    rows = File.stream!(path) |> Enum.map(&JSON.decode!/1)

    entries =
      rows
      |> Enum.chunk_every(2)
      |> Enum.map(fn
        [before, %{"after" => sha} = confirmed] when is_binary(sha) ->
          if Map.delete(confirmed, "after") != before, do: raise("Mismatched journal rows")
          confirmed

        [%{"plan" => _} = attempt] when not is_map_key(attempt, "after") ->
          attempt

        _ ->
          raise "Unpaired or incomplete journal. Check the branch manually"
      end)

    if entries == [] or Enum.uniq_by(entries, & &1["name"]) != entries,
      do: raise("Empty or duplicate journal entries")

    Enum.reverse(entries)
  end

  defp check_run!(id) do
    unless is_binary(id) and Regex.match?(~r/\A[0-9a-f]{20}\z/, id), do: raise("Invalid run ID")
    id
  end

  defp restore(entry, id, api) do
    r = api.get(GitHub.name!(entry["name"]))

    unless is_nil(r.skip) and r.id == entry["id"] and r.ref == entry["ref"] and
             r.visibility == entry["visibility"] and
             (is_nil(entry["after"]) or r.head == entry["after"]),
           do: raise("Rollback blocked by changed repository #{r.name}")

    if is_nil(entry["after"]) and r.head == entry["head"] do
      IO.puts("Unconfirmed write · unchanged tip at #{r.name}, nothing to restore")
      []
    else
      parent = api.parent!(r, title(id))
      if parent != entry["head"], do: raise("Rollback parent mismatch")
      current = api.tree(r)
      prior = api.tree(%{r | head: parent})
      archive_run = check_run!(Map.get(entry, "archive_run", id))
      changes = Plan.undo!(current, prior, archive_run, &api.blob(r, &1))

      actual =
        fingerprint(Map.keys(changes), fn p ->
          if Map.has_key?(current, p), do: Plan.regular!(current, p)
        end)

      # Paired rc.1 receipts predate the digest. An unmatched write always needs one.
      unless map_size(changes) > 0 and
               (entry["plan"] == actual or
                  (is_binary(entry["after"]) and not Map.has_key?(entry, "plan"))),
             do: raise("Remote changes do not match the recorded funding plan")

      if is_nil(entry["after"]),
        do: IO.puts("Recovered unacknowledged commit #{r.head} in #{r.name}")

      IO.puts("Restore #{r.name} to funding state at #{parent}")
      show(changes, current)
      [{r, changes, archive_run}]
    end
  end

  defp rollback(opts, api, ask) do
    id = check_run!(opts[:rollback])
    entries = Path.join(logdir(), id <> ".jsonl") |> receipts()
    plans = Enum.flat_map(entries, &restore(&1, id, api))

    if opts[:apply] && plans != [] do
      run = new_id()
      approve!(ask, run)
      Enum.each(plans, fn {r, c, archive_run} -> write(r, c, run, api, archive_run) end)
    end

    :ok
  end
end
