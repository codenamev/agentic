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

        if Agentic.configuration.judges.empty?
          say "No judge is listed (Agentic.configure { |c| c.judges = [...] }): no verdict counts."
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
          ledger.trials(signature: signature).each do |t|
            next unless t["set_aside"] && t["passed"].nil?

            say "  set aside #{t["id"]}: #{t["set_aside"]["reason"]} (its judge said #{t["set_aside"]["passed"] ? "passed" : "failed"})"
          end
          standing.verdicts.each { |verdict| say format_verdict(verdict, standing) }
        end
        conflicts = ledger.conflicts.size
        say "#{conflicts} fold(s) tried to change a recorded trial and were refused (\"conflicts\" in #{ledger.path})" if conflicts.positive?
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

      desc "approve SIGNATURE COMPOSITION_ID", "Approve the composition a valid, unexpired promote verdict recommends"
      long_desc <<-LONGDESC
        A verdict only recommends a composition: until E8 and E7 pass
        (ADR-027 Phase 2), a person approves any change to the running
        composition. The approval cites the recommending verdict (name the one
        you read with --verdict); it holds until that verdict expires or a
        later reject or inconclusive on the candidate revokes it.
      LONGDESC
      option :by, type: :string, desc: "Who approves (default: $USER)"
      option :verdict, type: :string, desc: "The verdict you read; refused if another recommends it by now"
      # @param signature [String]
      # @param composition_id [String]
      # @return [void]
      def approve(signature, composition_id)
        by = options[:by] || ENV["USER"]
        approval = ledger.approve(signature, composition_id, by: by.to_s, verdict_id: options[:verdict])
        say "Approved #{composition_id} for #{signature} (verdict #{approval["verdict_id"]}, by #{approval["by"]})"
        say "It runs for tasks in that slot, on a model the run uses or lists in candidate_models, while its parts, instructions, settings and tools are what was proved"
        earlier = ledger.lookup(signature).verdicts.select { |v| v.candidate == composition_id }.map(&:outcome).tally
        return if earlier.values.sum < 2

        say "Note: #{earlier.values.sum} verdicts were decided on it (#{earlier.map { |outcome, n| "#{n} #{outcome}" }.join(", ")}). " \
          "Proving again until one promotes finds chance winners"
      rescue ArgumentError => e
        raise Thor::Error, e.message
      end

      desc "approvals", "List approvals of recommended compositions"
      option :signature, type: :string, aliases: "-s", desc: "Only this signature's"
      # @return [void]
      def approvals
        list = ledger.approvals(signature: options[:signature])
        return say("No approvals in #{ledger.path}") if list.empty?

        list.each do |a|
          standing = ledger.lookup(a["signature"])
          state = approval_state(a, standing)
          say "#{a["approved_at"]}  #{a["signature"]}  #{a["composition_id"]}  verdict #{a["verdict_id"]}  by #{a["by"]}  (#{state})"
        end
      end

      desc "reset-breaker SIGNATURE COMPOSITION_ID", "Close a composition's health breaker by hand"
      long_desc <<-LONGDESC
        When a composition's latest attempts all errored (breaker_threshold,
        default 3), its breaker opens: an approved one gives way to the
        default. It closes on another outcome, breaker_cooldown seconds
        (default 900) after the last error, or when a person resets it here.
      LONGDESC
      option :by, type: :string, desc: "Who resets it (default: $USER)"
      # @param signature [String]
      # @param composition_id [String]
      # @return [void]
      def reset_breaker(signature, composition_id)
        ledger.reset_breaker(signature, composition_id, by: (options[:by] || ENV["USER"]).to_s)
        say "Reset the health breaker of #{composition_id} for #{signature}"
      rescue ArgumentError => e
        raise Thor::Error, e.message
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

      def approval_state(approval, standing)
        return "no longer in force" unless standing&.in_force(approval)
        return "superseded by a later approval" unless standing.promotion.id == approval["verdict_id"]

        standing[approval["composition_id"]]&.breaker ? "in force, held back by its health breaker: the default runs" : "in force, where the task's slot and what was proved match"
      end

      def format_entry(entry, standing)
        recommended = standing.recommendations.find { |v| v.candidate == entry.composition_id }
        marker = if entry.composition_id == standing.promoted_id
          UI.colorize(" promoted #{standing.promoted_at} (approved by #{standing.approval_of(standing.promotion)["by"]})", :green)
        elsif recommended
          UI.colorize(" recommended by verdict #{recommended.id}, not approved (agentic ledger approve)", :yellow)
        else
          ""
        end
        usage = []
        usage << "#{entry.unjudged} unjudged" if entry.unjudged.positive?
        usage << "#{entry.set_aside} set aside" if entry.set_aside.positive?
        usage << "#{entry.truncated} truncated" if entry.truncated.positive?
        usage << "#{entry.errored} errored" if entry.errored.positive?
        usage << "breaker open: #{entry.breaker["count"]} errors in a row, #{entry.breaker["error_types"].join(", ")}" if entry.breaker
        usage << "#{entry.declines} declined" if entry.declines.positive?
        usage << "#{entry.tokens} tokens" if entry.tokens
        usage << format("$%.4f", entry.cost) if entry.cost
        usage = usage.empty? ? "" : " (#{usage.join(", ")})"
        "  #{entry.composition_id}  #{format("%.2f", entry.score)}  won #{entry.record}#{usage}  #{entry.composition}#{marker}"
      end

      def format_verdict(verdict, standing)
        status = verdict.status
        detail = if !verdict.valid
          " (invalid: #{verdict.invalid_reasons.join("; ")})"
        elsif !standing.counts?(verdict)
          " (not counted: its judge isn't listed, see c.judges)"
        else
          ""
        end
        "  verdict #{verdict.id}: #{status} #{verdict.candidate} over #{verdict.current}, " \
          "#{verdict.trials.size} trials, decided #{verdict.decided_at}#{detail}"
      end
    end
  end
end
