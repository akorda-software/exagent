defmodule G3.Source do
  def fingerprint do
    paths =
      ["mix.exs", "mix.lock", "README.md", "test/exagent/scenarios/real_providers_test.exs"] ++
        Path.wildcard("{lib,config}/**/*.{ex,exs}") ++
        Path.wildcard("test/support/live_qualification/*.{ex,exs,md,py}") ++
        Path.wildcard("test/support/live_qualification/fixtures/*")

    files =
      Map.new(Enum.sort(paths), fn path ->
        {path, Base.encode16(:crypto.hash(:sha256, File.read!(path)), case: :lower)}
      end)

    digest =
      files
      |> Enum.sort()
      |> Enum.map(&Tuple.to_list/1)
      |> Jason.encode!()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    %{sha256: digest, files: files}
  end
end
