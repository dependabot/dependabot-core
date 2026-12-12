# typed: strong
# frozen_string_literal: true

require "sorbet-runtime"
require "base64"
require "pathname"

require "dependabot/gradle/file_updater"

module Dependabot
  module Gradle
    class FileUpdater < Dependabot::FileUpdaters::Base
      module Wrapper
        class SymlinkHandler
          extend T::Sig

          sig do
            params(
              dependency_files: T::Array[Dependabot::DependencyFile],
              repo_contents_path: T.nilable(String)
            ).void
          end
          def initialize(dependency_files:, repo_contents_path:)
            @dependency_files = dependency_files
            @repo_contents_path = repo_contents_path
          end

          sig do
            params(
              local_files: T::Array[Dependabot::DependencyFile],
              files: T::Array[Dependabot::DependencyFile]
            ).returns(T::Array[Dependabot::DependencyFile])
          end
          def files_with_targets(local_files, files)
            all_files = files.dup
            target_files(local_files, all_files).each do |file|
              all_files << file unless all_files.any? { |candidate| candidate.path == file.path }
            end
            all_files
          end

          sig do
            params(
              local_files: T::Array[Dependabot::DependencyFile],
              files: T::Array[Dependabot::DependencyFile]
            ).returns(T::Array[Dependabot::DependencyFile])
          end
          def target_files(local_files, files)
            local_files.filter_map do |file|
              next unless file.type == "symlink"

              real_path = real_file_path(file)
              find_target_file(files, real_path) || build_target_file(file, real_path, local_files)
            end.uniq(&:path)
          end

          sig do
            params(
              temp_dir: T.any(Pathname, String),
              files: T::Array[Dependabot::DependencyFile]
            ).void
          end
          def populate_temp_directory(temp_dir, files)
            files.sort_by { |file| file.type == "symlink" ? 1 : 0 }.each do |file|
              in_path_name = File.join(temp_dir, file.directory, file.name)
              FileUtils.mkdir_p(File.dirname(in_path_name))
              if file.type == "symlink"
                target = Pathname.new(real_file_path(file))
                link_directory = Pathname.new(File.dirname(file.path.delete_prefix("/")))
                File.symlink(target.relative_path_from(link_directory).to_path, in_path_name)
              else
                File.binwrite(in_path_name, file.decoded_content)
              end
            end
          end

          sig do
            params(
              temp_dir: T.any(Pathname, String),
              local_files: T::Array[Dependabot::DependencyFile],
              updated_files: T::Array[Dependabot::DependencyFile]
            ).void
          end
          def update_files_content(temp_dir, local_files, updated_files)
            original_contents = original_target_contents(local_files, updated_files)
            processed_targets = T.let({}, T::Hash[String, T::Boolean])

            local_files.each do |file|
              real_path = real_file_path(file)
              unless processed_targets.key?(real_path)
                update_target_file_content(temp_dir, file, real_path, local_files, updated_files)
                processed_targets[real_path] = true
              end

              next unless file.type == "symlink"

              restore_symlink_alias_content(file, original_contents[real_path], updated_files)
            end
          end

          private

          sig do
            params(
              local_files: T::Array[Dependabot::DependencyFile],
              files: T::Array[Dependabot::DependencyFile]
            ).returns(T::Hash[String, T.nilable(String)])
          end
          def original_target_contents(local_files, files)
            contents = T.let({}, T::Hash[String, T.nilable(String)])
            local_files.each do |file|
              real_path = real_file_path(file)
              target_file = find_target_file(files, real_path)
              unless target_file
                raise Dependabot::DependencyFileNotResolvable,
                      "Could not find real wrapper file for #{file.name}"
              end

              contents[real_path] = target_file.content
            end
            contents
          end

          sig do
            params(
              temp_dir: T.any(Pathname, String),
              file: Dependabot::DependencyFile,
              real_path: String,
              local_files: T::Array[Dependabot::DependencyFile],
              files: T::Array[Dependabot::DependencyFile]
            ).void
          end
          def update_target_file_content(temp_dir, file, real_path, local_files, files)
            target_file = find_target_file(files, real_path)
            unless target_file
              raise Dependabot::DependencyFileNotResolvable,
                    "Could not find real wrapper file for #{file.name}"
            end

            target_path = File.join(temp_dir, real_path)
            f_content = target_file.binary? ? File.binread(target_path) : File.read(target_path)
            original_content = target_file.binary? ? target_file.decoded_content : target_file.content
            if f_content == original_content
              files.delete_at(T.must(files.index(target_file))) unless target_file_fetched?(real_path)
              return
            end

            updated_target = target_file.dup
            updated_target.content = updated_target.binary? ? Base64.encode64(f_content) : f_content
            if symlink_alias?(local_files, real_path)
              updated_target.mode = target_file_mode(local_files, real_path) || updated_target.mode
            end
            files[T.must(files.index(target_file))] = updated_target
          end

          sig { params(real_path: String).returns(T::Boolean) }
          def target_file_fetched?(real_path)
            @dependency_files.any? do |candidate|
              candidate.type != "symlink" && real_file_path(candidate) == real_path
            end
          end

          sig do
            params(local_files: T::Array[Dependabot::DependencyFile], real_path: String)
              .returns(T::Boolean)
          end
          def symlink_alias?(local_files, real_path)
            local_files.any? do |candidate|
              candidate.type == "symlink" && real_file_path(candidate) == real_path
            end
          end

          sig do
            params(
              file: Dependabot::DependencyFile,
              content: T.nilable(String),
              files: T::Array[Dependabot::DependencyFile]
            ).void
          end
          def restore_symlink_alias_content(file, content, files)
            alias_file = files.find do |candidate|
              candidate.type == "symlink" && candidate.path == file.path
            end
            return unless alias_file

            original_alias = alias_file.dup
            original_alias.content = content
            files[T.must(files.index(alias_file))] = original_alias
          end

          sig { params(file: Dependabot::DependencyFile).returns(String) }
          def real_file_path(file)
            path = if file.type == "symlink" && @repo_contents_path
                     target = Pathname.new(T.must(file.symlink_target))
                     if target.absolute?
                       raise Dependabot::DependencyFileNotResolvable, "Absolute wrapper symlink targets are unsupported"
                     end

                     Pathname.new(file.path.delete_prefix("/")).dirname.join(target)
                   else
                     Pathname.new(file.realpath)
                   end
            path = path.cleanpath.to_path.delete_prefix("/")
            if path == ".." || path.start_with?("../")
              raise Dependabot::DependencyFileNotResolvable, "Wrapper symlink target is outside the repository"
            end

            path
          end

          sig do
            params(files: T::Array[Dependabot::DependencyFile], real_path: String)
              .returns(T.nilable(Dependabot::DependencyFile))
          end
          def find_target_file(files, real_path)
            files.find do |candidate|
              candidate.type != "symlink" && real_file_path(candidate) == real_path
            end
          end

          sig do
            params(
              file: Dependabot::DependencyFile,
              real_path: String,
              local_files: T::Array[Dependabot::DependencyFile]
            ).returns(Dependabot::DependencyFile)
          end
          def build_target_file(file, real_path, local_files)
            source_directory = file.directory == "/" ? "." : file.directory.delete_prefix("/")
            target_name = Pathname.new(real_path).relative_path_from(Pathname.new(source_directory)).to_path
            mode = target_file_mode(local_files, real_path)

            Dependabot::DependencyFile.new(
              name: target_name,
              directory: file.directory,
              content: file.content,
              content_encoding: file.content_encoding,
              mode: mode
            )
          end

          sig do
            params(local_files: T::Array[Dependabot::DependencyFile], real_path: String)
              .returns(T.nilable(String))
          end
          def target_file_mode(local_files, real_path)
            executable_alias = local_files.find do |candidate|
              candidate.type == "symlink" &&
                candidate.mode == Dependabot::DependencyFile::Mode::EXECUTABLE &&
                real_file_path(candidate) == real_path
            end
            return executable_alias.mode if executable_alias

            repository_target_file_mode(real_path)
          end

          sig { params(real_path: String).returns(T.nilable(String)) }
          def repository_target_file_mode(real_path)
            return unless @repo_contents_path

            path = File.join(@repo_contents_path, real_path)
            return unless File.file?(path)

            executable = File.stat(path).mode.anybits?(0o111)
            executable ? Dependabot::DependencyFile::Mode::EXECUTABLE : Dependabot::DependencyFile::Mode::FILE
          end
        end
      end
    end
  end
end
