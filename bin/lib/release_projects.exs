defmodule ExAgent.ReleaseProjects do
  def write!(version, output, paths) do
    Mix.start()
    root = File.cwd!()
    target = Version.parse!(version)
    core = Mix.Project.in_project(:exagent, ".", fn _module -> Mix.Project.config()[:version] end)
    companions = Enum.map(paths, &companion(&1, root, target))
    File.write!(output, :json.encode(%{core: core, companions: companions}))
  end

  defp companion(path, root, target) do
    Mix.Project.in_project(String.to_atom(path), path, fn module ->
      config = Mix.Project.config()
      version = config[:version]
      errors = dependency_errors(config, root, target, "checkout")

      errors =
        if path == "dashboard" do
          System.put_env("EXAGENT_DASHBOARD_HEX", "1")
          hex_config = module.project()
          System.delete_env("EXAGENT_DASHBOARD_HEX")

          version_errors =
            if hex_config[:version] == version,
              do: [],
              else: [
                "Hex project version #{inspect(hex_config[:version])} must match #{inspect(version)}."
              ]

          errors ++ version_errors ++ dependency_errors(hex_config, root, target, "Hex")
        else
          errors
        end

      %{path: path, version: version, errors: errors}
    end)
  end

  defp dependency_errors(config, root, target, profile) do
    deps = Enum.filter(Keyword.get(config, :deps, []), &(elem(&1, 0) == :exagent))

    case deps do
      [{:exagent, options}] when is_list(options) ->
        check_dependency(nil, options, root, target, profile)

      [{:exagent, requirement}] ->
        check_dependency(requirement, [], root, target, profile)

      [{:exagent, requirement, options}] ->
        check_dependency(requirement, options, root, target, profile)

      _ ->
        ["(#{profile}) needs exactly one {:exagent, ...} dependency."]
    end
  end

  defp check_dependency(requirement, options, root, target, profile) do
    path = options[:path]
    dependency = "(#{profile}) {:exagent, ...}"

    cond do
      profile == "Hex" && Keyword.has_key?(options, :path) ->
        ["#{dependency} needs a Hex version requirement."]

      Keyword.has_key?(options, :path) && !is_binary(path) ->
        ["#{dependency} has invalid path #{inspect(path)}."]

      is_binary(path) && Path.expand(path) != root ->
        ["#{dependency} path #{inspect(path)} must resolve to this ExAgent checkout."]

      Enum.any?([:git, :github], &Keyword.has_key?(options, &1)) or
          Keyword.get(options, :hex, :exagent) not in [:exagent, "exagent"] ->
        ["#{dependency} must reference this checkout or the exagent Hex package."]

      is_binary(path) && is_nil(requirement) ->
        []

      is_binary(requirement) ->
        case Version.parse_requirement(requirement) do
          {:ok, parsed} ->
            if Version.match?(target, parsed, allow_pre: false),
              do: [],
              else: [
                "#{dependency} requirement #{inspect(requirement)} does not admit #{target}."
              ]

          :error ->
            ["#{dependency} has invalid requirement #{inspect(requirement)}."]
        end

      true ->
        ["#{dependency} needs a path or a Hex version requirement."]
    end
  end
end

[version, output | paths] = System.argv()
ExAgent.ReleaseProjects.write!(version, output, paths)
