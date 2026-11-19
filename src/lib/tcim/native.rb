# frozen_string_literal: true

require 'fileutils'

module TCIM
  # The Objective-C tools in src/native, compiled into TCIM_BUILD (default build/, git-ignored) whenever
  # the binary is missing or older than its sources. Concurrent builds are safe: each compiles to its
  # own file and renames it into place.
  module Native
    TOOLS = { 'probe' => %w[Foundation], 'repair' => %w[Foundation], 'select_input_source' => %w[Foundation Carbon] }.freeze

    module_function

    def dir = ENV.fetch('TCIM_BUILD', File.join(REPO, 'build'))

    def sources(name) = [File.join(NATIVE_SRC, "#{name}.m"), File.join(NATIVE_SRC, 'tcim_native.h')]

    # Builds the stale tools into DIR (warnings are errors); returns the names it compiled.
    def build(names = TOOLS.keys, dir: Native.dir)
      FileUtils.mkdir_p(dir, mode: 0o700)
      names.select do |name|
        binary = File.join(dir, name)
        next false if File.exist?(binary) && sources(name).all? { |s| File.mtime(s) <= File.mtime(binary) }

        staged = "#{binary}.#{Process.pid}.#{Thread.current.object_id}"
        frameworks = TOOLS.fetch(name).flat_map { |f| ['-framework', f] }
        TCIM.capture('clang', '-fobjc-arc', '-Wall', '-Wextra', '-Werror', *frameworks, sources(name).first, '-o', staged)
        File.rename(staged, binary)
        true
      ensure
        FileUtils.rm_f(staged) if staged
      end
    end

    # The built tool's path, building it first if needed.
    def path(name, dir: Native.dir)
      build([name], dir: dir)
      File.join(dir, name)
    end

    # The command line that runs a built tool inside the live-data sandbox (probe.sb, given the folders of
    # the live dictionary and model).
    def sandboxed(name, *args, dir: Native.dir)
      ['/usr/bin/sandbox-exec', '-D', "LIVE_DICTIONARIES=#{File.dirname(LIVE_DB)}", '-D', "LIVE_MODELS=#{File.dirname(LIVE_LM)}",
       '-f', SANDBOX, path(name, dir: dir), *args]
    end
  end
end
