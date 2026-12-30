Mix.ensure_application!(:hex)

[dependency_name | transitive_requirement] = Enum.drop_while(System.argv(), &(&1 == "--"))

# Mix only knows about transitive dependencies once their parents are fetched,
# and they have no requirement in a mixfile to limit the version. Declare them
# in the loaded project, so Hex applies the requirement when resolving.
with [requirement] <- transitive_requirement do
  app = String.to_atom(dependency_name)
  %{name: package, repo: repo} = Hex.Utils.lock(Mix.Dep.Lock.read()[app])
  deps = Mix.Project.config()[:deps] || []

  Mix.ProjectStack.merge_config(deps: deps ++ [{app, requirement, hex: package, repo: repo}])
end

Mix.Task.get!("deps.update").run([dependency_name, "--no-archives-check"])

version =
  Mix.Dep.Lock.read()
  |> Map.fetch!(String.to_atom(dependency_name))
  |> elem(2)

File.write!(".dependabot-result", version)
