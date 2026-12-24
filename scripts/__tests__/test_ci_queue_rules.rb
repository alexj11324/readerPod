# Exercise the actual CI guard against copies of the current merge policy.
require "fileutils"
require "json"
require "open3"
require "tmpdir"
require "yaml"

root = File.expand_path("../..", __dir__)
guard = File.join(root, "scripts/ci-governance-guard.sh")
policy = YAML.safe_load_file(File.join(root, ".mergify.yml"), aliases: true)
checks = 0
failures = []
Dir.mktmpdir do |dir|
  FileUtils.cp_r(File.join(root, ".github"), dir)
  FileUtils.mkdir_p(File.join(dir, "ios"))
  FileUtils.cp_r(File.join(root, "ios/TestPlans"), File.join(dir, "ios"))
  target = File.join(dir, ".mergify.yml")

  trial = lambda do |name, config, diagnostic = nil|
    if config
      File.write(target, "# speculative_checks is obsolete\n" + YAML.dump(config))
    else
      FileUtils.rm_f(target)
    end
    output, status = Open3.capture2e({ "READERPOD_CI_GUARD_ROOT" => dir }, "bash", guard)
    checks += 1
    valid = diagnostic ? (!status.success? && output.include?(diagnostic)) : status.success?
    failures << "#{name}: #{output}" unless valid
  end

  trial.call("missing merge policy", nil, ".mergify.yml")
  [2, 3, 5].each do |parallel|
    config = policy.dup
    config["merge_queue"] = policy.fetch("merge_queue").merge("max_parallel_checks" => parallel)
    config["queue_rules"] = policy.fetch("queue_rules").reverse
    trial.call("parallel capacity #{parallel}", config)
  end

  policy.fetch("queue_rules").each_index do |index|
    [nil, false, 1, 4].each do |value|
      config = policy.dup
      rules = config["queue_rules"] = policy.fetch("queue_rules").dup
      rules[index] = rules[index].merge("speculative_checks" => value)
      trial.call("retired field in queue #{index} with #{value.inspect}", config, "speculative_checks")
    end
  end

  rules = policy.fetch("merge_protections")
  reordered = rules.map { |rule| rule.merge("success_conditions" => rule.fetch("success_conditions").reverse) }
  trial.call("equivalent reordered protections", policy.merge("merge_protections" => reordered))
  narrow = rules.map { |rule| rule.merge("if" => ["base = main", "label = urgent"]) }
  trial.call("ordinary PRs left out", policy.merge("merge_protections" => narrow), "check-success = ")

  # The original text-based check found copies in the queue or a description
  # even after the corresponding requirement was removed from protections.
  # The four required contexts come from the main branch ruleset.
  [
    "Verify Spec Kit integrity, hygiene & SDD traceability",
    "SwiftLint Strict Gate (macOS)",
    "Backend CI Gate",
    "iOS Core & Build Gate"
  ].each do |context|
    gate = "check-success = #{context}"
    config = policy.dup
    config["merge_protections"] = rules.map do |rule|
      kept = rule.fetch("success_conditions").reject do |condition|
        condition.to_s.strip.match?(/\Acheck-success\s*=\s*#{Regexp.escape(context)}\z/)
      end
      rule.merge("description" => gate, "success_conditions" => kept)
    end
    trial.call("description only for #{gate}", config, gate)
  end
end
abort failures.join("\n") unless failures.empty?
puts "Verified #{checks} merge policy variations against the live CI guard."

# Ensure cross-surface SSOT files overlap every dependent scope so Mergify Direct Merge
# cannot bypass combined verification across ios, edge, and backend.
scope_files = policy.dig("scopes", "source", "files") || {}
match_scopes = lambda do |path|
  flags = File::FNM_PATHNAME | File::FNM_EXTGLOB
  scope_files.each_with_object([]) do |(name, cfg), matched|
    inc = Array(cfg["include"]).any? { |pat| File.fnmatch?(pat, path, flags) }
    exc = Array(cfg["exclude"]).any? { |pat| File.fnmatch?(pat, path, flags) }
    matched << name if inc && !exc
  end.sort
end
telemetry_scopes = match_scopes.call("shared/telemetry-registry.json")
abort "shared/telemetry-registry.json must match ios, edge, and backend scopes (got #{telemetry_scopes.inspect})" unless %w[backend edge ios].all? { |s| telemetry_scopes.include?(s) }
web_scopes = match_scopes.call("web/src/App.tsx")
abort "web/src/App.tsx must match disjoint web scope (got #{web_scopes.inspect})" unless web_scopes == ["web"]
puts "Verified cross-surface scope coverage (shared/telemetry-registry.json -> #{telemetry_scopes.join(", ")}, web -> #{web_scopes.join(", ")})."

# Replay the closed PR cancellation step (#108) with only jq on PATH and no inherited credentials.
workflow = YAML.safe_load_file(File.join(root, ".github/workflows/cancel-closed-pr-runs.yml"))
step = workflow.dig("jobs", "cancel-orphaned-runs", "steps", 0).fetch("run")
fake_gh = <<~'BASH'
  gh() {
    if [[ "$*" == "api -X GET repos/$REPO/actions/runs "* &&
          " $* " == *" branch=$HEAD_REF "* && " $* " == *" event=pull_request "* ]]; then
      printf '%s\n' "$RUNS"
    else
      printf '%s\n' "$*" >> calls
    fi
  }
BASH

Dir.mktmpdir do |dir|
  jq, lookup = Open3.capture2("/bin/sh", "-c", "command -v jq")
  abort "Closed PR cancellation tests require jq on PATH." unless lookup.success?
  File.symlink(File.expand_path(jq.chomp), File.join(dir, "jq"))
  calls = File.join(dir, "calls")
  { "fix/mergify/merge-queue/108" => false, "mergify/merge-queue/main/108" => true }.each do |branch, queue|
    runs = []
    expected = []
    %w[queued in_progress waiting requested pending completed].each do |status|
      # A queue branch owns even runs with stale metadata. Ordinary branches need a SHA or PR match.
      [
        ["old", nil, queue], ["old", [], queue], ["old", [1080], queue],
        ["head", nil, true], ["head", [1080], true], ["head", [108], true],
        ["old", [108], true], ["old", [1080, 108], true]
      ].each do |sha, numbers, related|
        id = runs.size + 1
        runs << { id: id, status: status, name: "Job #{id}", head_branch: branch,
                  head_sha: sha, pull_requests: numbers&.map { |n| { number: n } } }
        expected << "api -X POST repos/test/repo/actions/runs/#{id}/cancel" if related && status != "completed"
      end
    end
    runs << runs.first.merge(id: 999, head_sha: "head", status: "in_progress")

    [[runs, expected], [[], []]].each do |listed, wanted|
      File.write(calls, "")
      env = { "PATH" => dir, "HOME" => dir, "REPO" => "test/repo", "HEAD_REF" => branch,
              "HEAD_SHA" => "head", "PR_NUMBER" => "108", "CURRENT_RUN_ID" => "999",
              "RUNS" => JSON.generate(workflow_runs: listed) }
      output, status = Open3.capture2e(env, "/bin/bash", "-c", fake_gh + step, chdir: dir, unsetenv_others: true)
      actual = File.readlines(calls, chomp: true)
      abort "#{branch}: #{output}" unless status.success?
      next if actual.sort == wanted.sort

      abort "Wrong cancellations for #{branch} (#{listed.size} runs): missing #{wanted - actual}, " \
            "unexpected #{actual - wanted}, duplicates #{actual.tally.select { |_, n| n > 1 }}"
    end
  end
end
puts "Verified closed PR cancellation on ordinary and merge queue branches."
