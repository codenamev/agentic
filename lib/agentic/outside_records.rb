# frozen_string_literal: true

module Agentic
  # Keeps the authoritative records out of the agent's reach (ADR-027's
  # outside items, #175). An agent writes files into its workspace; the
  # journal, the ledger, the agent store and a trial's output must not be
  # among the files it can reach, or an artifact named ledger.json could
  # forge a verdict, and one named after the journal could turn a failure
  # into a pass before the journal is folded.
  #
  # Paths are compared after resolving symlinks (File.realpath of the
  # deepest part that exists), so a record reached through a link into the
  # workspace is caught too. A directory record (the agent store, a trial's
  # output) overlaps the workspace when either holds the other.
  #
  # @example Refuse to start a run whose ledger is inside the workspace
  #   Agentic::OutsideRecords.check!("/tmp/project", "ledger" => "/tmp/project/ledger.json")
  #   # => raises Errors::RecordInWorkspaceError
  module OutsideRecords
    module_function

    # @param workspace [String] the workspace directory
    # @param records [Hash{String=>String, nil}] record name => path (nil
    #   for a record the run doesn't keep)
    # @return [void]
    # @raise [Errors::RecordInWorkspaceError] when any record resolves
    #   inside the workspace (or, for a directory, holds it)
    def check!(workspace, records)
      root = resolve(workspace)
      inside = records.compact.filter_map do |name, path|
        real = resolve(path)
        [name, real] if within?(real, root) || (File.directory?(real) && within?(root, real))
      end.to_h
      raise Errors::RecordInWorkspaceError.new(root, inside) unless inside.empty?
    end

    # @param path [String]
    # @param hops [Integer] symlinks left to follow
    # @return [String] the absolute path with every symlink in its existing
    #   part resolved (a dangling link is followed to where it points); the
    #   part that doesn't exist yet is appended as given
    # @raise [Errors::ConfigurationError] for a symlink loop
    def resolve(path, hops = 40)
      path = File.expand_path(path)
      missing = []
      until File.exist?(path) || File.dirname(path) == path
        if File.symlink?(path)
          raise Errors::ConfigurationError, "too many symlinks resolving #{path}" if hops.zero?

          return resolve(File.join(File.expand_path(File.readlink(path), File.dirname(path)), *missing), hops - 1)
        end
        missing.unshift(File.basename(path))
        path = File.dirname(path)
      end
      File.join(File.realpath(path), *missing)
    end

    # Compared without regard to case or to how Unicode composes an accent
    # (macOS takes both forms for one name): on a case-insensitive filesystem
    # (macOS's default) a part that doesn't exist yet, such as out/Run
    # beside out/run, is the same directory once created. On a
    # case-sensitive one this refuses a few setups it needn't, never one it
    # should
    # @return [Boolean] whether path is root or under it
    def within?(path, root)
      path = comparable(path)
      root = comparable(root)
      path == root || path.start_with?(root.end_with?(File::SEPARATOR) ? root : root + File::SEPARATOR)
    end

    def comparable(path)
      path.unicode_normalize(:nfc).downcase
    rescue ArgumentError, EncodingError # bytes that aren't valid Unicode
      path.b.downcase
    end
  end
end
