# frozen_string_literal: true

require 'fileutils'

module TCIM
  # Installs a repair into the user's live data. Every deploy records the input source and switches to
  # ABC, stops TCIM, takes a fresh backup, stages and audits the change on copies of that backup, gates it
  # with engine runs, stops TCIM again and confirms the live data still equals the backup, installs,
  # verifies, and on any failure (an Error, an interrupt or a signal) undoes only a write it can prove is
  # its own. The input source active at the start is restored in every case. The deployment folder keeps
  # the backup, every staged copy, audit, run and comparison, and the receipt.
  #
  # Subclasses supply #stage (everything up to the gates) and #install; FAULTS ({point => callable}) lets
  # tests interrupt or alter the flow at the named points: :repaired (model plans applied, before their
  # audit), :staged (before the gates), :quiesced (before
  # the live check), :written (dictionary written), :moved (live model moved aside), :copied (tested model
  # copied in).
  class Deploy
    ABC = 'com.apple.keylayout.ABC'

    # The input method as a deploy touches it: the input-source selector, TCIM's processes and lsof.
    class InputMethod
      PROCESSES = %w[TCIM TCIM_Extension].freeze

      def initialize(selector) = @selector = selector

      # [source ID, the selector's whole reply], e.g. ["com.apple.keylayout.ABC", "current source=… mode=…"].
      def current_source
        reply = TCIM.capture(@selector, '--current').strip
        source = reply[/\Acurrent source=(\S+)/, 1]
        raise Error, "unexpected input-source reply: #{reply}" unless source

        [source, reply]
      end

      def select(source) = TCIM.capture(@selector, source)

      # Stops the user's TCIM processes (TERM, then KILL); true once none of PATHS is open.
      def stop(*paths)
        %w[TERM KILL].each do |signal|
          PROCESSES.each do |name|
            pids, = Open3.capture2('pgrep', '-x', '-u', Process.uid.to_s, name)
            pids.split.each do |pid|
              Process.kill(signal, Integer(pid))
            rescue Errno::ESRCH
              nil
            end
          end
          sleep 1
        end
        paths.none? { |path| open?(path) }
      end

      # Whether any process holds PATH (for a directory, anything inside it) open. lsof's output decides,
      # not its status: with +D it exits 1 even when it lists holders.
      def open?(path)
        holders, = Open3.capture2('lsof', '-n', '-t', *(File.directory?(path) ? ['+D', path] : [path]), err: File::NULL)
        !holders.strip.empty?
      end

      def relaunch = TCIM.capture('open', '-g', '/System/Library/Input Methods/TCIM.app')
    end

    # Dry runs never touch the input method: no input source, no stop; lsof still answers for the fakes.
    class DryRun < InputMethod
      def initialize = super(nil)
      def current_source = nil
      def stop(*) = true
    end

    # A DictionaryDeploy from command-line options; files and corpora are named relative to the workspace.
    def self.dictionary(sql: nil, guards: nil, targets: [], focus: nil, allow_nonfirst: false, standin_model: nil, name: nil, dry_run: false, live_db: nil)
      task = Workspace.root
      raise Error, 'deploy-dict needs --sql, --guards, at least one --target and --focus' unless sql && guards && !targets.empty? && focus

      input_method, db, = live(task, dry_run, live_db, nil, model: false)
      DictionaryDeploy.new(task: task, name: name || "deployment-#{guards.split(',').first}", input_method: input_method, db: db,
                           sql: workspace_file(task, sql), guards: guards, targets: targets, focus: corpus(task, focus),
                           allow_nonfirst: allow_nonfirst, standin_model: Workspace.entry(task, standin_model || "dev/model/#{ModelDeploy::MODEL}", 'stand-in model'))
    end

    # A ModelDeploy from command-line options; plans and corpora are named relative to the workspace.
    def self.model(word: nil, gates: [], suffixes: [], lower_plan: nil, gates_nonfirst: [], support: nil, prefer: nil, name: nil,
                   dry_run: false, live_db: nil, live_lm: nil)
      task = Workspace.root
      raise Error, 'deploy-model needs --word, either --suffix or --lower-plan, and at least one --gate' unless word && !gates.empty?
      raise Error, 'use --suffix or --lower-plan, not both' unless suffixes.empty? ^ lower_plan.nil?

      input_method, db, lm = live(task, dry_run, live_db, live_lm, model: true)
      raise Error, "the model must be a #{ModelDeploy::MODEL} directory" unless File.basename(lm) == ModelDeploy::MODEL

      ModelDeploy.new(task: task, name: name || 'deployment-model', input_method: input_method, db: db, lm: lm, word: word,
                      suffixes: suffixes, lower_plan: lower_plan && workspace_file(task, lower_plan),
                      gates: gates.map { |c| corpus(task, c) }, gates_nonfirst: gates_nonfirst.map { |c| corpus(task, c) },
                      support: support && workspace_file(task, support), prefer: prefer && workspace_file(task, prefer))
    end

    # Repeats a recorded repair (the floors decay, and the user can re-teach a zeroed context). RECORD is a
    # deployment or records/ folder holding the repair.json every deploy writes, or that file. Its SQL or
    # plans go to NAME.plans/ in the workspace, and the same deploy runs on fresh live data with the same
    # targets and gates, under NAME (default reapply-<record>). Returns the deploy, not yet run.
    def self.reapply(record, name: nil, standin_model: nil, dry_run: false, live_db: nil, live_lm: nil)
      file = File.directory?(record) ? File.join(record, 'repair.json') : record
      raise Error, "#{file}: no repair.json here (deploys write one into their deployment folder)" unless File.file?(file)

      repair = JSON.parse(File.read(file))
      command = repair['command'] if repair.is_a?(Hash)
      raise Error, "#{file}: unknown repair command #{command.inspect}" unless %w[deploy-dict deploy-model].include?(command)

      task = Workspace.root
      name ||= "reapply-#{File.basename(File.dirname(File.expand_path(file)))}"
      plans = Workspace.entry(task, "#{name}.plans", 'plans')
      raise Error, "#{plans} already exists" if File.exist?(plans) || File.symlink?(plans)

      FileUtils.mkdir_p(plans)
      created = plans
      save = lambda do |file_name, content|
        next nil if content.nil?

        File.write(File.join(plans, file_name), content.is_a?(String) ? content : "#{JSON.generate(content)}\n")
        "#{name}.plans/#{file_name}"
      end
      live = { name: name, dry_run: dry_run, live_db: live_db }
      if repair['command'] == 'deploy-dict'
        dictionary(sql: save.call('repair.sql', repair['sql']), guards: repair['guards'], targets: repair['targets'] || [], focus: repair['focus'],
                   allow_nonfirst: repair['allow_nonfirst'] || false, standin_model: standin_model, **live)
      else
        model(word: repair['word'], suffixes: repair['suffixes'] || [], lower_plan: save.call('lower.json', repair['lower_plan']),
              support: save.call('support.json', repair['support']), prefer: save.call('prefer.json', repair['prefer']),
              gates: repair['gates'] || [], gates_nonfirst: repair['gates_nonfirst'] || [], live_lm: live_lm, **live)
      end
    rescue StandardError # a refused or malformed record leaves no plans behind, and an earlier folder stays
      FileUtils.rm_rf(created) if created
      raise
    end

    # [input method, dictionary, model]: the real ones, or for a dry run workspace fakes and no input method.
    def self.live(task, dry_run, db, lm, model:)
      unless dry_run
        raise Error, '--live-db and --live-lm are for dry runs only' if db || lm

        return [InputMethod.new(Native.path('select_input_source')), LIVE_DB, model ? LIVE_LM : nil]
      end
      raise Error, "a dry run needs --live-db#{' and --live-lm' if model} inside the workspace" unless db && (lm || !model)

      [DryRun.new, Workspace.inside(task, db, 'dry-run dictionary'), lm && Workspace.inside(task, lm, 'dry-run model')]
    end

    def self.workspace_file(task, name)
      file = Workspace.entry(task, name, 'file')
      raise Error, "#{name} is not a file in the workspace" unless File.file?(file)

      file
    end

    def self.corpus(task, name)
      name = name.delete_suffix('.json')
      workspace_file(task, "#{name}.json")
      name
    end

    attr_reader :dir

    # TASK: the workspace. NAME: the deployment folder in it (an existing one is refused). INPUT_METHOD: an InputMethod
    # or DryRun. BUILD: the native tools. OUT: where the run summaries and the final receipts are printed;
    # ERR: the native tools' reports and the rollback warnings.
    def initialize(task:, name:, input_method:, build: Native.dir, out: $stdout, err: $stderr, faults: {})
      @task = task
      @dir = Workspace.entry(task, name, 'deployment')
      @input_method = input_method
      @build = build
      @out = out
      @err = err
      @faults = faults
    end

    def run
      raise Error, "#{@dir} already exists" if File.exist?(@dir) || File.symlink?(@dir)

      source, reply = @input_method.current_source
      FileUtils.mkdir_p(@dir)
      write('tools.json', "#{JSON.pretty_generate(TCIM.version)}\n")
      write('repair.json', "#{JSON.pretty_generate(record)}\n")
      write('input-source-before.txt', "#{reply}\n") if source
      begin
        @input_method.select(ABC) if source
        quiesce
        stage
        quiesce
        fault(:quiesced)
        install
      rescue Exception => e # an interrupt or a signal must roll back too
        failure = e
      end
      problems = []
      begin
        problems.concat(rollback) if failure
      rescue StandardError => e
        problems << "Rollback failed: #{e.message.strip}"
      end
      problems.concat(restore(source))
      problems.each { |problem| @err.puts problem }
      raise failure if failure
      raise Error, problems.join("\n") unless problems.empty?
    end

    private

    def path(name) = File.join(@dir, name)

    def write(name, text) = File.write(path(name), text)

    def fault(point) = @faults[point]&.call(self)

    def dump(db) = TCIM.sqlite(db, '.dump')

    # Runs a native repair command sandboxed; its stderr report goes to ours. Returns its stdout.
    def repair(*args)
      out, err, status = Open3.capture3({ 'TCIM_TASK' => @task }, *Native.sandboxed('repair', *args, dir: @build))
      @err.print err
      raise Error, "repair #{args[1]} failed (#{status.exitstatus})" unless status.success?

      out
    end

    # Runs the workspace corpus CORPUS on both staged roots into NAME-before and NAME-after (default: the
    # corpus name), prints each summary and writes NAME-comparison.json; refuses on a regression after
    # writing it.
    def gate(corpus, name = corpus, allow_nonfirst: false)
      file = Workspace.entry(@task, "#{corpus}.json", 'corpus')
      { 'staged-before' => 'before', 'staged' => 'after' }.each do |root, side|
        @out.puts JSON.generate(Runner.run(path(root), file, path("#{name}-#{side}"), task: @task, build: @build))
      end
      report, ok = Runs.compare(path("#{name}-before.jsonl"), path("#{name}-after.jsonl"), allow_nonfirst: allow_nonfirst)
      write("#{name}-comparison.json", "#{JSON.pretty_generate(report)}\n")
      raise Error, "gate regression in #{name}" unless ok
    end

    def quiesce
      raise Error, 'TCIM still holds the live data open after being stopped' unless @input_method.stop(*live_paths)
    end

    # The input source active at the start, back in every case; returns the problems.
    def restore(source)
      return [] unless source

      problems = []
      [-> { @input_method.select(source) }, -> { @input_method.relaunch }, -> { @out.puts @input_method.current_source.last }].each do |step|
        step.call
      rescue StandardError => e
        problems << "input-source restore failed: #{e.message.strip}"
      end
      problems
    end

    def same_file?(a, b) = FileUtils.compare_file(path(a), path(b))

    def print_files(*names) = names.each { |name| @out.print File.read(path(name)) }
  end

  # A dictionary repair: SQL with exact learned-row changes and exact _insert/_update guards, audited by
  # Dictionary.audit against TARGETS and gated on FOCUS with a stand-in model. The model is not touched.
  class DictionaryDeploy < Deploy
    def initialize(db:, sql:, guards:, targets:, focus:, standin_model:, allow_nonfirst: false, **options)
      super(**options)
      @db = db
      @sql = File.read(sql)
      @guards = guards
      @targets = targets
      @focus = focus
      @allow_nonfirst = allow_nonfirst
      @standin_model = standin_model
    end

    private

    def live_paths = [@db]

    # This deploy as repair.json records it for Deploy.reapply: the SQL itself, the guards, targets and focus.
    def record = { command: 'deploy-dict', sql: @sql, guards: @guards, targets: @targets, focus: @focus, allow_nonfirst: @allow_nonfirst }

    def backup = path("before/#{ROOT_DICTIONARY}")

    def stage
      FileUtils.mkdir_p(path('before/learning'))
      TCIM.sqlite(@db, ".backup '#{backup}'")
      write('db-before.sql', dump(backup))
      FileUtils.mkdir_p(path('staged/model'))
      TCIM.clone(path('before/learning'), path('staged/'))
      TCIM.clone(@standin_model, path('staged/model/'))
      TCIM.clone(path('staged'), path('staged-before'))
      staged = path("staged/#{ROOT_DICTIONARY}")
      TCIM.sqlite(staged, stdin: @sql)
      write('scope-dictionary.json', "#{JSON.pretty_generate(TCIM::Dictionary.audit(backup, staged, @guards, @targets))}\n")
      fault(:staged)
      gate(@focus, 'focus', allow_nonfirst: @allow_nonfirst)
      write('db-expected.sql', dump(staged))
    end

    def install
      write('db-live-before-write.sql', dump(@db))
      raise Error, 'the live dictionary changed since the backup; nothing installed' unless same_file?('db-before.sql', 'db-live-before-write.sql')

      @attempted = true
      TCIM.sqlite(@db, stdin: @sql)
      fault(:written)
      write('db-live-after-write.sql', dump(@db))
      raise Error, 'the installed dictionary differs from the staged result' unless same_file?('db-expected.sql', 'db-live-after-write.sql')
      raise Error, 'the installed dictionary fails its integrity check' unless TCIM.sqlite(@db, 'PRAGMA integrity_check;').strip == 'ok'

      @verified = true
      write('receipt.txt', "installed_dictionary_verified\n")
      print_files('scope-dictionary.json', 'focus-comparison.json', 'receipt.txt')
    end

    # After a failed write: restore the backup only if the live dictionary is exactly the staged result
    # (our write and nothing else); keep it if TCIM reopened it or anything else changed it.
    def rollback
      return [] unless @attempted && !@verified
      return ['Database reopened after failed installation; preserve both versions for inspection.'] if @input_method.open?(@db)

      write('db-rollback-check.sql', dump(@db))
      if same_file?('db-rollback-check.sql', 'db-expected.sql')
        TCIM.sqlite(@db, ".restore '#{backup}'")
        []
      elsif same_file?('db-rollback-check.sql', 'db-before.sql') then []
      else ['Unexpected database changes after failed installation; no stale restore performed.']
      end
    end
  end

  # A model repair: zero every positive record ending with each token SUFFIX (or lower to LOWER_PLAN),
  # then the optional SUPPORT and PREFER plans, rebased on the fresh backup with the real engine, audited
  # by Model.audit and gated on GATES (strict) and GATES_NONFIRST. The dictionary is not touched.
  class ModelDeploy < Deploy
    MODEL = File.basename(ROOT_MODEL)

    def initialize(db:, lm:, word:, gates:, suffixes: [], lower_plan: nil, gates_nonfirst: [], support: nil, prefer: nil, **options)
      super(**options)
      @db = db
      @lm = lm
      @word = word
      @suffixes = suffixes
      @lower_plan = lower_plan
      @gates = gates
      @gates_nonfirst = gates_nonfirst
      @support = support
      @prefer = prefer
    end

    private

    def live_paths = [@db, @lm]

    # This deploy as repair.json records it for Deploy.reapply: the word, suffixes, the plans themselves, the gates.
    def record
      plan = ->(path) { path && Model.read_plan(path) }
      { command: 'deploy-model', word: @word, suffixes: @suffixes, lower_plan: plan.call(@lower_plan), support: plan.call(@support),
        prefer: plan.call(@prefer), gates: @gates, gates_nonfirst: @gates_nonfirst }
    end

    def stage
      FileUtils.mkdir_p([path('before/learning'), path('before/model')])
      TCIM.sqlite(@db, ".backup '#{path("before/#{ROOT_DICTIONARY}")}'")
      TCIM.copy_tree(@lm, path('before/model/'))
      write('db-before.sql', dump(path("before/#{ROOT_DICTIONARY}")))
      %w[inspection staged staged-before].each { |root| TCIM.clone(path('before'), path(root)) }
      write('tokens.json', "#{JSON.generate(Model.plan_words(@word, [@prefer, @support].compact))}\n")
      write('token-ids.json', repair(path('inspection'), 'resolve', path('tokens.json'), path('before-dump')))
      lower_plan
      write('lowered-counts.json', repair(path('staged'), 'lower', path('lower.json'), path('final-dump')))
      { 'support' => [@support, 'support-counts.json'], 'prefer' => [@prefer, 'final-counts.json'] }.each do |mode, (plan, counts)|
        next unless plan

        FileUtils.rm_rf(path('final-dump'))
        write(counts, repair(path('staged'), mode, plan, path('final-dump')))
      end
      fault(:repaired)
      report, ok = Model.audit(path('before-dump/model.txt'), path('final-dump/model.txt'), path('token-ids.json'), path('lower.json'),
                               prefer: @prefer, support: @support)
      write('scope-model.json', "#{JSON.pretty_generate(report)}\n")
      raise Error, 'model outside repair scope' unless ok

      fault(:staged)
      # In-window gates stay short (TCIM may relaunch and learn); run the full gate set on readbacks.
      @gates.each { |corpus| gate(corpus) }
      @gates_nonfirst.each { |corpus| gate(corpus, allow_nonfirst: true) }
      raise Error, 'the staged dictionary changed' unless dump(path("staged/#{ROOT_DICTIONARY}")) == File.read(path('db-before.sql'))

      TCIM.copy_tree(path("staged/model/#{MODEL}"), path('expected-model'))
    end

    def lower_plan
      if @lower_plan
        FileUtils.cp(@lower_plan, path('lower.json'))
        count = Model.read_plan(path('lower.json')).fetch('entries').size
      else
        count = Model.extract(path('before-dump/model.txt'), path('lower.json'), @word, @suffixes)
      end
      write('lower-summary.json', "#{JSON.generate({ target_records: count })}\n")
    end

    def install
      write('db-live-before-write.sql', dump(@db))
      raise Error, 'the live dictionary changed since the backup; nothing installed' unless same_file?('db-before.sql', 'db-live-before-write.sql')
      raise Error, 'the live model changed since the backup; nothing installed' unless TCIM.same_tree?(path("before/model/#{MODEL}"), @lm)

      FileUtils.mv(@lm, path('original-live-model'))
      @replaced = true
      fault(:moved)
      TCIM.copy_tree(path('expected-model'), @lm)
      fault(:copied)
      raise Error, 'the installed model differs from the tested result' unless TCIM.same_tree?(path('expected-model'), @lm)

      @verified = true
      write('receipt.txt', "installed_model_verified\n")
      print_files('lower-summary.json', 'scope-model.json', *Dir.children(@dir).grep(/-comparison\.json\z/).sort, 'receipt.txt')
    end

    # Put the original model back if it was moved aside and nothing replaced it, or if the live model is
    # exactly our tested copy; keep everything if TCIM reopened it or anything else changed it.
    def rollback
      original = path('original-live-model')
      if !File.directory?(@lm) && File.directory?(original)
        FileUtils.mv(original, @lm)
        []
      elsif @replaced && !@verified
        if @input_method.open?(@lm) then ['Model reopened after failed installation; preserve both versions for inspection.']
        elsif TCIM.same_tree?(path('expected-model'), @lm)
          FileUtils.mv(@lm, path('failed-model'))
          FileUtils.mv(original, @lm)
          []
        else ['Unexpected model changes after failed installation; no stale restore performed.']
        end
      else []
      end
    end
  end
end
