# Exercise the actual CI guard against copies of the current merge policy.
require "fileutils"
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
