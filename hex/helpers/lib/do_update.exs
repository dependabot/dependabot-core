# Log to stderr instead of stdout
:logger.remove_handler(:default)
:logger.add_handler(:to_stderr, :logger_std_h, %{config: %{type: :standard_error}})

# This is necessary because we can't specify :extra_applications to have :hex in other mixfiles.
Mix.ensure_application!(:hex)

[dependency_name | transitive_requirement] = System.argv()
dependency = String.to_atom(dependency_name)

# Mix only knows about transitive dependencies once their parents are fetched,
# and they have no requirement in a mixfile to limit the version. Declare them
# in the loaded project, so Hex applies the requirement when resolving.
with [requirement] <- transitive_requirement do
  %{name: package, repo: repo} = Hex.Utils.lock(Mix.Dep.Lock.read()[dependency])
  deps = Mix.Project.config()[:deps] || []

  Mix.ProjectStack.merge_config(
    deps: deps ++ [{dependency, requirement, hex: package, repo: repo}]
  )
end

# Fetch dependencies that needs updating
{dependency_lock, rest_lock} = Map.split(Mix.Dep.Lock.read(), [dependency])
Mix.Dep.Fetcher.by_name([dependency], dependency_lock, rest_lock, [])

args = [
  "deps.get",
  "--no-compile",
  "--no-elixir-version-check",
]

result =
  case System.cmd("mix", args, env: %{"MIX_EXS" => nil}, stderr_to_stdout: true) do
    {_results, 0} ->
      File.read("mix.lock")

    {results, _code} ->
      {:error, results}
  end

result
|> :erlang.term_to_binary()
|> Base.encode64()
|> IO.write()
