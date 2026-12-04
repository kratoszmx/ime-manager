# frozen_string_literal: true

require 'optparse'

module TCIM
  # The tcim command line as data: each command's help line and its options. src/bin/tcim only
  # dispatches; parsing lives here so tests can pin every option to the keyword it sets.
  module CLI
    COMMANDS = {
      'workspace' => 'TASK — create the workspace $TCIM_WORKSPACES/tcim-TASK with every gate corpus; build the native tools',
      'build' => '— build the stale native tools into TCIM_BUILD (default build/); prints that directory',
      'version' => "— the checkout's commit, for receipts",
      'readback' => '[NAME] — stable copy of the live dictionary and model into $TCIM_TASK/NAME/pristine',
      'run' => 'SOURCE CORPUS OUTPUT [--jobs N] [--skip-prefix-failures] [--replace] — isolated engine run (exit 11: failing cases)',
      'variant' => 'BASE NEW MODE PLAN — clone a workspace root and apply one repair plan',
      'regress' => 'BASE VARIANT [DISCOVERY...] — discovery leaders and every gate compared',
      'summary' => 'RUN [--failures N] [--detail] — rank histograms, leaders and failing cases of a run',
      'compare' => 'BEFORE AFTER [--allow-nonfirst] [--cases] — new failures, worsened ranks, lost first places',
      'extract' => 'DUMP PLAN WORD SUFFIX... — zero plan for positive model records ending with each token suffix',
      'plan-size' => 'PLAN — number of entries in a repair plan',
      'plan-words' => 'WORD [PLAN...] — every word the plans name, for `repair resolve`',
      'audit-model' => 'BEFORE AFTER IDS LOWER_PLAN [--prefer PLAN] [--support PLAN] — model changes stay in the plans',
      'model-equal' => 'A B — two model dumps hold the same records',
      'audit-dictionary' => 'BEFORE AFTER GUARD_PREFIXES TARGET... [--readback] — dictionary changes stay in the targets',
      'words' => 'DB [FILTER] — learned Words rows, decoded',
      'discovery' => 'DB OUT INPUT EXPECTED DEMOTE — every learned word as a prefix before INPUT',
      'deploy-dict' => '--sql FILE --guards PREFIXES --target T... --focus CORPUS [--allow-nonfirst] [--standin-model DIR] [--name NAME] ' \
                       '[--dry-run --live-db FAKE] — install a dictionary repair',
      'deploy-model' => '--word W (--suffix S... | --lower-plan FILE) --gate CORPUS... [--gate-nonfirst CORPUS...] [--support-plan FILE] ' \
                        '[--prefer-plan FILE] [--name NAME] [--dry-run --live-db FAKE --live-lm FAKE] — install a model repair',
      'reapply' => 'RECORD [--name NAME] [--standin-model DIR] [--dry-run --live-db FAKE [--live-lm FAKE]] — repeat a recorded repair ' \
                   'from its repair.json'
    }.freeze

    DEPLOY = [['--name NAME', :name, :value], ['--dry-run', :dry_run, :flag], ['--live-db FAKE', :live_db, :value]].freeze
    # command => [[switch, keyword, kind]]: :flag sets true, :value the argument, :list appends it (default
    # []), Integer converts it. The keywords are those of the library function the command calls.
    OPTIONS = {
      'run' => [['--jobs N', :jobs, Integer], ['--skip-prefix-failures', :skip_prefix_failures, :flag], ['--replace', :replace, :flag]],
      'summary' => [['--failures N', :failures, Integer], ['--detail', :detail, :flag]],
      'compare' => [['--allow-nonfirst', :allow_nonfirst, :flag], ['--cases', :cases, :flag]],
      'audit-model' => [['--prefer PLAN', :prefer, :value], ['--support PLAN', :support, :value]],
      'audit-dictionary' => [['--readback', :readback, :flag]],
      'deploy-dict' => [['--sql FILE', :sql, :value], ['--guards PREFIXES', :guards, :value], ['--target T', :targets, :list],
                        ['--focus CORPUS', :focus, :value], ['--allow-nonfirst', :allow_nonfirst, :flag],
                        ['--standin-model DIR', :standin_model, :value], *DEPLOY],
      'deploy-model' => [['--word W', :word, :value], ['--suffix S', :suffixes, :list], ['--lower-plan FILE', :lower_plan, :value],
                         ['--gate CORPUS', :gates, :list], ['--gate-nonfirst CORPUS', :gates_nonfirst, :list],
                         ['--support-plan FILE', :support, :value], ['--prefer-plan FILE', :prefer, :value],
                         ['--live-lm FAKE', :live_lm, :value], *DEPLOY],
      'reapply' => [['--standin-model DIR', :standin_model, :value], ['--live-lm FAKE', :live_lm, :value], *DEPLOY]
    }.freeze
    DEFAULTS = { 'run' => { jobs: 4 }, 'summary' => { failures: 40 } }.freeze

    module_function

    def usage = "usage: tcim COMMAND ...\n#{COMMANDS.map { |c, h| "  #{c} #{h}" }.join("\n")}"

    def command_usage(command) = "usage: tcim #{command} #{COMMANDS.fetch(command)}"

    # [keyword options, positional arguments] of COMMAND's ARGV; raises OptionParser::ParseError.
    def parse(command, argv)
      options = DEFAULTS.fetch(command, {}).dup
      parser = OptionParser.new(command_usage(command))
      OPTIONS.fetch(command, []).each do |switch, keyword, kind|
        case kind
        when :flag then parser.on(switch) { options[keyword] = true }
        when :value then parser.on(switch) { |value| options[keyword] = value }
        when :list
          options[keyword] = []
          parser.on(switch) { |value| options[keyword] << value }
        else parser.on(switch, kind) { |value| options[keyword] = value }
        end
      end
      [options, parser.parse(argv)]
    end
  end
end
