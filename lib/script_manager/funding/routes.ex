# SPDX-License-Identifier: MPL-2.0
defmodule ScriptManager.Funding.Routes do
  @moduledoc "Restricted funding schema over yamerl. The only published YAML is reconstructed from validated data."
  @platforms ~w(github buy_me_a_coffee ko_fi liberapay patreon polar open_collective thanks_dev issuehunt community_bridge lfx_crowdfunding tidelift custom)
  @examples ~r/(?:\b|_)(?:USERNAME(?:_\d+)?|USER_NAME|PROJECT-NAME|PACKAGE-NAME|PLATFORM-NAME|COLLECTIVE_SLUG|PLACEHOLDER|TO[ _-]?DO|REPLACE_ME)\b|example\.(?:org|com|net)\b|\.example(?:\/|$)/i
  @marker "// funding:routes"

  def parse!(text) do
    if byte_size(text) > 16384 or not String.valid?(text) or
         Regex.match?(~r/(?:^|[\s\[,{}:])(?:[*!&]|%TAG|%YAML)/m, text),
       do: raise("Use one plain funding mapping without tags, anchors or aliases")

    case yaml(text) do
      [] ->
        %{}

      [pairs] when is_list(pairs) ->
        Enum.reduce(pairs, %{}, fn
          {key, value}, acc when key in @platforms ->
            if Map.has_key?(acc, key), do: raise("Duplicate platform #{key}")

            values =
              case value do
                :null -> []
                value when is_binary(value) -> [value]
                value when is_list(value) and key in ["custom", "github"] -> value
                _ -> raise "Invalid value type for #{key}"
              end

            Enum.each(values, fn v ->
              unless is_binary(v) and (placeholder?(v) or valid?(key, v)),
                do: raise("Invalid #{key} value")
            end)

            check_count!(key, values)
            Map.put(acc, key, values)

          _, _ ->
            raise "Unknown funding key or invalid mapping"
        end)

      _ ->
        raise "Expected a single funding mapping"
    end
  end

  defp yaml(text) do
    {:ok, _} = Application.ensure_all_started(:yamerl)
    :yamerl_constr.string(text, str_node_as_binary: true, keep_duplicate_keys: true)
  catch
    _, _ -> raise "Invalid YAML"
  end

  def placeholder?(s), do: String.trim(s) == "" or Regex.match?(@examples, s)

  defp valid?("custom", s) do
    case URI.new(s) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil}}
      when scheme in ["https", "http"] and is_binary(host) ->
        Regex.match?(~r/\A[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}\z/, host) and
          not Regex.match?(~r/[\s\p{C}\[\]<>\\`]/u, s)

      _ ->
        false
    end
  end

  defp valid?("thanks_dev", "u/gh/" <> login), do: valid?("github", login)
  defp valid?("thanks_dev", _), do: false

  defp valid?("github", s),
    do:
      Regex.match?(~r/\A[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,37}[a-zA-Z0-9])?\z/, s) and
        not String.contains?(s, "--")

  defp valid?("tidelift", s),
    do: Regex.match?(~r{\A(?:npm|pypi|rubygems|maven|packagist|nuget)/[@a-zA-Z0-9._:/+-]+\z}, s)

  defp valid?(_, s), do: Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9_.-]*\z/, s)

  defp identity("github", value), do: String.downcase(value)
  defp identity(_, value), do: value

  defp check_count!(key, values) do
    max = Map.get(%{"custom" => 4, "github" => 5}, key, 1)

    keys = Enum.map(values, &identity(key, &1))

    if length(values) > max or Enum.uniq(keys) != keys,
      do: raise("Too many or repeated #{key} entries")
  end

  def ready!(map) do
    values = for {_, vs} <- map, v <- vs, do: v

    if values == [] or Enum.any?(values, &placeholder?/1),
      do: raise("Fill or comment out placeholders and supply at least one account")

    Enum.each(map, fn {k, vs} -> check_count!(k, vs) end)
    Map.reject(map, fn {_, vs} -> vs == [] end)
  end

  def encode(map) do
    clean = ready!(map)

    encoded =
      for key <- @platforms, Map.has_key?(clean, key), into: "" do
        val =
          case clean[key] do
            [v] -> v
            vs -> vs
          end

        "#{key}: #{JSON.encode!(val)}\n"
      end

    if parse!(encoded) != clean, do: raise("Funding data did not round trip")
    encoded
  end

  def transfer(base, sources, ask) do
    # Preserve explicit accounts. Offer competing values in a stable order with their origins.
    candidates =
      for {source, entries} <- sources,
          {key, vs} <- entries,
          v <- vs,
          not placeholder?(v),
          do: {{key, identity(key, v)}, {v, source}}

    candidates
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort()
    |> Enum.reduce(base, fn {{key, id}, matches}, acc ->
      # Retain the first spelling for review and include every source in one prompt.
      [{v, _} | _] = matches
      origins = Enum.map(matches, &elem(&1, 1)) |> Enum.uniq()
      old = Map.get(acc, key, [])
      present = Enum.any?(old, &(identity(key, &1) == id))
      slot = Enum.find_index(old, &placeholder?/1)

      open =
        old == [] or slot != nil or
          (Map.get(base, key, []) == [] and key in ["custom", "github"] and
             length(old) < if(key == "custom", do: 4, else: 5))

      if open and not present and
           ask.(
             "Publish #{key} = #{inspect(v)} from #{Enum.join(origins, ", ")} to the selected scope? [yes/no] "
           ) == "yes" do
        Map.put(acc, key, if(slot == nil, do: old ++ [v], else: List.replace_at(old, slot, v)))
      else
        acc
      end
    end)
  end

  def document(template, routes) do
    if byte_size(template) > 65536 or not String.valid?(template) or
         Regex.match?(~r/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]|\{funding_|^[ \t]*include::/m, template) or
         not Regex.match?(~r/^\/\/ funding:routes\r?$/m, template) or
         length(String.split(template, @marker)) != 2,
       do: raise("Use one #{inspect(@marker)} line and no includes or unresolved fields")

    lines =
      for k <- @platforms, v <- Map.get(ready!(routes), k, []) do
        case k do
          "github" ->
            "* https://github.com/sponsors/#{v}[Sponsor @#{v} on GitHub]"

          "custom" ->
            "* link:#{v}[Support this project at #{URI.parse(v).host}]"

          "thanks_dev" ->
            "* https://thanks.dev/#{v}[Support #{String.replace_prefix(v, "u/gh/", "")} on thanks.dev]"

          "open_collective" ->
            "* https://opencollective.com/#{v}[Open Collective · #{v}]"

          "ko_fi" ->
            "* https://ko-fi.com/#{v}[Ko-fi · #{v}]"

          "buy_me_a_coffee" ->
            "* https://www.buymeacoffee.com/#{v}[Buy Me a Coffee · #{v}]"

          "liberapay" ->
            "* https://liberapay.com/#{v}/[Liberapay · #{v}]"

          "patreon" ->
            "* https://www.patreon.com/#{v}[Patreon · #{v}]"

          _ ->
            "* #{String.replace(k, "_", " ")} — `#{v}` (see Sponsor)"
        end
      end

    newline = if String.contains?(template, "\r\n"), do: "\r\n", else: "\n"
    page = String.replace(template, @marker, Enum.join(lines, newline))
    if byte_size(page) > 65536, do: raise("Rendered page exceeds 64 KiB")
    page
  end
end
