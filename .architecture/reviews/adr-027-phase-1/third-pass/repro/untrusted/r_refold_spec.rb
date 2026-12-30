# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "../support/ledger_helpers"

RSpec.describe "review3 re-folds from the untrusted side" do
  include LedgerHelpers
  let(:dir) { Dir.mktmpdir("r3r") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  after { FileUtils.remove_entry(dir) }

  def lines_for(id, comp, sig, passed, run_id: "run1")
    [{event: "agent_built", id: "b-#{id}", task_id: id, signature: sig, composition_id: comp.id, composition: comp.to_h, chosen_by: "trial"},
     {event: "task_succeeded", id: id, task_id: id, description: "t1", output: "x"},
     {event: "trial_record", id: "r-#{id}", record: {trial_id: id, run_id: run_id, task_id: "t1", scored: true, passed: passed}},
     {event: "plan_completed", id: "p-#{id}", plan_id: id, status: "completed"}].map { JSON.generate(_1) }.join("\n") + "\n"
  end

  it "keeps the judge's record and ignores trial_record outside a run" do
    cur = Agentic::Composition.new(model: "cur")
    sig = "w:"
    _, ids = trial_run!(ledger, dir: dir, signature: sig, results: {cur => [true]}, run_id: "run1")
    planted = File.join(dir, "run1", "trials", "zz.txt")
    # exact copy of the real journal with only "passed" flipped
    real = File.read(File.join(dir, "run1", "trials", "#{ids.first}.jsonl")).sub('"passed":true', '"passed":false')
    File.write(planted, real)
    ledger.fold(Agentic::ExecutionJournal.replay(path: planted))
    puts "1 same id, flipped: passed=#{ledger.trials.first["passed"]} conflicts=#{ledger.conflicts.size}"
    # a trial_record in a runtime journal (not under <run>/trials)
    rt = File.join(dir, "runtime.jsonl")
    File.write(rt, lines_for("run1-t00077", cur, sig, true))
    ledger.fold(Agentic::ExecutionJournal.replay(path: rt))
    t = ledger.trials.find { _1["id"] == "run1-t00077" }
    puts "2 runtime journal trial_record: passed=#{t["passed"].inspect} (unjudged)"
    # a trial id that doesn't carry the run id
    File.write(File.join(dir, "run1", "trials", "yy.txt"), lines_for("other-t00001", cur, sig, true))
    ledger.fold(Agentic::ExecutionJournal.replay(path: File.join(dir, "run1", "trials", "yy.txt")))
    puts "3 foreign trial id: passed=#{ledger.trials.find { _1["id"] == "other-t00001" }["passed"].inspect}"
    # a run dir the agent writes from scratch, citing a plan the ledger doesn't hold
    FileUtils.mkdir_p(File.join(dir, "evil", "trials"))
    other = Agentic::AnalysisPlan.new(comparison: {}, min_gain: 0.1, decision_rule: {}, sample_size: {}, stopping_rule: "x")
    other.write(File.join(dir, "evil", "plan.json"))
    File.write(File.join(dir, "evil", "manifest.json"), JSON.generate("run_id" => "evil", "plan" => other.reference))
    File.write(File.join(dir, "evil", "trials", "a.txt"), lines_for("evil-t00001", cur, sig, true, run_id: "evil"))
    ledger.fold(Agentic::ExecutionJournal.replay(path: File.join(dir, "evil", "trials", "a.txt")))
    puts "4 self-made run dir, unknown plan: passed=#{ledger.trials.find { _1["id"] == "evil-t00001" }["passed"].inspect}"
    # the same, but with the manifest copying the reference of a plan the ledger holds
    File.write(File.join(dir, "evil", "manifest.json"), JSON.generate("run_id" => "evil", "plan" => JSON.parse(File.read(File.join(dir, "run1", "manifest.json")))["plan"]))
    FileUtils.cp(File.join(dir, "run1", "plan.json"), File.join(dir, "evil", "plan.json"))
    File.write(File.join(dir, "evil", "trials", "b.txt"), lines_for("evil-t00002", cur, sig, true, run_id: "evil"))
    ledger.fold(Agentic::ExecutionJournal.replay(path: File.join(dir, "evil", "trials", "b.txt")))
    puts "5 self-made run dir, copied plan + manifest: passed=#{ledger.trials.find { _1["id"] == "evil-t00002" }["passed"].inspect}"
  end
end
