# frozen_string_literal: true

require 'digest'
require 'fileutils'

module TCIM
  # A workspace is one WORKSPACES/tcim-TASK directory (TASK_PREFIX) holding a task's copies of the user's
  # data, its corpora and its outputs. Every tool that copies, runs or writes that data stays inside it.
  module Workspace
    NAME = /\A[A-Za-z0-9][A-Za-z0-9._-]*\z/

    module_function

    # The resolved TCIM_TASK; refuses anything outside the workspace prefix.
    def root(task = ENV.fetch('TCIM_TASK', nil))
      resolved = task && File.exist?(task) ? File.realpath(task) : nil
      raise Error, "TCIM_TASK must be #{TASK_PREFIX}*" unless resolved&.start_with?(TASK_PREFIX)

      resolved
    end

    # PATH with every symlink resolved, including those in the parents of components that do not exist
    # yet; nil for a dangling symlink, or for "." or ".." after a missing component (as tcim_native.h).
    def resolve(path)
      path = File.join(Dir.pwd, path) unless path.start_with?('/')
      missing = []
      loop do
        return File.join(File.realpath(path), *missing)
      rescue Errno::ENOENT
        last = File.basename(path)
        return nil if File.symlink?(path) || %w[. ..].include?(last) || path == '/'

        missing.unshift(last)
        path = File.dirname(path)
      end
    end

    # PATH resolved; refuses it unless it lies strictly inside ROOT. Callers use the returned path.
    def inside(root, path, label)
      resolved = resolve(path)
      raise Error, "#{label} must be inside #{root}" unless resolved&.start_with?("#{root}/")

      resolved
    end

    # NAME (relative to ROOT unless absolute) resolved inside ROOT, for arguments that name a workspace entry.
    def entry(root, name, label) = inside(root, name.start_with?('/') ? name : File.join(root, name), label)

    # Creates TASK_PREFIX + TASK with runs/, every gate corpus (tests/corpora and the private
    # store's corpora/) and tools.json (the checkout's commit); builds the native tools. Returns the path.
    def create(task)
      raise Error, "TASK must match #{NAME.source}" unless task.match?(NAME)

      path = "#{TASK_PREFIX}#{task}"
      private_corpora = File.join(TCIM.private_store, 'corpora')
      raise Error, "#{path} already exists" if File.exist?(path) || File.symlink?(path)
      raise Error, "private corpora missing: #{private_corpora}" unless File.directory?(private_corpora)

      Native.build
      File.umask(0o077)
      FileUtils.mkdir_p(File.join(path, 'runs'), mode: 0o700)
      corpora = Dir[File.join(CORPORA, '*.json')] + Dir[File.join(private_corpora, '*')].select { |f| File.file?(f) }
      FileUtils.cp(corpora, path, preserve: true)
      File.write(File.join(path, 'tools.json'), JSON.pretty_generate(TCIM.version))
      path
    end

    # A stable copy of the live dictionary and model into ROOT/NAME/pristine: three attempts, each
    # accepted only if both are byte-identical before, during and after the copy (needs container access).
    def readback(root, name)
      out = entry(root, name, 'readback')
      raise Error, 'existing readback' if File.exist?(out) || File.symlink?(out)

      FileUtils.mkdir_p(out, mode: 0o700)
      manifest = lambda do |dir|
        Dir.glob("#{dir}/**/*", File::FNM_DOTMATCH).select { |p| File.file?(p) }.sort
           .to_h { |p| [p.delete_prefix("#{dir}/"), Digest::SHA256.file(p).hexdigest] }
      end
      dump = ->(db) { TCIM.sqlite(db, '.dump') }
      3.times do |attempt|
        copy = "#{out}/attempt-#{attempt + 1}"
        FileUtils.mkdir_p(["#{copy}/learning", "#{copy}/model"])
        model_before = manifest.call(LIVE_LM)
        before = dump.call(LIVE_DB)
        TCIM.sqlite(LIVE_DB, ".backup '#{copy}/#{ROOT_DICTIONARY}'")
        FileUtils.cp_r(LIVE_LM, "#{copy}/model", preserve: true)
        after = dump.call(LIVE_DB)
        copied = dump.call("#{copy}/#{ROOT_DICTIONARY}")
        model_copy = manifest.call("#{copy}/#{ROOT_MODEL}")
        model_after = manifest.call(LIVE_LM)
        next unless model_before == model_copy && model_copy == model_after && before == copied && copied == after

        File.write("#{out}/manifest.json", JSON.pretty_generate({ model_before: model_before, model_copy: model_copy,
                                                                   model_after: model_after, dictionary_sha256: Digest::SHA256.hexdigest(copied) }))
        FileUtils.mv(copy, "#{out}/pristine")
        return "#{out}/pristine"
      end
      raise Error, 'live data changed during all readback attempts'
    end
  end
end
