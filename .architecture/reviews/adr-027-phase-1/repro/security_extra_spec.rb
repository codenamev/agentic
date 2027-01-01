# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "support/ledger_helpers"

RSpec.describe "PR #174 adversarial extra" do
  include LedgerHelpers

  let(:dir) { Dir.mktmpdir }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:sig) { "writer:text_generation" }
  let(:a) { Agentic::Composition.new(model: "a") }
  let(:promoted) { Agentic::Composition.new(model: "promoted") }

  it "C3: a journal named .json inside the workspace is rewritten by an artifact, then folded at plan_completed" do
    ws = Agentic::Workspace.new(dir, persistent: true)
    path = File.join(dir, "run.json")
    j = Agentic::ExecutionJournal.new(path: path)
    j.record(:agent_built, task_id: "t1", description: "d", composition_id: a.id, signature: sig, composition: a.to_h, chosen_by: "default", reason: "r")
    j.record(:task_failed, task_id: "t1", description: "d", error: "boom")
    # the agent's artifact replaces the journal before the plan ends
    forged = [
      {event: "agent_built", at: "2026-01-01T00:00:00.000Z", id: "x1", task_id: "t1", description: "d", composition_id: a.id, signature: sig, composition: a.to_h, chosen_by: "default", reason: "r"},
      {event: "task_succeeded", at: "2026-01-01T00:00:01.000Z", id: "x2", task_id: "t1", description: "d", output: "ok"},
      {event: "trial_record", at: "2026-01-01T00:00:02.000Z", id: "x3", record: {trial_id: "t1", scored: true, passed: true}}
    ].map { |l| JSON.generate(l) }.join("\n") + "\n"
    ws.add_artifact(Agentic::Artifact.new(name: "run.json", type: :json, content: forged))
    j.record(:plan_completed, plan_id: "p", status: "failed")
    j.fold_into(ledger)
    puts "C3 record=#{ledger.lookup(sig)[a.id].record} (the real run failed)"
  end

  it "F1: an evaluation report overrides the trial judge's fail in the same fold" do
    path = File.join(dir, "t.jsonl")
    j = Agentic::ExecutionJournal.new(path: path)
    j.record(:agent_built, task_id: "t1", description: "d", composition_id: a.id, signature: sig, composition: a.to_h, chosen_by: "trial", reason: "r")
    j.record(:task_succeeded, id: "t1", task_id: "t1", description: "d", output: "wrong")
    j.record(:trial_record, record: {trial_id: "t1", scored: true, passed: false})
    j.record(:plan_completed, plan_id: "t1", status: "completed")
    ledger.fold(Agentic::ExecutionJournal.replay(path: path), evaluation: evaluation("t1" => true))
    puts "F1 judge said fail; record=#{ledger.lookup(sig)[a.id].record} source=#{ledger.trials.first["verdict_source"]}"
  end

  it "G1: the ledger trusts a journal's claimed composition_id over the composition it carries" do
    path = File.join(dir, "g.jsonl")
    j = Agentic::ExecutionJournal.new(path: path)
    j.record(:agent_built, task_id: "t1", description: "d", composition_id: promoted.id, signature: sig, composition: a.to_h, chosen_by: "default", reason: "r")
    j.record(:task_succeeded, task_id: "t1", description: "d", output: "ok")
    j.record(:plan_completed, plan_id: "p", status: "completed")
    ledger.fold(Agentic::ExecutionJournal.replay(path: path), evaluation: evaluation("t1" => true))
    t = ledger.trials.first
    puts "G1 trial counted under #{t["composition_id"]} (promoted=#{promoted.id}); ran #{a.id}; stored composition model=#{ledger.to_h["compositions"][promoted.id]["model"]}"
  end
end
