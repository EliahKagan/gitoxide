# frozen_string_literal: true

# Time the parts of a grouped Dependabot cargo update that the October analysis found to dominate:
# a grouped job reparses every manifest and `Cargo.lock` once per checked package. This repeats
# that reparse with a fresh parser each time, as `GroupUpdateCreation` does, and also times
# `TomlRB.parse` alone on the same files.
#
# Usage: ruby timing.rb JOB_JSON GITOXIDE_CHECKOUT [ITERATIONS]

$stdout.sync = true

def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

def timed(label)
  start = now
  result = yield
  puts format("%-34s %8.3f s", label, now - start)
  result
end

def summary(label, samples)
  sorted = samples.sort
  median = sorted[sorted.size / 2]
  mean = samples.sum / samples.size
  puts format("%-34s n=%d min=%.3f median=%.3f mean=%.3f max=%.3f s",
              label, samples.size, sorted.first, median, mean, sorted.last)
end

job_json, checkout, iterations = ARGV
abort "usage: #{$PROGRAM_NAME} JOB_JSON GITOXIDE_CHECKOUT [ITERATIONS]" unless job_json && checkout
iterations = Integer(iterations || 10)

timed("load dependabot code") do
  require "json"
  require "dependabot/job"
  require "dependabot/cargo"
  require "dependabot/updater/dependency_group_change_batch"
end
puts "toml-rb #{Gem.loaded_specs['toml-rb']&.version}, sorbet-runtime #{Gem.loaded_specs['sorbet-runtime']&.version}"

job = Dependabot::Job.new_update_job(
  job_id: "local-timing",
  job_definition: JSON.parse(File.read(job_json)),
  repo_contents_path: File.expand_path(checkout)
)

files = timed("fetch files") do
  Dependabot::Cargo::FileFetcher.new(
    source: job.source, credentials: [], repo_contents_path: job.repo_contents_path, options: job.experiments
  ).files
end
puts "fetched #{files.size} files"

parse = lambda do |dependency_files|
  Dependabot::Cargo::FileParser.new(
    dependency_files: dependency_files,
    repo_contents_path: job.repo_contents_path,
    source: job.source,
    credentials: [],
    reject_external_code: job.reject_external_code?,
    options: job.experiments
  ).parse
end

dependencies = timed("snapshot parse") { parse.call(files) }
puts "#{dependencies.size} dependencies"

current = Dependabot::Updater::DependencyGroupChangeBatch.new(initial_dependency_files: files)
                                                      .current_dependency_files(job)

samples = Array.new(iterations) do
  start = now
  parse.call(current)
  now - start
end
summary("reparse (once per checked package)", samples)

lockfile = current.find { |f| f.name == "Cargo.lock" }
manifests = current.select { |f| f.name.end_with?("Cargo.toml") }
summary("TomlRB.parse Cargo.lock", Array.new(iterations) do
  start = now
  TomlRB.parse(lockfile.content)
  now - start
end)
summary("TomlRB.parse #{manifests.size} manifests", Array.new(iterations) do
  start = now
  manifests.each { |f| TomlRB.parse(f.content) }
  now - start
end)
