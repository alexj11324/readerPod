#!/usr/bin/env bash
set -euo pipefail

# Enterprise CI/CD & GitHub Ruleset Governance Guard (Permanent Anti-Regression Gate)
# Enforces:
# 1. Valid YAML across all .github/workflows/*.yml, .github/dependabot.yml, and .mergify.yml
# 2. Explicit top-level `permissions:` (least privilege) on every workflow
# 3. Explicit `timeout-minutes:` on every job in every workflow
# 4. PR `concurrency:` with `cancel-in-progress` on all PR-blocking workflows
# 5. Zero top-level `on.pull_request.paths` or `paths-ignore` on workflows owning Required Status Checks
# 6. Exact 1:1 parity of the 4 Ruleset #29108623 Required Status Checks across workflows and .mergify.yml
# 7. Zero non-main feature branches under production deploy workflow `on.push.branches`
# 8. Zero deprecated Node 20 GitHub Actions tags (checkout@v4, setup-node@v4, setup-python@v5, cache@v4, upload-artifact@v4)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "$REPO_ROOT"

ruby -ryaml -e '
  errors = []

  workflow_files = Dir.glob(".github/workflows/*.yml").sort
  errors << "No workflow files found under .github/workflows/" if workflow_files.empty?

  # 1. Parse all YAML config files
  extra_yaml = %w[.github/dependabot.yml .mergify.yml].select { |f| File.exist?(f) }
  parsed_workflows = {}
  (workflow_files + extra_yaml).each do |path|
    begin
      data = YAML.safe_load(File.read(path), aliases: true)
      errors << "#{path}: YAML root must be a mapping" unless data.is_a?(Hash)
      parsed_workflows[path] = data if path.start_with?(".github/workflows/")
    rescue StandardError => e
      errors << "#{path}: invalid YAML (#{e.message})"
    end
  end

  required_contexts = [
    "Verify Spec Kit integrity, hygiene & SDD traceability",
    "SwiftLint Strict Gate (macOS)",
    "Backend CI Gate",
    "iOS Core & Build Gate"
  ]
  required_pr_workflows = %w[
    .github/workflows/sdd-governance-check.yml
    .github/workflows/ios-ci.yml
    .github/workflows/backend-ci.yml
  ]

  discovered_job_names = []

  parsed_workflows.each do |path, doc|
    next unless doc.is_a?(Hash)

    # Note: YAML 1.1 loads bare `on:` key as boolean true
    on_block = doc.key?("on") ? doc["on"] : doc[true]

    # 2. Explicit top-level permissions
    unless doc["permissions"].is_a?(Hash) && !doc["permissions"].empty?
      errors << "#{path}: missing explicit top-level `permissions:` (least privilege required)"
    end

    # 3. Explicit timeout-minutes on every job
    jobs = doc["jobs"] || {}
    jobs.each do |job_id, job|
      next unless job.is_a?(Hash)
      discovered_job_names << job["name"].to_s if job["name"]
      unless job["timeout-minutes"].is_a?(Integer) && job["timeout-minutes"] > 0
        errors << "#{path}: job `#{job_id}` missing positive integer `timeout-minutes`"
      end
    end

    # 4 & 5. Rules for Required-Check PR workflows
    if required_pr_workflows.include?(path)
      conc = doc["concurrency"]
      unless conc.is_a?(Hash) && conc["group"] && !conc["cancel-in-progress"].nil?
        errors << "#{path}: PR workflow must define `concurrency.group` and `concurrency.cancel-in-progress`"
      end

      if on_block.is_a?(Hash)
        pr_cfg = on_block["pull_request"]
        if pr_cfg.is_a?(Hash) && (pr_cfg.key?("paths") || pr_cfg.key?("paths-ignore"))
          errors << "#{path}: FORBIDDEN top-level `on.pull_request.paths` or `paths-ignore` on workflow owning Required Status Checks (causes GitHub Pending deadlock; use Always-Reporting Path-Filter Gate instead)"
        end
      end
    end

    # 7. Production deploy workflow must NEVER trigger on feature branches
    if path == ".github/workflows/deploy-cloudflare.yml" && on_block.is_a?(Hash)
      push_cfg = on_block["push"]
      if push_cfg.is_a?(Hash) && push_cfg["branches"].is_a?(Array)
        non_main = push_cfg["branches"].reject { |b| b == "main" }
        unless non_main.empty?
          errors << "#{path}: production deploy workflow lists non-main push branches: #{non_main.join(", ")}"
        end
      end
    end

    # 8. Ban deprecated Node 20 GitHub Actions tags
    raw = File.read(path)
    deprecated = raw.scan(%r{uses:\s*(actions/(?:checkout|setup-node|upload-artifact|cache)@v4|actions/setup-python@v5)\b}).flatten.uniq
    unless deprecated.empty?
      errors << "#{path}: deprecated Node 20 action tag(s) detected: #{deprecated.join(", ")}"
    end
  end

  # 6. Required Status Checks parity across workflows and .mergify.yml
  required_contexts.each do |ctx|
    unless discovered_job_names.include?(ctx)
      errors << "Missing Required Status Check job name in workflows: `#{ctx}`"
    end
  end

  if File.exist?(".mergify.yml")
    mergify_raw = File.read(".mergify.yml")
    mergify_doc = YAML.safe_load(mergify_raw, aliases: true)
    required_contexts.each do |ctx|
      unless mergify_raw.include?("check-success = #{ctx}")
        errors << ".mergify.yml missing required check-success condition: `#{ctx}`"
      end
    end

    # 9. Modern Mergify Exclusive Mode guard (zero sunset pull_request_rules / delete_head_branch)
    if mergify_doc.is_a?(Hash)
      if mergify_doc.key?("pull_request_rules")
        errors << ".mergify.yml uses sunset `pull_request_rules`; use `merge_protections_settings.auto_merge_conditions` + `merge_protections` + `queue_rules` instead"
      end
      if mergify_raw.lines.reject { |l| l.lstrip.start_with?("#") }.join.include?("delete_head_branch")
        errors << ".mergify.yml uses retired `delete_head_branch` action; rely on GitHub repo `delete_branch_on_merge: true`"
      end
      mps = mergify_doc["merge_protections_settings"]
      unless mps.is_a?(Hash) && mps.key?("auto_merge_conditions")
        errors << ".mergify.yml must define `merge_protections_settings.auto_merge_conditions`"
      end
      unless mergify_doc["merge_protections"].is_a?(Array) && !mergify_doc["merge_protections"].empty?
        errors << ".mergify.yml must define at least one rule in `merge_protections`"
      end
      unless mergify_doc["queue_rules"].is_a?(Array) && !mergify_doc["queue_rules"].empty?
        errors << ".mergify.yml must define at least one queue in `queue_rules`"
      else
        default_q = mergify_doc["queue_rules"].find { |q| q.is_a?(Hash) && q["name"] == "default" }
        if default_q
          bs = default_q["batch_size"]
          unless bs.is_a?(Hash) && bs["min"].is_a?(Integer) && bs["max"].is_a?(Integer) && bs["min"] >= 1 && bs["max"] >= 4 && bs["max"] > bs["min"]
            errors << ".mergify.yml `default` queue must use dynamic `batch_size: { min: >=1, max: >=4 }` (not a static integer)"
          end
          if default_q.key?("merge_conditions") && !default_q["merge_conditions"].nil? && !default_q["merge_conditions"].empty?
            errors << ".mergify.yml `default` queue must omit `merge_conditions` (single-step CI) so Mergify Direct Merge stays enabled"
          end
        end
      end
      mq = mergify_doc["merge_queue"]
      unless mq.is_a?(Hash) && mq["max_parallel_checks"].is_a?(Integer) && mq["max_parallel_checks"] >= 2
        errors << ".mergify.yml must configure `merge_queue.max_parallel_checks >= 2` for parallel speculative checks"
      end
      scopes = mergify_doc["scopes"]
      unless scopes.is_a?(Hash) && scopes.dig("source", "files").is_a?(Hash) && !scopes.dig("source", "files").empty?
        errors << ".mergify.yml must define file-pattern `scopes.source.files` for parallel scope batching and Direct Merge"
      end
    end
  end

  # Required baseline enterprise config files
  %w[.github/dependabot.yml .github/CODEOWNERS .github/workflows/security-ci.yml].each do |req|
    errors << "Missing required enterprise CI file: #{req}" unless File.exist?(req)
  end

  if errors.empty?
    puts "PASS: Enterprise CI & Ruleset Governance Guard verified (#{workflow_files.length} workflows, #{required_contexts.length} required gates, 0 violations)."
  else
    warn "FAIL: Enterprise CI & Ruleset Governance Guard found #{errors.length} violation(s):"
    errors.each { |e| warn "  - #{e}" }
    exit 1
  end
'
