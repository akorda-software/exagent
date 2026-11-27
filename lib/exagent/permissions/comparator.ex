defmodule ExAgent.Permissions.Comparator do
  @moduledoc false
  @compile {:no_warn_undefined, :idna}

  # Text commands are literal whitespace-delimited words. An argv element can
  # contain spaces. Neither representation accepts shell syntax.
  @shell_syntax ~r/[\x{60}$;&|<>()'"\x{5c}*?\[\]{}~#!\p{Cc}\p{Zl}\p{Zp}\x{200B}\x{FEFF}]|(?! )\p{Zs}/u
  @url ~r/\A(?<scheme>https?):\/\/(?<host>\[[0-9a-f:.]+\]|[^%:@\/?#\[\]]+)(?::(?<port>[0-9]{1,5}))?(?<rest>[\/?#].*)?\z/is
  @url_space_or_control ~r/[\x00-\x20\x7f\\]/
  @numeric_host ~r/(?:\A|\.)(?:[0-9]+|0x[0-9a-f]*)\z/
  # Reject ambiguous path separators, matrix parameters, encoded controls and
  # an encoded percent sign that could expose an escape on a second decode.
  @ambiguous_url_path ~r/;|%(?![0-9a-f]{2})|%(?:[01][0-9a-f]|23|25|2f|3[bf]|5c|7f)/i

  @type t ::
          {:command, [String.t(), ...]}
          | {:url, {{String.t(), String.t(), pos_integer()}, [String.t()]}}
          | {:path, [String.t()]}

  @spec compile(term()) :: {:ok, map(), t()} | :error
  def compile({:command, value}) do
    with {:ok, argv} <- argv(value), do: {:ok, data("command", argv), {:command, argv}}
  end

  def compile({:url, value}) do
    with {:ok, {{scheme, host, port}, segments} = prefix} <- url(value, :prefix) do
      canonical = "#{scheme}://#{host}:#{port}/#{Enum.join(segments, "/")}"
      {:ok, data("url", canonical), {:url, prefix}}
    end
  end

  def compile({:path, value}) do
    with true <- path_text?(value),
         type when type in [:absolute, :relative] <- Path.type(value) do
      path = Path.expand(value)
      {:ok, data("path", path), {:path, Path.split(path)}}
    else
      _ -> :error
    end
  rescue
    ArgumentError -> :error
    File.Error -> :error
    RuntimeError -> :error
  end

  def compile(_), do: :error

  defp data(type, value), do: %{"type" => type, "value" => value}

  @spec matches?(t(), term(), ExAgent.Permissions.action()) :: boolean() | :invalid
  def matches?({:command, prefix}, value, _action) do
    case argv(value) do
      {:ok, command} -> List.starts_with?(command, prefix)
      :error -> :invalid
    end
  end

  def matches?(comparator, values, action) when is_list(values) do
    if values == [] or List.improper?(values) do
      :invalid
    else
      Enum.reduce_while(values, action != :deny, fn value, matched? ->
        case matches_target?(comparator, value) do
          :invalid -> {:halt, :invalid}
          covers? when action == :deny -> {:cont, matched? or covers?}
          covers? -> {:cont, matched? and covers?}
        end
      end)
    end
  end

  def matches?(comparator, value, _action), do: matches_target?(comparator, value)

  defp matches_target?({:url, {origin, prefix}}, value) do
    case url(value, :target) do
      {:ok, {^origin, segments}} -> List.starts_with?(segments, prefix)
      {:ok, _} -> false
      :error -> :invalid
    end
  end

  defp matches_target?({:path, prefix}, value) do
    if path_text?(value) and Path.type(value) == :absolute do
      value |> Path.expand() |> Path.split() |> List.starts_with?(prefix)
    else
      :invalid
    end
  end

  defp argv(value) when is_binary(value),
    do: argv(:binary.split(value, [" ", "\t"], [:global, :trim_all]))

  defp argv([program | _] = words) do
    if not List.improper?(words) and Enum.all?(words, &literal_word?/1) and program != "" and
         not String.contains?(program, "=") do
      {:ok, words}
    else
      :error
    end
  end

  defp argv(_), do: :error

  defp literal_word?(word) do
    is_binary(word) and String.valid?(word) and not Regex.match?(@shell_syntax, word)
  end

  defp url(value, mode) when is_binary(value) do
    with true <- String.valid?(value) and not Regex.match?(@url_space_or_control, value),
         %{"scheme" => scheme, "host" => host, "port" => port, "rest" => rest} <-
           Regex.named_captures(@url, value),
         scheme = String.downcase(scheme, :ascii),
         {:ok, host} <- url_host(host, mode),
         {:ok, port} <- url_port(scheme, port),
         %{path: path} = uri <- :uri_string.parse(scheme <> "://" <> host <> rest),
         true <- mode == :target or not (is_map_key(uri, :query) or is_map_key(uri, :fragment)),
         {:ok, segments} <- url_path(path) do
      {:ok, {{scheme, host, port}, segments}}
    else
      _ -> :error
    end
  end

  defp url(_, _), do: :error

  defp url_host("[" <> address, _mode) do
    address = String.trim_trailing(address, "]")

    with {:ok, ip} <- :inet.parse_ipv6strict_address(String.to_charlist(address)) do
      {:ok, "[" <> List.to_string(:inet.ntoa(ip)) <> "]"}
    else
      _ -> :error
    end
  end

  defp url_host(domain, mode) do
    if Code.ensure_loaded?(:idna) do
      host =
        domain
        |> String.to_charlist()
        |> :idna.encode([:uts46, :std3_rules])
        |> List.to_string()
        |> String.trim_trailing(".")

      cond do
        host == "" -> :error
        Regex.match?(@numeric_host, host) -> ipv4(host)
        true -> {:ok, host}
      end
    else
      missing_idna(mode)
    end
  catch
    :exit, _ -> :error
  end

  defp missing_idna(:target), do: :error

  defp missing_idna(:prefix) do
    ExAgent.Options.invalid!(
      "Permissions",
      :rules,
      ~s({:idna, "~> 8.0"} in the host dependencies for URL host normalization)
    )
  end

  defp ipv4(host) do
    with {:ok, ip} <- :inet.parse_ipv4strict_address(String.to_charlist(host)),
         true <- List.to_string(:inet.ntoa(ip)) == host do
      {:ok, host}
    else
      _ -> :error
    end
  end

  defp url_port("http", ""), do: {:ok, 80}
  defp url_port("https", ""), do: {:ok, 443}

  defp url_port(_, port) do
    case String.to_integer(port) do
      number when number in 1..65535 -> {:ok, number}
      _ -> :error
    end
  end

  defp url_path(path) do
    if not Regex.match?(@ambiguous_url_path, path) and String.valid?(URI.decode(path)) do
      normalized = Regex.replace(~r/%([0-9a-f]{2})/i, path, &normalize_escape/2)
      {:ok, segments(normalized)}
    else
      :error
    end
  end

  defp normalize_escape(_, hex) do
    byte = String.to_integer(hex, 16)
    if URI.char_unreserved?(byte), do: <<byte>>, else: "%" <> String.upcase(hex, :ascii)
  end

  defp segments(path) do
    path
    |> String.split("/", trim: true)
    |> Enum.reduce([], fn
      ".", acc -> acc
      "..", [_ | parent] -> parent
      "..", [] -> []
      part, acc -> [part | acc]
    end)
    |> Enum.reverse()
  end

  defp path_text?(path),
    do:
      is_binary(path) and path != "" and String.valid?(path) and
        :binary.match(path, <<0>>) == :nomatch
end
