defmodule ExAgent.Test.DocumentationSnippet do
  @moduledoc false

  import ExUnit.Assertions

  @root Path.expand("../..", __DIR__)

  def block(file, heading, ordinal \\ 1, language \\ "elixir") do
    source = File.read!(Path.join(@root, file))
    [prefix, following] = String.split(source, heading <> "\n")
    section = following |> String.split(~r/^\#{2,3} /m, parts: 2) |> hd()
    fence = Regex.compile!("^```" <> Regex.escape(language) <> "\n(.*?)^```", "ms")
    matches = Regex.scan(fence, section, return: :index)
    [_, {offset, length}] = Enum.fetch!(matches, ordinal - 1)
    code = binary_part(section, offset, length)
    assert String.trim(code) != ""

    line =
      length(String.split(prefix <> heading <> "\n" <> binary_part(section, 0, offset), "\n"))

    hash = :crypto.hash(:sha256, code) |> Base.encode16(case: :lower)
    IO.puts("SELECT #{file}:#{line} block=#{ordinal} sha256=#{hash}")
    %{code: code, file: file, line: line}
  end

  def eval(snippet, bindings \\ [], prolog \\ "") do
    Code.eval_string(prolog <> snippet.code, bindings,
      file: snippet.file,
      line: snippet.line - (length(String.split(prolog, "\n")) - 1)
    )
  end
end
