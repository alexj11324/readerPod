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
# 8. Zero deprecated Node 20 GitHub Actions tags (checkout@v4, setup-node@v4, setup-python@v5, cache@v4, upload-artifact@v4, download-artifact@v4)
# 9. Modern Mergify Exclusive Mode guard (zero sunset pull_request_rules / delete_head_branch)
# 10. Zero silent PlanetScale branch/database creation in .github/workflows/** and scripts/**
#     unless explicitly annotated with `# planetscale-branch-approved:`
# 11. Closed-PR orphan-run cancellation workflow (`cancel-closed-pr-runs.yml`) integrity & safety guard
# 12. Single Simulator Build Rule (zero duplicate ReaderPodApp iOS Simulator xcodebuild compilation across PR workflows; downstream tests consume shared `.xctestproducts`)
# 13. No Monolithic Unsharded UITest Job Rule (`ios-ui-tests` must stay parallelized across >=2 matrix shards with explicit `-only-testing:` slices + fail-closed catch-all)
# 14. iOS PR Cache & Timeout Ceiling Guard (SPM + LLVM CAS caching enabled on build job; strict PR job timeout ceilings)
# 15. No Heavy Performance Benchmarks in PR Gate (`ReaderPodPerformanceUITests` never targeted in PR `ios-ci.yml` and kept skipped in `RuntimeAPI.xctestplan`)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${READERPOD_CI_GUARD_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
cd "$REPO_ROOT"

ruby -ryaml -rjson -e '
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

    # 7. Production deploy workflows must NEVER trigger on feature branches
    {
      ".github/workflows/backend-ci.yml" => "publish-backend",
      ".github/workflows/web-ci.yml" => "publish-web"
    }.each do |pub_path, pub_job|
      next unless path == pub_path && jobs.key?(pub_job)
      push_cfg = on_block.is_a?(Hash) ? on_block["push"] : nil
      unless push_cfg.is_a?(Hash) && push_cfg["branches"] == ["main"]
        errors << "#{path}: production publisher must use exactly on.push.branches: [main]"
      end
      steps = jobs.dig(pub_job, "steps") || []
      current = steps.find { |step| step["id"] == "current" } || {}
      unless current.dig("env", "GH_TOKEN") == %q(${{ github.token }}) &&
             current["run"].to_s.match?(%r{^[ \t]*git -c .*credential\.https://github\.com\.helper=!gh auth git-credential.* fetch .*origin refs/heads/main[ \t]*$})
        errors << "#{path}: the production freshness check must authenticate its private main fetch with the job token"
      end
    end

    # 8. Ban deprecated Node 20 GitHub Actions tags
    raw = File.read(path)
    deprecated = raw.scan(%r{uses:\s*(actions/(?:checkout|setup-node|upload-artifact|download-artifact|cache(?:/(?:restore|save))?)@v4|actions/setup-python@v5)\b}).flatten.uniq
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
    # 9. Modern Mergify Exclusive Mode guard (zero sunset pull_request_rules / delete_head_branch)
    if mergify_doc.is_a?(Hash)
      if mergify_doc.key?("pull_request_rules")
        errors << ".mergify.yml uses sunset `pull_request_rules`; use `merge_protections_settings.auto_merge_conditions` + `merge_protections` + `queue_rules` instead"
      end
      if mergify_raw.lines.reject { |l| l.lstrip.start_with?("#") }.join.include?("delete_head_branch")
        errors << ".mergify.yml uses retired `delete_head_branch` action; rely on GitHub repo `delete_branch_on_merge: true`"
      end
      mps = mergify_doc["merge_protections_settings"]
      unless mps.is_a?(Hash) && mps["auto_merge_conditions"] == ["base = main"]
        errors << ".mergify.yml must auto-queue all eligible main PRs without author or label restrictions"
      end
      unless mergify_doc["merge_protections"].is_a?(Array) && !mergify_doc["merge_protections"].empty?
        errors << ".mergify.yml must define at least one rule in `merge_protections`"
      else
        # Queue routes, comments and rule descriptions do not require a
        # successful check. Count active requirements covering all main PRs.
        enforced = mergify_doc["merge_protections"].flat_map do |rule|
          next [] unless rule.is_a?(Hash) && Array(rule["if"]).all? { |c| c.to_s.strip.match?(/\Abase\s*=\s*main\z/) }
          Array(rule["success_conditions"]).filter_map do |condition|
            condition.to_s.strip[/\Acheck-success\s*=\s*(.+)\z/, 1]
          end
        end
        (required_contexts - enforced).each do |ctx|
          errors << ".mergify.yml main merge protection is missing check-success = #{ctx}"
        end
      end
      unless mergify_doc["queue_rules"].is_a?(Array) && !mergify_doc["queue_rules"].empty?
        errors << ".mergify.yml must define at least one queue in `queue_rules`"
      else
        mergify_doc["queue_rules"].each do |rule|
          if rule.is_a?(Hash) && rule.key?("speculative_checks")
            errors << ".mergify.yml queue `#{rule["name"]}` uses retired speculative_checks. Set merge_queue.max_parallel_checks instead."
          end
        end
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
            errors << ".mergify.yml `default` queue must not gate `queue_conditions` on `label = ready-to-merge`"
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

  # 12-15. iOS PR CI Anti-Bloat, Single-Build & Sharding Guard
  job_run_text = lambda do |job_cfg|
    Array(job_cfg.is_a?(Hash) ? job_cfg["steps"] : nil).map { |s| s.is_a?(Hash) ? s["run"].to_s : "" }.join("\n")
  end

  # Detects jobs running a full Simulator xcodebuild compile (`build`, `build-for-testing`, `test`, `archive`)
  # while excluding read-only inspection invocations (`-showBuildSettings`, `-help`, `-version`) and `test-without-building`.
  has_full_sim_compile = lambda do |job_cfg|
    Array(job_cfg.is_a?(Hash) ? job_cfg["steps"] : nil).any? do |s|
      next false unless s.is_a?(Hash)
      raw_cmd = s["run"].to_s
      next false unless raw_cmd.include?("xcodebuild")
      joined = raw_cmd.lines.reject { |l| l.lstrip.start_with?("#") }.join.gsub(/\\\r?\n/, " ")
      joined.split(/(?:\r?\n|&&|\|\||;|\|)/).any? do |cmd|
        stripped = cmd.strip
        next false unless stripped.match?(/\A(?:(?:if|!)\s+)?(?:[A-Za-z_][A-Za-z0-9_]*=\S+\s+)*(?:\/usr\/bin\/)?xcodebuild\b/)
        next false if stripped.include?("-showBuildSettings") || stripped.include?("-help") || stripped.include?("-version") || stripped.include?("test-without-building")
        stripped.match?(/(?:\s|^)(?:build-for-testing|build|test|archive)(?:\s|$)/)
      end
    end
  end

  # 12. Single Simulator Build Rule across ALL pull_request workflows (Zero Duplicate Cold Compilation)
  pr_sim_compile_jobs = []
  parsed_workflows.each do |wf_path, doc|
    next unless doc.is_a?(Hash)
    on_block = doc.key?("on") ? doc["on"] : doc[true]
    triggers_on_pr = case on_block
                     when String then on_block == "pull_request"
                     when Array then on_block.map(&:to_s).include?("pull_request")
                     when Hash then on_block.key?("pull_request")
                     else false
                     end
    next unless triggers_on_pr
    (doc["jobs"] || {}).each do |jid, jcfg|
      next unless jcfg.is_a?(Hash)
      pr_sim_compile_jobs << "#{wf_path}:#{jid}" if has_full_sim_compile.call(jcfg)
    end
  end
  if pr_sim_compile_jobs.length != 1
    errors << "Single Simulator Build Rule violated across PR workflows — expected exactly 1 job performing a full iOS Simulator xcodebuild compile, found #{pr_sim_compile_jobs.length} (#{pr_sim_compile_jobs.join(", ")})"
  end

  ios_ci_path = ".github/workflows/ios-ci.yml"
  ios_shards_verified = 0
  if parsed_workflows.key?(ios_ci_path)
    ios_doc = parsed_workflows[ios_ci_path]
    ios_jobs = ios_doc["jobs"] || {}
    ios_compile_jobs = ios_jobs.select { |_, jcfg| has_full_sim_compile.call(jcfg) }.keys
    build_job_id = ios_compile_jobs.first

    if build_job_id
      build_job = ios_jobs[build_job_id]
      build_run = job_run_text.call(build_job)
      build_uses = Array(build_job["steps"]).map { |s| s.is_a?(Hash) ? s["uses"].to_s : "" }

      unless build_run.include?("build-for-testing") && build_run.include?("-testProductsPath")
        errors << "#{ios_ci_path}: single build job `#{build_job_id}` must build shared `.xctestproducts` via `xcodebuild build-for-testing -testProductsPath ...`"
      end
      unless build_uses.any? { |u| u.start_with?("actions/upload-artifact@") }
        errors << "#{ios_ci_path}: single build job `#{build_job_id}` must upload the shared `.xctestproducts` artifact"
      end

      # 14a. Cache Guard on single build job (SPM + Xcode LLVM CAS)
      unless build_uses.any? { |u| u.start_with?("actions/cache") }
        errors << "#{ios_ci_path}: build job `#{build_job_id}` must keep SPM/build caching enabled via `actions/cache`"
      end
      unless build_run.include?("COMPILATION_CACHE_ENABLE_CACHING=YES") && build_run.include?("COMPILATION_CACHE_CAS_PATH=")
        errors << "#{ios_ci_path}: build job `#{build_job_id}` must keep Xcode LLVM CAS caching enabled (`COMPILATION_CACHE_ENABLE_CACHING=YES` + `COMPILATION_CACHE_CAS_PATH=...`)"
      end
    end

    # 12b. Dedicated fast-fail App Unit Tests job must consume shared .xctestproducts via test-without-building
    unit_job = ios_jobs["ios-app-unit-tests"]
    if unit_job.is_a?(Hash)
      unit_run = job_run_text.call(unit_job)
      unit_uses = Array(unit_job["steps"]).map { |s| s.is_a?(Hash) ? s["uses"].to_s : "" }
      unit_needs = Array(unit_job["needs"]).map(&:to_s)

      if has_full_sim_compile.call(unit_job)
        errors << "#{ios_ci_path}: job `ios-app-unit-tests` must NOT recompile the app/SPM graph (must reuse shared `.xctestproducts` via `test-without-building`)"
      end
      unless unit_run.include?("test-without-building") && unit_run.include?("-testProductsPath")
        errors << "#{ios_ci_path}: job `ios-app-unit-tests` must execute `xcodebuild test-without-building -testProductsPath ...` against the shared build artifact"
      end
      unless unit_uses.any? { |u| u.start_with?("actions/download-artifact@") }
        errors << "#{ios_ci_path}: job `ios-app-unit-tests` must download the shared `.xctestproducts` artifact via `actions/download-artifact`"
      end
      if build_job_id && !unit_needs.include?(build_job_id)
        errors << "#{ios_ci_path}: job `ios-app-unit-tests` must depend on `#{build_job_id}` to consume its shared build product"
      end
      unless unit_run.include?("-only-testing:ReaderPodAppTests")
        errors << "#{ios_ci_path}: job `ios-app-unit-tests` must run `-only-testing:ReaderPodAppTests`"
      end
      if unit_run.include?("ReaderPodUITests")
        errors << "#{ios_ci_path}: fast-fail job `ios-app-unit-tests` must NOT bundle slow `ReaderPodUITests`"
      end
      if unit_run.include?("-retry-tests-on-failure")
        errors << "#{ios_ci_path}: fast-fail job `ios-app-unit-tests` must NEVER enable `-retry-tests-on-failure`"
      end
    else
      errors << "#{ios_ci_path}: missing required fast-fail `ios-app-unit-tests` job"
    end

    # 12c & 13. Downstream UI test job must consume shared .xctestproducts via test-without-building and remain sharded
    ui_job = ios_jobs["ios-ui-tests"]
    if ui_job.is_a?(Hash)
      ui_run = job_run_text.call(ui_job)
      ui_uses = Array(ui_job["steps"]).map { |s| s.is_a?(Hash) ? s["uses"].to_s : "" }
      ui_needs = Array(ui_job["needs"]).map(&:to_s)

      if has_full_sim_compile.call(ui_job)
        errors << "#{ios_ci_path}: job `ios-ui-tests` must NOT recompile the app/SPM graph (must reuse shared `.xctestproducts` via `test-without-building`)"
      end
      unless ui_run.include?("test-without-building") && ui_run.include?("-testProductsPath")
        errors << "#{ios_ci_path}: job `ios-ui-tests` must execute `xcodebuild test-without-building -testProductsPath ...` against the shared build artifact"
      end
      unless ui_uses.any? { |u| u.start_with?("actions/download-artifact@") }
        errors << "#{ios_ci_path}: job `ios-ui-tests` must download the shared `.xctestproducts` artifact via `actions/download-artifact`"
      end
      if build_job_id && !ui_needs.include?(build_job_id)
        errors << "#{ios_ci_path}: job `ios-ui-tests` must depend on `#{build_job_id}` to consume its shared build product"
      end
      if ui_run.include?("-only-testing:ReaderPodAppTests")
        errors << "#{ios_ci_path}: job `ios-ui-tests` must NOT duplicate `-only-testing:ReaderPodAppTests` (owned exclusively by fast-fail `ios-app-unit-tests`)"
      end

      # 13. No Monolithic Unsharded UITest Job Rule
      matrix_cfg = ui_job.dig("strategy", "matrix")
      ios_shards_verified = if matrix_cfg.is_a?(Hash)
                              if matrix_cfg["include"].is_a?(Array)
                                matrix_cfg["include"].length
                              else
                                matrix_cfg.values.select { |v| v.is_a?(Array) }.map(&:length).max.to_i
                              end
                            else
                              0
                            end
      if ios_shards_verified < 2
        errors << "#{ios_ci_path}: No Monolithic Unsharded UITest Job Rule violated — `ios-ui-tests` must parallelize ReaderPodUITests across >= 2 matrix shards (found #{ios_shards_verified})"
      end
      unless ui_run.match?(%r{-only-testing:ReaderPodUITests/[A-Za-z0-9_]+})
        errors << "#{ios_ci_path}: `ios-ui-tests` must define explicit `-only-testing:ReaderPodUITests/<TestClass>` shard slices"
      end
      unless ui_run.include?("-skip-testing:ReaderPodAppTests") && ui_run.match?(%r{-skip-testing:ReaderPodUITests/[A-Za-z0-9_]+})
        errors << "#{ios_ci_path}: `ios-ui-tests` must include a fail-closed catch-all shard (`-skip-testing:ReaderPodAppTests` + `-skip-testing:ReaderPodUITests/<Class>`) so newly added UI test classes cannot be silently skipped"
      end
    else
      errors << "#{ios_ci_path}: missing required `ios-ui-tests` job"
    end

    # 14b. Tight PR iOS Job Timeout Ceilings (anti-bloat guard)
    ios_timeout_ceilings = {
      "changes" => 5,
      "architecture-guard" => 10,
      "swift-package-tests" => 15,
      "ios-app-build" => 25,
      "ios-app-unit-tests" => 10,
      "ios-ui-tests" => 25,
      "ios-ci-gate" => 5
    }
    ios_timeout_ceilings.each do |jid, max_min|
      next unless ios_jobs[jid].is_a?(Hash)
      actual_t = ios_jobs[jid]["timeout-minutes"]
      if !actual_t.is_a?(Integer) || actual_t > max_min
        errors << "#{ios_ci_path}: job `#{jid}` timeout-minutes (#{actual_t.inspect}) exceeds PR CI anti-bloat ceiling of #{max_min}m"
      end
    end

    # 15. No Heavy Performance Benchmarks in PR Gate
    ios_raw = File.read(ios_ci_path)
    if ios_raw.match?(%r{-only-testing:ReaderPodUITests/ReaderPodPerformanceUITests\b})
      errors << "#{ios_ci_path}: PR gate must NEVER target heavy Simulator `ReaderPodPerformanceUITests` (belongs exclusively in ReleasePerformance.xctestplan)"
    end
    runtime_plan_path = "ios/TestPlans/RuntimeAPI.xctestplan"
    if File.exist?(runtime_plan_path)
      plan_doc = JSON.parse(File.read(runtime_plan_path))
      ui_target = Array(plan_doc["testTargets"]).find { |t| t.is_a?(Hash) && t.dig("target", "name") == "ReaderPodUITests" }
      skipped = Array(ui_target.is_a?(Hash) ? ui_target["skippedTests"] : nil)
      unless skipped.include?("ReaderPodPerformanceUITests")
        errors << "#{runtime_plan_path}: ReaderPodUITests must keep `ReaderPodPerformanceUITests` in `skippedTests` so heavy Simulator benchmarks cannot creep into PR blocking shards"
      end
    else
      errors << "Missing #{runtime_plan_path} required to verify PR exclusion of ReaderPodPerformanceUITests"
    end
  end

  # Required baseline enterprise config files
  %w[.mergify.yml .github/dependabot.yml .github/CODEOWNERS .github/workflows/security-ci.yml .github/workflows/cancel-closed-pr-runs.yml].each do |req|
    errors << "Missing required enterprise CI file: #{req}" unless File.exist?(req)
  end

  if errors.empty?
    puts "PASS: Enterprise CI & Ruleset Governance Guard verified (#{workflow_files.length} workflows, #{required_contexts.length} required gates, single PR iOS Simulator build + LLVM CAS + fast-fail App Unit Tests + #{ios_shards_verified}-shard RuntimeAPI UITests + timeout ceilings + zero PR perf benchmarks, #{scanned_ci_scripts.length} CI/script files scanned for PlanetScale branch-leak guard, 0 violations)."
  else
    warn "FAIL: Enterprise CI & Ruleset Governance Guard found #{errors.length} violation(s):"
    errors.each { |e| warn "  - #{e}" }
    exit 1
  end
'
