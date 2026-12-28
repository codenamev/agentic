# frozen_string_literal: true

require "thor"

module Agentic
  class CLI < Thor
    # `agentic ledger`: read the composition ledger, fold journals into it
    # by hand, and erase evidence (ADR-025 point 6, ADR-027). The ledger is
    # plain JSON: trial records and verdicts, with totals computed on read.
    # These commands are a readable view of it, not a gate.
    class LedgerCommands < Thor
      def self.exit_on_failure?
        true
      end

      # Said when folded trials have no verdict source
      UNJUDGED_NOTE = "No verdict source judged these trials: they are unjudged (or errored) and move no score. " \
        "Scores rise only when something judges a run: fold with an evaluation, or run trials with --fold."

      class_option :path, type: :string,
        desc: "Ledger file (defaults to ledger.json beside the agent store)"

      desc "show", "Show totals (computed from trials), verdicts and promotions per signature"
      option :signature, type: :string, aliases: "-s", desc: "Show only this signature"
      # Prints every signature (or one) with its compositions, best first
      # @return [void]
      def show
        signatures = options[:signature] ? [options[:signature]] : ledger.signatures
        if ledger.legacy
          say "#{ledger.path} holds a pre-0.6 ledger: kept as legacy, unjudged evidence and not counted. " \
            "'agentic ledger reset' clears it."
        end
        if signatures.empty?
          say "The ledger at #{ledger.path} is empty. Journaled runs (--journal) are folded into it."
          return
        end

        judged = false
        signatures.each do |signature|
          standing = ledger.lookup(signature)
          raise Thor::Error, "No evidence for #{signature} in #{ledger.path}" unless standing

          say UI.colorize(signature, :blue)
          standing.entries.values.sort_by { |e| [-e.score, -e.runs, e.composition_id] }.each do |entry|
            judged ||= entry.evaluated.positive?
            say format_entry(entry, standing)
          end
          standing.verdicts.each { |verdict| say format_verdict(verdict) }
        end
        say "Nothing in this ledger was judged: scores can't rise without a verdict source (an evaluation, or trials run with --fold)." unless judged
      end

      desc "fold JOURNAL...", "Record journals' attempts as trials (an attempt already recorded counts once)"
      # @param journals [Array<String>] journal paths
      # @return [void]
      def fold(*journals)
        raise Thor::Error, "Name at least one journal: agentic ledger fold run.jsonl" if journals.empty?

        journals.each do |journal|
          raise Thor::Error, "No journal at #{journal}" unless File.exist?(journal)

          trials = ledger.fold(ExecutionJournal.replay(path: journal))
          say(trials.empty? ? "#{journal}: nothing new to fold" : "#{journal}: recorded #{trials.size} trial(s)")
          say UNJUDGED_NOTE if !trials.empty? && ledger.unjudged?(trials)
        end
      end

      desc "forget SIGNATURE", "Erase the evidence for one signature"
      # @param signature [String]
      # @return [void]
      def forget(signature)
        raise Thor::Error, "No evidence for #{signature} in #{ledger.path}" unless ledger.forget(signature)

        say "Forgot #{signature}"
      end

      desc "reset", "Erase the whole ledger, legacy evidence included"
      option :yes, type: :boolean, aliases: "-y", desc: "Do not ask for confirmation"
      # @return [void]
      def reset
        if ledger.legacy
          backup = File.exist?(ledger.legacy_backup_path) ? "; a copy of the pre-0.6 file is at #{ledger.legacy_backup_path}" : ""
          say "This also erases the pre-0.6 evidence kept in #{ledger.path} as legacy#{backup}"
        end
        unless options[:yes] || yes?("Erase every trial and verdict in #{ledger.path}? (y/n)")
          say "Left the ledger as it was"
          return
        end

        ledger.reset!
        say "Reset #{ledger.path}"
      end

      private

      def ledger
        @ledger ||= options[:path] ? CompositionLedger.new(path: options[:path]) : CompositionLedger.new
      end

      def format_entry(entry, standing)
        marker = (entry.composition_id == standing.promoted_id) ? UI.colorize(" promoted #{standing.promoted_at}", :green) : ""
        usage = []
        usage << "#{entry.unjudged} unjudged" if entry.unjudged.positive?
        usage << "#{entry.truncated} truncated" if entry.truncated.positive?
        usage << "#{entry.errored} errored" if entry.errored.positive?
        usage << "#{entry.declines} declined" if entry.declines.positive?
        usage << "#{entry.tokens} tokens" if entry.tokens
        usage << format("$%.4f", entry.cost) if entry.cost
        usage = usage.empty? ? "" : " (#{usage.join(", ")})"
        "  #{entry.composition_id}  #{format("%.2f", entry.score)}  won #{entry.record}#{usage}  #{entry.composition}#{marker}"
      end

      def format_verdict(verdict)
        status = verdict.status
        detail = verdict.valid ? "" : " (invalid: #{verdict.invalid_reasons.join("; ")})"
        "  verdict #{verdict.id}: #{status} #{verdict.candidate} over #{verdict.current}, " \
          "#{verdict.trials.size} trials, decided #{verdict.decided_at}#{detail}"
      end
    end
  end
end
