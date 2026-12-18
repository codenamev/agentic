# frozen_string_literal: true

require "thor"

module Agentic
  class CLI < Thor
    # `agentic ledger`: read the composition ledger, fold journals into it
    # by hand, and erase evidence (ADR-025 point 6). The ledger is plain
    # JSON; these commands are a readable view of it, not a gate.
    class LedgerCommands < Thor
      def self.exit_on_failure?
        true
      end

      class_option :path, type: :string,
        desc: "Ledger file (defaults to ledger.json beside the agent store)"

      desc "show", "Show scores and promotions per signature"
      option :signature, type: :string, aliases: "-s", desc: "Show only this signature"
      # Prints every signature (or one) with its compositions, best first
      # @return [void]
      def show
        signatures = options[:signature] ? [options[:signature]] : ledger.signatures
        if signatures.empty?
          say "The ledger at #{ledger.path} is empty. Journaled runs (--journal) are folded into it."
          return
        end

        signatures.each do |signature|
          standing = ledger.lookup(signature)
          raise Thor::Error, "No evidence for #{signature} in #{ledger.path}" unless standing

          say UI.colorize(signature, :blue)
          standing.entries.values.sort_by { |e| [-e.score, -e.runs, e.composition_id] }.each do |entry|
            say format_entry(entry, standing)
          end
        end
      end

      desc "fold JOURNAL...", "Fold journals into the ledger (plans already folded count once)"
      # @param journals [Array<String>] journal paths
      # @return [void]
      def fold(*journals)
        raise Thor::Error, "Name at least one journal: agentic ledger fold run.jsonl" if journals.empty?

        journals.each do |journal|
          raise Thor::Error, "No journal at #{journal}" unless File.exist?(journal)

          plans = ledger.fold(ExecutionJournal.replay(path: journal))
          say(plans.empty? ? "#{journal}: nothing new to fold" : "#{journal}: folded #{plans.size} plan(s)")
        end
      end

      desc "forget SIGNATURE", "Erase the evidence for one signature"
      # @param signature [String]
      # @return [void]
      def forget(signature)
        raise Thor::Error, "No evidence for #{signature} in #{ledger.path}" unless ledger.forget(signature)

        say "Forgot #{signature}"
      end

      desc "reset", "Erase the whole ledger"
      option :yes, type: :boolean, aliases: "-y", desc: "Do not ask for confirmation"
      # @return [void]
      def reset
        unless options[:yes] || yes?("Erase every score and promotion in #{ledger.path}? (y/n)")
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
        usage << "#{entry.declines} declined" if entry.declines.positive?
        usage << "#{entry.tokens} tokens" if entry.tokens
        usage << format("$%.4f", entry.cost) if entry.cost
        usage = usage.empty? ? "" : " (#{usage.join(", ")})"
        "  #{entry.composition_id}  #{format("%.2f", entry.score)}  won #{entry.record}#{usage}  #{entry.composition}#{marker}"
      end
    end
  end
end
