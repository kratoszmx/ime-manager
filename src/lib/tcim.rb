# frozen_string_literal: true

# The TCIM maintenance library behind src/bin/tcim. Fixed locations and the shared helpers live here;
# each module owns one concern: workspaces, native tools, model dumps and plans, the learned dictionary,
# probe runs, engine runs, deploys and the command line.
Encoding.default_external = Encoding::UTF_8 unless Encoding.default_external == Encoding::UTF_8
require 'fileutils'
require 'json'
require 'open3'

# This machine's settings, when present (src/lib/tcim/site.rb: environment defaults, kept out of the
# public export). Explicit environment variables still win.
site = File.join(__dir__, 'tcim/site.rb')
require site if File.exist?(site)

module TCIM
  class Error < StandardError; end

  REPO = File.expand_path('../..', __dir__)
  NATIVE_SRC = File.join(REPO, 'src/native')
  # Sandbox profile for the native tools: writes to the live dictionary and model are denied.
  SANDBOX = File.join(NATIVE_SRC, 'probe.sb')
  CORPORA = File.join(REPO, 'tests/corpora')
  SQLITE = '/usr/bin/sqlite3'
  # Workspaces are WORKSPACES/tcim-TASK (TCIM_WORKSPACES, default ~/.local/state/tcim). The native tools
  # read the same variable, so it is set for every child process.
  # Resolved, so a root reached through a symlink still matches the resolved workspace paths.
  WORKSPACES = File.expand_path(ENV.fetch('TCIM_WORKSPACES', File.join(Dir.home, '.local/state/tcim'))).then { |d| File.exist?(d) ? File.realpath(d) : d }
  ENV['TCIM_WORKSPACES'] = WORKSPACES
  TASK_PREFIX = File.join(WORKSPACES, 'tcim-')
  # The live learned dictionary and dynamic model, where TCIM keeps them in the home directory.
  LIVE_DB = File.join(Dir.home, 'Library/Dictionaries/DynamicPhraseLexicon_zh_Hant_pinyin.db')
  LIVE_LM = File.join(Dir.home, 'Library/Containers/com.apple.inputmethod.TCIM/Data/Library/LanguageModeling/zh_Hant-dynamic.lm')
  # A root (a workspace copy of the user's data) holds these two, as the native tools expect.
  ROOT_DICTIONARY = 'learning/DynamicPhraseLexicon_zh_Hant_pinyin.db'
  ROOT_MODEL = 'model/zh_Hant-dynamic.lm'

  module_function

  # The private store (data derived from the user's typing; never in git): TCIM_PRIVATE, default
  # ~/.local/share/tcim.
  def private_store = ENV.fetch('TCIM_PRIVATE', File.join(Dir.home, '.local/share/tcim'))

  # The checkout's commit, so receipts can name the tools that produced them.
  def version
    commit, = Open3.capture2('git', 'rev-parse', 'HEAD', chdir: REPO)
    dirty, = Open3.capture2('git', 'status', '--porcelain', '--', 'src', chdir: REPO)
    { commit: commit.strip, src_modified: !dirty.empty? }
  end

  # Runs a command; raises Error with its stderr unless it succeeds. Returns stdout.
  def capture(*command, **options)
    out, err, status = Open3.capture3(*command, **options)
    raise Error, err unless status.success?

    out
  end

  # sqlite3 on DB, stopping at the first error: COMMANDS as arguments or a script on STDIN; OPTIONS go
  # before the file (e.g. -readonly -json). Returns stdout.
  def sqlite(db, *commands, options: [], stdin: nil) = capture(SQLITE, *options, '-bail', db, *commands, stdin_data: stdin)

  # A copy-on-write clone of SOURCE (a file or a tree) at TARGET.
  def clone(source, target) = capture('/bin/cp', '-cRp', source, target)

  # A full copy of the tree SOURCE at TARGET, as the live model is copied in and out.
  def copy_tree(source, target) = capture('/bin/cp', '-pR', source, target)

  # Whether two directory trees hold the same entries and file contents (what diff -rq checks).
  def same_tree?(a, b)
    return false unless File.directory?(a) && File.directory?(b)

    entries = ->(dir) { Dir.glob('**/*', File::FNM_DOTMATCH, base: dir).reject { |p| File.basename(p) == '.' }.sort }
    list = entries.call(a)
    list == entries.call(b) && list.all? do |p|
      x = File.join(a, p)
      y = File.join(b, p)
      File.directory?(x) ? File.directory?(y) : File.file?(y) && FileUtils.compare_file(x, y)
    end
  end
end

require_relative 'tcim/workspace'
require_relative 'tcim/native'
require_relative 'tcim/model'
require_relative 'tcim/dictionary'
require_relative 'tcim/runs'
require_relative 'tcim/runner'
require_relative 'tcim/deploy'
require_relative 'tcim/cli'
