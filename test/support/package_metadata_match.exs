[reference, final] =
  for path <- System.argv() do
    {:ok, terms} = :file.consult(String.to_charlist(path))

    Enum.map(terms, fn
      {"files", files} when is_list(files) -> {"files", Enum.sort(files)}
      term -> term
    end)
  end

System.halt(if reference === final, do: 0, else: 1)
