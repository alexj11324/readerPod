#!/usr/bin/env bash
set -euo pipefail

# Enterprise CI/CD & GitHub Ruleset Governance Guard (Permanent Anti-Regression Gate)
# Enforces:
# 1. Valid YAML across all .github/workflows/*.yml, .github/dependabot.yml, and .mergify.yml
# 2. Explicit top-level `permissions:` (least privilege) on every workflow
# 3. Explicit timeout on runner jobs, including the real jobs behind local workflow calls
# 4. PR `concurrency:` with `cancel-in-progress` on all PR-blocking workflows
# 5. Zero top-level `on.pull_request.paths` or `paths-ignore` on workflows owning Required Status Checks
# 6. Exact 1:1 parity of the 4 Ruleset #29108623 Required Status Checks across workflows and .mergify.yml
# 7. Zero non-main feature branches under production deploy workflow `on.push.branches`
# 8. Zero deprecated Node 20 GitHub Actions tags (checkout@v4, setup-node@v4, setup-python@v5, cache@v4, upload-artifact@v4)
# 9. Modern Mergify Exclusive Mode guard (zero sunset pull_request_rules / delete_head_branch)
# 10. Zero silent PlanetScale branch/database creation in .github/workflows/** and scripts/**
#     unless explicitly annotated with `# planetscale-branch-approved:`
# 11. Closed-PR orphan-run cancellation workflow (`cancel-closed-pr-runs.yml`) integrity & safety guard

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

    # 3. GitHub disallows timeout-minutes on jobs.<id>.uses. The local
    # reusable workflow must put the same bound on its actual runner jobs.
    jobs = doc["jobs"] || {}
    jobs.each do |job_id, job|
      next unless job.is_a?(Hash)
      discovered_job_names << job["name"].to_s if job["name"]
      if job.key?("uses")
        ref = job["uses"]
        local_ref = ref.is_a?(String) && ref.match?(%r{\A\./\.github/workflows/[a-zA-Z0-9_-]+\.yml\z})
        target = local_ref ? ref.delete_prefix("./") : nil
        callee = target && !File.symlink?(target) ? parsed_workflows[target] : nil
        trigger = callee.is_a?(Hash) ? (callee["on"] || callee[true]) : nil
        runners = callee.is_a?(Hash) ? callee["jobs"] : nil
        unless !job.key?("timeout-minutes") && !job.key?("runs-on") && !job.key?("steps") &&
               trigger.is_a?(Hash) && trigger.key?("workflow_call") &&
               runners.is_a?(Hash) && !runners.empty? && runners.values.all? { |step_job|
                 step_job.is_a?(Hash) && !step_job.key?("uses") && step_job["runs-on"] &&
                   step_job["timeout-minutes"].is_a?(Integer) && step_job["timeout-minutes"] > 0
               }
          errors << "#{path}: job `#{job_id}` must call a local reusable workflow with bounded runner jobs"
        end
      elsif !job["timeout-minutes"].is_a?(Integer) || job["timeout-minutes"] <= 0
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
      else
        unless mps["auto_merge_conditions"].to_s.include?("author = devin-ai-integration[bot]")
          errors << ".mergify.yml `merge_protections_settings.auto_merge_conditions` must include `author = devin-ai-integration[bot]`"
        end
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
          default_conds = Array(default_q["queue_conditions"]).map(&:to_s)
          if default_conds.any? { |c| c.strip == "label = ready-to-merge" }
            errors << ".mergify.yml `default` queue must not gate `queue_conditions` on `label = ready-to-merge` (keep label gating in `auto_merge_conditions` so `@Mergifyio queue` works directly)"
          end
        end
      end
      cmd_queue_yaml = mergify_doc.dig("commands_restrictions", "queue").to_s
      unless cmd_queue_yaml.include?("sender = devin-ai-integration[bot]") && cmd_queue_yaml.include?("sender-permission >= write")
        errors << ".mergify.yml `commands_restrictions.queue` must allow both `sender-permission >= write` and `sender = devin-ai-integration[bot]`"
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

  # 10. Zero silent PlanetScale branch/database creation in .github/workflows/** and scripts/**
  # PlanetScale for Postgres bills each branch as its own dedicated compute cluster.
  # Never allow silent CI or agent scripts to invoke `pscale branch create` or `pscale database/db create`.
  pscale_create_re = /\bpscale\b(?:\s+--?[A-Za-z0-9_-]+(?:=\S+|\s+\S+)?)*\s+(?:branch|database|db)\s+create\b/
  pscale_approval_re = /#\s*planetscale-branch-approved:/
  scanned_ci_scripts = (Dir.glob(".github/workflows/**/*") + Dir.glob("scripts/**/*"))
    .select { |p| File.file?(p) }
    .reject { |p| p == "scripts/ci-governance-guard.sh" }
    .uniq
    .sort

  scanned_ci_scripts.each do |path|
    raw_bytes = File.binread(path)
    next if raw_bytes.include?("\x00")

    lines = raw_bytes.force_encoding(Encoding::UTF_8).scrub.lines
    prev_nonempty = ""
    buf = ""
    buf_start_line = nil
    buf_prev_nonempty = ""

    lines.each_with_index do |line, idx|
      lineno = idx + 1
      stripped = line.strip

      if buf.empty?
        next if stripped.empty?

        if stripped.start_with?("#", "//")
          prev_nonempty = stripped
          next
        end

        buf_start_line = lineno
        buf_prev_nonempty = prev_nonempty
      end

      if stripped.end_with?("\\") && !stripped.start_with?("#", "//")
        buf << stripped.chomp("\\") << " "
        next
      end

      logical_line = buf.empty? ? line : "#{buf}#{stripped}"
      check_lineno = buf_start_line || lineno
      check_prev = buf.empty? ? prev_nonempty : buf_prev_nonempty

      if logical_line.match?(pscale_create_re)
        approved_inline = logical_line.match?(pscale_approval_re)
        approved_prev = check_prev.start_with?("#", "//") && check_prev.match?(pscale_approval_re)
        unless approved_inline || approved_prev
          errors << "#{path}:#{check_lineno}: forbidden unapproved PlanetScale branch/database creation (`#{logical_line.strip}`). Each PlanetScale Postgres branch bills as an independent compute cluster; rehearse migrations via `scripts/rehearse-migrations-local-pg.sh` or annotate with `# planetscale-branch-approved: <Change-ID & reason>`."
        end
      end

      prev_nonempty = stripped unless stripped.empty?
      buf = ""
      buf_start_line = nil
      buf_prev_nonempty = ""
    end

    unless buf.empty?
      if buf.match?(pscale_create_re)
        approved_inline = buf.match?(pscale_approval_re)
        approved_prev = buf_prev_nonempty.start_with?("#", "//") && buf_prev_nonempty.match?(pscale_approval_re)
        unless approved_inline || approved_prev
          errors << "#{path}:#{buf_start_line}: forbidden unapproved PlanetScale branch/database creation (`#{buf.strip}`). Each PlanetScale Postgres branch bills as an independent compute cluster; rehearse migrations via `scripts/rehearse-migrations-local-pg.sh` or annotate with `# planetscale-branch-approved: <Change-ID & reason>`."
        end
      end
    end
  end

  # 11. Closed-PR orphan-run cancellation workflow integrity & safety guard
  cancel_wf_path = ".github/workflows/cancel-closed-pr-runs.yml"
  if parsed_workflows.key?(cancel_wf_path)
    cancel_doc = parsed_workflows[cancel_wf_path]
    cancel_raw = File.read(cancel_wf_path)
    cancel_on = cancel_doc.key?("on") ? cancel_doc["on"] : cancel_doc[true]
    pr_types = Array(cancel_on.is_a?(Hash) ? cancel_on.dig("pull_request", "types") : nil).map(&:to_s)
    unless pr_types.include?("closed")
      errors << "#{cancel_wf_path}: must trigger on `pull_request.types: [closed]`"
    end
    if cancel_doc.dig("permissions", "actions")
      errors << "#{cancel_wf_path}: keep top-level `permissions:` read-only (`contents: read`) and scope `actions: write` to the cancellation job only"
    end
    unless cancel_raw.include?("-f event=\"pull_request\"") && cancel_raw.match?(/head\.ref\s*!=\s*\x27main\x27/)
      errors << "#{cancel_wf_path}: must scope cancellation strictly to `event=\"pull_request\"` and exclude `main`"
    end
    cancel_steps_text = Array(cancel_doc.dig("jobs", "cancel-orphaned-runs", "steps")).map { |s| s["run"].to_s }.join("\n")
    if cancel_steps_text.include?("${{")
      errors << "#{cancel_wf_path}: never interpolate `${{ ... }}` expressions directly inside `run:` shell scripts (pass via `env:` instead)"
    end
  end

  # Required baseline enterprise config files
  %w[.github/dependabot.yml .github/CODEOWNERS .github/workflows/security-ci.yml .github/workflows/cancel-closed-pr-runs.yml].each do |req|
    errors << "Missing required enterprise CI file: #{req}" unless File.exist?(req)
  end

  if errors.empty?
    puts "PASS: Enterprise CI & Ruleset Governance Guard verified (#{workflow_files.length} workflows, #{required_contexts.length} required gates, #{scanned_ci_scripts.length} CI/script files scanned for PlanetScale branch-leak guard, 0 violations)."
  else
    warn "FAIL: Enterprise CI & Ruleset Governance Guard found #{errors.length} violation(s):"
    errors.each { |e| warn "  - #{e}" }
    exit 1
  end
'
