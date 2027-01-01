# SPDX-License-Identifier: MPL-2.0
defmodule ScriptManager.Funding.Plan do
  @moduledoc "Pure file planning with explicit, per-path decisions. nil denotes removal."
  alias ScriptManager.Funding.GitHub
  @archive ".machine_readable/archive/funding/"
  @reserved ["extras/funding/templates/", @archive]
  @documents ~w(.adoc .asciidoc .asc .md .mdx .markdown .mkd .rst .txt .text .org .wiki .textile
                .yml .yaml .json .toml .html .htm .pdf .odt .doc .docx .rtf)
  @yml ".github/FUNDING.yml"
  @doc_path "docs/FUNDING.adoc"
  @pointer "= Funding\n\nlink:docs/FUNDING.adoc[Ways to support this project]\n"

  def targets(yml, doc, link) do
    files = %{@yml => yml, @doc_path => doc}
    if link, do: Map.put(files, "FUNDING.adoc", @pointer), else: files
  end

  # Keep only funding paths and ancestors needed for case, mode and archive checks.
  # Rollback still examines both complete trees, including unrelated differences.
  def inventory(tree) do
    Map.filter(tree, fn {p, _} ->
      funding?(p) or
        String.downcase(p) in [
          ".github",
          "docs",
          ".machine_readable",
          ".machine_readable/archive"
        ] or
        String.starts_with?(String.downcase(p), ".machine_readable/archive/funding")
    end)
  end

  def paths(tree) do
    tree
    |> Map.reject(fn {_, item} -> match?({mode, _} when mode in ["040000", "160000"], item) end)
    |> Map.keys()
    |> Enum.filter(&funding?/1)
    |> Enum.sort()
  end

  # A basename alone would make the Elixir source funding.ex a deletion candidate.
  # Unknown formats remain visible in the audit and are never offered for removal.
  defp named?(p) do
    not String.starts_with?(String.downcase(p), @reserved) and
      Regex.match?(~r/\Afunding(?:\..+)?\z/i, Path.basename(p))
  end

  def funding?(p) do
    named?(p) and
      (String.downcase(Path.basename(p)) == "funding" or
         String.downcase(Path.extname(p)) in @documents)
  end

  def preserved(tree) do
    for {p, {mode, _}} <- tree,
        mode not in ["040000", "160000"],
        named?(p),
        not funding?(p),
        do: p
  end

  def safe!(p) do
    if String.starts_with?(p, "/") or String.split(p, "/") |> Enum.any?(&(&1 in [".", "..", ""])) or
         Regex.match?(~r/[\p{C}\\]/u, p),
       do: raise("Unusual path requires manual review")

    p
  end

  def regular!(tree, p) do
    safe!(p)

    case Map.fetch!(tree, p) do
      {"100644", sha} -> sha
      _ -> raise "Manual review needed for non-regular or executable #{inspect(p)}"
    end
  end

  defp check_parents!(tree, path) do
    dir = Path.dirname(path)

    if dir != "." do
      for {p, {mode, _}} <- tree, String.downcase(p) == String.downcase(dir) do
        if mode != "040000" or p != dir, do: raise("Directory conflict at #{inspect(dir)}")
      end

      check_parents!(tree, dir)
    end
  end

  defp same?(tree, p, bytes), do: tree[p] == {"100644", GitHub.hash(bytes)}

  defp aliases(tree, p),
    do: Enum.filter(Map.keys(tree), &(String.downcase(&1) == String.downcase(p) and &1 != p))

  def make(tree, desired, mode, run, read, ask) do
    for {p, bytes} <- desired do
      check_parents!(tree, p)
      if byte_size(bytes) > 65536, do: raise("Oversized document")

      if mode == :add and
           (aliases(tree, p) != [] or (Map.has_key?(tree, p) and not same?(tree, p, bytes))) do
        # Do not add a human page with a different recipient from an existing YAML.
        throw({:preserve, p})
      end

      if Map.has_key?(tree, p), do: regular!(tree, p)
    end

    legacy = if mode == :replace, do: paths(tree) -- Map.keys(desired), else: []

    changes =
      Enum.reduce(legacy, %{}, fn p, acc ->
        choice = ask.("#{inspect(p)} — archive / delete / keep [keep] ")

        if choice in ["archive", "delete"] do
          original = original!(tree, p, read)
          acc = if choice == "archive", do: archive(tree, p, run, original, acc), else: acc
          Map.put(acc, p, nil)
        else
          acc
        end
      end)

    Enum.reduce(desired, changes, fn {p, bytes}, acc ->
      if Enum.any?(aliases(tree, p), &(Map.fetch(acc, &1) != {:ok, nil})),
        do: throw({:preserve, p})

      cond do
        same?(tree, p, bytes) ->
          acc

        not Map.has_key?(tree, p) ->
          Map.put(acc, p, bytes)

        mode == :farm ->
          original!(tree, p, read)
          Map.put(acc, p, bytes)

        mode == :replace ->
          case ask.(
                 "#{inspect(p)} differs — archive then replace / replace / keep [keep] (type archive, replace or keep) "
               ) do
            "archive" ->
              archive(tree, p, run, original!(tree, p, read), acc) |> Map.put(p, bytes)

            "replace" ->
              original!(tree, p, read)
              Map.put(acc, p, bytes)

            _ ->
              throw({:preserve, p})
          end

        true ->
          throw({:preserve, p})
      end
    end)
  catch
    {:preserve, p} -> {:conflict, p}
  end

  # Check the recovery path while the whole run is still read-only.
  defp original!(tree, p, read) do
    sha = regular!(tree, p)
    bytes = read.(p)

    if byte_size(bytes) > 65536 or GitHub.hash(bytes) != sha,
      do: raise("Cannot guarantee restoration of #{inspect(p)}")

    bytes
  end

  defp archive(tree, p, run, original, changes) do
    dest = @archive <> run <> "/" <> p
    check_parents!(tree, dest)

    if Map.has_key?(tree, dest) or aliases(tree, dest) != [] or
         Enum.any?(Map.keys(changes), &(String.downcase(&1) == String.downcase(dest))),
       do: raise("Archive collision")

    Map.put(changes, dest, original)
  end

  def undo!(tree, before, run, read) do
    # The journal contains object IDs only. Never take replacement bytes from a local log.
    all = (Map.keys(tree) ++ Map.keys(before)) |> Enum.uniq()

    for p <- all, tree[p] != before[p], not directory?(tree[p], before[p]), into: %{} do
      safe!(p)

      is_archive =
        String.starts_with?(p, @archive <> run <> "/") and
          funding?(String.replace_prefix(p, @archive <> run <> "/", ""))

      unless funding?(p) or is_archive, do: raise("Unexpected non-funding change")
      if Map.has_key?(tree, p), do: regular!(tree, p)
      {p, if(Map.has_key?(before, p), do: read.(regular!(before, p)))}
    end
  end

  defp directory?(a, b),
    do: (is_nil(a) or match?({"040000", _}, a)) and (is_nil(b) or match?({"040000", _}, b))
end
