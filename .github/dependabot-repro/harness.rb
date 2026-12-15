# frozen_string_literal: true

# Reproduce the start of a grouped Dependabot cargo version update with dependabot-core's own
# classes, without the updater container or any network access:
#
#   1. fetch the manifests from a local gitoxide checkout (`Cargo::FileFetcher#files`),
#   2. parse them once, as `DependencySnapshot` does,
#   3. put them in a `DependencyGroupChangeBatch`, as `GroupUpdateCreation` does,
#   4. reparse the batch's current files, which is where the hosted jobs fail with
#      "No Cargo.toml!".
#
# Usage: ruby harness.rb JOB_JSON GITOXIDE_CHECKOUT

require "json"
require "pathname"
require "dependabot/job"
require "dependabot/cargo"
require "dependabot/updater/dependency_group_change_batch"

job_json, checkout = ARGV
abort "usage: #{$PROGRAM_NAME} JOB_JSON GITOXIDE_CHECKOUT" unless job_json && checkout

job = Dependabot::Job.new_update_job(
  job_id: "local-repro",
  job_definition: JSON.parse(File.read(job_json)),
  repo_contents_path: File.expand_path(checkout)
)
puts "job source directory: #{job.source.directory.inspect}"

fetcher = Dependabot::Cargo::FileFetcher.new(
  source: job.source,
  credentials: [],
  repo_contents_path: job.repo_contents_path,
  options: job.experiments,
  update_config: job.update_config # As `FileFetcherCommand` passes it, carrying `exclude-paths`.
)
files = fetcher.files

puts "\nfetched #{files.size} files; those whose path is the root manifest's:"
root_path = files.find { |f| f.name == "Cargo.toml" }&.path || "/Cargo.toml"
files.each_with_index do |f, i|
  next unless f.path == root_path

  puts format("  #%<i>d name=%<name>-20s path=%<path>s directory=%<dir>s support_file=%<sf>s",
              i: i, name: f.name.inspect, path: f.path, dir: f.directory, sf: f.support_file?)
end

def parse(files, job)
  Dependabot::Cargo::FileParser.new(
    dependency_files: files,
    repo_contents_path: job.repo_contents_path,
    source: job.source,
    credentials: [],
    reject_external_code: job.reject_external_code?,
    options: job.experiments
  ).parse
end

require "digest"

def digest(lines) = Digest::SHA256.hexdigest(lines.sort.join("\n"))[0, 16]

def dependency_digest(dependencies)
  digest(dependencies.map { |d| JSON.generate([d.name, d.version, d.requirements]) })
end

puts "exclude-paths: #{job.exclude_paths.inspect}"
puts "file names digest:            #{digest(files.map(&:name))}"
puts "file contents digest:         #{digest(files.map { |f| "#{f.name} #{Digest::SHA256.hexdigest(f.content.to_s)}" })}"

snapshot = parse(files, job)
puts "\nsnapshot parse: #{snapshot.size} dependencies"
puts "snapshot dependencies digest: #{dependency_digest(snapshot)}"

batch = Dependabot::Updater::DependencyGroupChangeBatch.new(initial_dependency_files: files)
current = batch.current_dependency_files(job)
names = current.map(&:name)
puts "batch current files: #{current.size}; includes a file named \"Cargo.toml\": #{names.include?('Cargo.toml')}"
puts "batch files at the root manifest's path: #{current.select { |f| f.path == root_path }.map(&:name).inspect}"

begin
  reparsed = parse(current, job)
  puts "reparse: #{reparsed.size} dependencies"
  puts "reparse dependencies digest:  #{dependency_digest(reparsed)}"
  puts "RESULT: reparse succeeded"
rescue StandardError => e
  puts "reparse raised #{e.class}: #{e.message}"
  puts "RESULT: reparse failed"
  exit 1
end
