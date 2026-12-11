# typed: strong
# frozen_string_literal: true

require "dependabot/go_modules/file_parser"

module Dependabot
  module GoModules
    class FileParser < Dependabot::FileParsers::Base
      class ToolLookup
        extend T::Sig

        class Provider < T::Struct
          const :path, String
          const :eligible, T::Boolean
        end

        sig do
          params(
            dependency_files: T::Array[Dependabot::DependencyFile],
            repo_contents_path: String,
            credentials: T::Array[Dependabot::Credential],
            manifest: Dependabot::DependencyFile
          ).void
        end
        def initialize(dependency_files:, repo_contents_path:, credentials:, manifest:)
          @dependency_files = dependency_files
          @repo_contents_path = repo_contents_path
          @credentials = credentials
          @manifest = manifest
        end

        sig { params(tools: T::Array[String]).returns(T::Hash[String, Provider]) }
        def resolve(tools)
          SharedHelpers.in_a_temporary_repo_directory(@manifest.directory, @repo_contents_path) do
            output = with_dependency_files { run_go_list(tools) }
            output ? parse_owners(tools, output) : {}
          rescue SharedHelpers::HelperSubprocessFailed
            # Rescuing outside this block would let Workspace#change stash pending updates.
            unresolved_owners
          end
        rescue SharedHelpers::HelperSubprocessFailed
          unresolved_owners
        end

        private

        sig { returns(T::Hash[String, Provider]) }
        def unresolved_owners
          Dependabot.logger.warn(
            "Could not resolve Go tool providers in #{@manifest.path}; leaving requirements unchanged"
          )
          {}
        end

        # -find inspects package locations without loading imports or running the tool.
        sig { params(tools: T::Array[String]).returns(String) }
        def run_go_list(tools)
          SharedHelpers.with_git_configured(credentials: @credentials) do
            mode = File.file?("vendor/modules.txt") ? "vendor" : "readonly"
            format = "{{if and (not .Error) .Module}}{{.ImportPath}} {{.Module.Path}} " \
                     "{{not (or .Module.Main .Module.Replace)}}{{end}}"
            SharedHelpers.run_shell_command(
              ["go", "list", "-e", "-find", "-mod=#{mode}", "-f", format, "--", *tools],
              env: { "GOWORK" => @manifest.name == "go.work" ? File.expand_path("go.work") : "off" },
              stderr_to_stdout: false,
              timeout: CommandHelpers::TIMEOUTS::NETWORK,
              fingerprint: "go list -find <tool_packages>"
            )
          end
        end

        sig { params(_blk: T.proc.returns(String)).returns(T.nilable(String)) }
        def with_dependency_files(&_blk)
          originals = T.let({}, T::Hash[String, T.nilable(String)])
          files = dependency_contents
          paths = files.keys | checksum_paths(files.keys)
          unless paths.all? { |path| path_in_repo?(path) }
            Dependabot.logger.warn(
              "Could not materialize Go tool files outside the repository; leaving requirements unchanged"
            )
            return nil
          end

          paths.each { |path| originals[path] = File.file?(path) ? File.binread(path) : nil }
          files.each do |path, content|
            next if originals[path] == content

            FileUtils.mkdir_p(File.dirname(path))
            File.binwrite(path, content)
          end
          yield
        ensure
          restore_files(originals) if originals
        end

        sig { returns(T::Hash[String, String]) }
        def dependency_contents
          @dependency_files.reject { |file| file.deleted? || file.vendored_file? }
                           .to_h { |file| [File.expand_path(file.name), file.decoded_content.b] }
        end

        sig { params(paths: T::Array[String]).returns(T::Array[String]) }
        def checksum_paths(paths)
          paths.filter_map do |path|
            case File.basename(path)
            when "go.mod" then File.join(File.dirname(path), "go.sum")
            when "go.work" then "#{path}.sum"
            end
          end
        end

        sig { params(path: String).returns(T::Boolean) }
        def path_in_repo?(path)
          root = File.realpath(@repo_contents_path)
          ancestor = Pathname.new(path)
          ancestor = ancestor.parent until ancestor.exist? || ancestor.symlink?
          resolved = ancestor.realpath.to_s
          resolved == root || resolved.start_with?("#{root}/")
        end

        sig { params(originals: T::Hash[String, T.nilable(String)]).void }
        def restore_files(originals)
          originals.each do |path, content|
            if content
              File.binwrite(path, content) unless File.file?(path) && File.binread(path) == content
            else
              File.delete(path)
            end
          rescue Errno::ENOENT
            # An absent checksum file may never have been created.
            raise if content
          end
        end

        sig { params(tools: T::Array[String], output: String).returns(T::Hash[String, Provider]) }
        def parse_owners(tools, output)
          eligibility_values = %w(true false)
          owners = output.each_line.filter_map do |line|
            tool, owner, eligible = line.split
            next unless tool && owner && eligibility_values.include?(eligible)

            [tool, Provider.new(path: owner, eligible: eligible == "true")]
          end.to_h
          tools.filter_map do |tool|
            unless owners.key?(tool)
              Dependabot.logger.warn("Could not resolve Go tool provider for #{tool}")
              next
            end

            [tool, owners.fetch(tool)]
          end.to_h
        end
      end
    end
  end
end
