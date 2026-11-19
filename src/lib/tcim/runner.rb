# frozen_string_literal: true

require 'fileutils'

module TCIM
  # Runs corpora through the real engine on workspace copies: one fresh clone and one probe process per
  # case (the engine's reset keeps conversation history), up to four at a time, sandboxed.
  module Runner
    FAILURES_EXIT = 11 # probe's exit status when a case fails; the run itself still succeeded
    PREFIX_FAILURE_EXIT = 9

    module_function

    # The gate corpora `regress` compares and their compare mode, from the JSON file TCIM_GATES names:
    # {"corpus": "strict" | "nonfirst"}. Without it there are no gates.
    def gates
      path = ENV.fetch('TCIM_GATES', '')
      return {} if path.empty?

      JSON.parse(File.read(path)).to_h do |corpus, mode|
        raise Error, "gate #{corpus}: mode must be strict or nonfirst" unless %w[strict nonfirst].include?(mode)

        [corpus, mode.to_sym]
      end
    end

    def outputs(output) = %w[.jsonl .workers .summary.json].map { |suffix| output + suffix }

    # Runs CORPUS on clones of the root SOURCE into OUTPUT.jsonl and OUTPUT.summary.json, both inside the
    # workspace TASK. SKIP_PREFIX_FAILURES (discovery corpora only) records cases whose prefix the engine
    # cannot commit as skipped. REPLACE removes an earlier run's outputs first. The per-worker clones in
    # OUTPUT.workers (copies of the user's data) are removed when the run ends. Returns the summary.
    def run(source, corpus, output, jobs: 4, skip_prefix_failures: false, replace: false, task: Workspace.root, build: Native.dir)
      source = Workspace.inside(task, source, 'isolated source')
      output = Workspace.inside(task, output, 'isolated output')
      raise Error, "isolated source #{source} is not a directory" unless File.directory?(source)
      raise Error, 'jobs must be 1..4' unless (1..4).cover?(jobs)

      FileUtils.rm_rf(outputs(output)) if replace
      raise Error, 'output already exists' if File.exist?("#{output}.jsonl") || File.exist?("#{output}.workers")

      cases = JSON.parse(File.read(corpus))
      # An empty or malformed corpus would pass every gate vacuously.
      raise Error, "#{corpus} is not a non-empty list of cases" unless cases.is_a?(Array) && !cases.empty? && cases.all?(Hash)

      probe = Native.sandboxed('probe', dir: build)
      File.umask(0o077)
      FileUtils.mkdir_p("#{output}.workers", mode: 0o700)
      queue = Queue.new
      cases.each_with_index { |entry, index| queue << [index, entry] }
      results = Array.new(cases.length)
      errors = Queue.new
      threads = Array.new(jobs) do |worker|
        Thread.new do
          working = "#{output}.workers/worker-#{worker}"
          input = "#{output}.workers/case-#{worker}.json"
          loop do
            index, entry = begin
              queue.pop(true)
            rescue ThreadError
              break
            end
            FileUtils.rm_rf(working)
            TCIM.clone(source, working)
            File.write(input, JSON.generate([entry]))
            stdout, stderr, status = Open3.capture3({ 'TCIM_TASK' => task }, *probe, working, input)
            if status.exitstatus == PREFIX_FAILURE_EXIT && skip_prefix_failures
              results[index] = entry.merge('caseIndex' => index, 'isolated' => true, 'skipped' => true, 'pass' => true)
              next
            end
            raise Error, "case #{index} engine failure #{status.exitstatus}: #{stderr}" unless [0, FAILURES_EXIT].include?(status.exitstatus)

            rows = stdout.lines.map { |line| JSON.parse(line) }
            raise Error, "case #{index} invalid receipt" unless rows.size == 1 && stderr.include?('native_matches=yes')

            results[index] = rows.first.merge('caseIndex' => index, 'isolated' => true)
          end
        rescue StandardError => e
          errors << e.message
        end
      end
      threads.each(&:join)
      raise Error, Array.new(errors.size) { errors.pop }.join("\n") unless errors.empty?
      raise Error, 'incomplete results' if results.any?(&:nil?)

      File.write("#{output}.jsonl", results.map { |row| "#{JSON.generate(row)}\n" }.join)
      failures = results.reject { |row| row.fetch('pass') }
      summary = { cases: results.size, failures: failures.size, skipped: results.count { |row| row['skipped'] }, isolated: true,
                  by_input: failures.group_by { |row| row.fetch('input') }.transform_values(&:size) }
      File.write("#{output}.summary.json", JSON.pretty_generate(summary))
      summary
    ensure
      FileUtils.rm_rf("#{output}.workers") if threads
    end

    # Clones the workspace root BASE to NEW (replacing it) and applies one repair plan with `repair MODE`;
    # the repaired model's dump goes to runs/NEW-dump. Returns repair's token report.
    def variant(base, new, mode, plan)
      task = Workspace.root
      base = Workspace.entry(task, base, 'base')
      target = Workspace.entry(task, new, 'variant')
      dump = Workspace.entry(task, "runs/#{new}-dump", 'dump')
      plan = Workspace.entry(task, plan, 'plan')
      raise Error, "base #{base} is not a directory" unless File.directory?(base)
      raise Error, 'the variant must not contain its base' if "#{base}/".start_with?("#{target}/")

      FileUtils.rm_rf([target, dump])
      TCIM.clone(base, target)
      JSON.parse(TCIM.capture({ 'TCIM_TASK' => task }, *Native.sandboxed('repair'), target, mode, plan, dump))
    end

    # Leader counts for each discovery corpus, then every gate compared between the workspace roots BASE
    # and VARIANT; runs go to runs/<root>-<corpus>. Reports regressions; does not fail on them.
    def regress(base, variant, discovery = [])
      task = Workspace.root
      gate_modes = gates
      missing = (discovery + gate_modes.keys).reject { |corpus| File.file?("#{task}/#{corpus}.json") }
      raise Error, "corpora missing from the workspace: #{missing.join(', ')}" unless missing.empty?

      run_one = lambda do |root, corpus, skip|
        output = "#{task}/runs/#{root}-#{corpus}"
        run("#{task}/#{root}", "#{task}/#{corpus}.json", output, skip_prefix_failures: skip, replace: true, task: task)
        "#{output}.jsonl"
      end
      leaders = discovery.to_h do |corpus|
        [corpus, [base, variant].to_h { |root| [root, Runs.summary(run_one.call(root, corpus, true))[:leaders]] }]
      end
      results = gate_modes.to_h do |corpus, mode|
        report, ok = Runs.compare(run_one.call(base, corpus, false), run_one.call(variant, corpus, false), allow_nonfirst: mode == :nonfirst)
        [corpus, report.merge(mode: mode, ok: ok)]
      end
      { discovery_leaders: leaders, gates: results, regressed: results.reject { |_, r| r[:ok] }.keys }
    end
  end
end
