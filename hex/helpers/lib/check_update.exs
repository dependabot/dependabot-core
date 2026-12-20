# Log to stderr instead of stdout
:logger.remove_handler(:default)
:logger.add_handler(:to_stderr, :logger_std_h, %{config: %{type: :standard_error}})

defmodule UpdateChecker do
  def run(dependency_name, transitive_requirement) do
    # This is necessary because we can't specify :extra_applications to have :hex in other mixfiles.
    Mix.ensure_application!(:hex)

    if transitive_requirement, do: declare(dependency_name, transitive_requirement)

    # Update the lockfile in a session that we can time out
    task = Task.async(fn -> do_resolution(dependency_name) end)

    case Task.yield(task, 30000) || Task.shutdown(task) do
      {:ok, {:ok, :resolution_successful}} ->
        # Read the new lock
        {updated_lock, _updated_rest_lock} =
          Map.split(Mix.Dep.Lock.read(), [String.to_atom(dependency_name)])

        # Get the new dependency version
        version =
          updated_lock
          |> Map.get(String.to_atom(dependency_name))
          |> elem(2)

        {:ok, version}

      {:ok, {:error, error}} ->
        {:error, error}

      nil ->
        {:error, :dependency_resolution_timed_out}

      {:exit, reason} ->
        {:error, reason}
    end
  end

  defp do_resolution(dependency_name) do
    # Fetch dependencies that needs updating
    {dependency_lock, rest_lock} =
      Map.split(Mix.Dep.Lock.read(), [String.to_atom(dependency_name)])

    try do
      Mix.Dep.Fetcher.by_name([dependency_name], dependency_lock, rest_lock, [])

      {:ok, :resolution_successful}
    rescue
      error -> {:error, error}
    end
  end

  # Mix only knows about transitive dependencies once their parents are fetched,
  # and they have no requirement in a mixfile to limit the version. Declare them
  # in the loaded project, so Hex applies the requirement when resolving.
  defp declare(dependency_name, requirement) do
    app = String.to_atom(dependency_name)
    %{name: package, repo: repo} = Hex.Utils.lock(Mix.Dep.Lock.read()[app])
    deps = Mix.Project.config()[:deps] || []

    Mix.ProjectStack.merge_config(deps: deps ++ [{app, requirement, hex: package, repo: repo}])
  end
end

[dependency_name | transitive_requirement] = System.argv()

result =
  case UpdateChecker.run(dependency_name, List.first(transitive_requirement)) do
    {:ok, version} ->
      {:ok, version}

    {:error, %Version.InvalidRequirementError{} = error}  ->
      {:error, "Invalid requirement: #{error.requirement}"}

    {:error, %Mix.Error{} = error} ->
      {:error, "Dependency resolution failed: #{error.message}"}

    {:error, :dependency_resolution_timed_out} ->
      # We do nothing here because Hex is already printing out a message in stdout
      nil

    {:error, error} ->
      {:error, "Unknown error in check_update: #{inspect(error)}"}
  end

if not is_nil(result) do
  result
  |> :erlang.term_to_binary()
  |> Base.encode64()
  |> IO.write()
end
