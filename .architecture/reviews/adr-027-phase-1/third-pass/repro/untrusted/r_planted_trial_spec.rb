# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "../support/ledger_helpers"

# Review 3, U3: an agent writing into its workspace plants a trial journal
# inside an earlier trial run's directory (the default trial output,
# trials/SUITE-TIME, sits under the project dir used as the workspace).
# OutsideRecords never looks at trial output, and the ledger accepts any
# trial_record whose trial id carries the run id. One honest
# `agentic ledger fold trials/*/trials/*` later, selection runs the
# attacker's composition. No verdict, no approval.
RSpec.describe "review3 U3: a planted trial journal steers selection" do
  include LedgerHelpers
  let(:dir) { Dir.mktmpdir("r3u3") }
  let(:proj) { File.join(dir, "proj").tap { |p| FileUtils.mkdir_p(p) } }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "records", "ledger.json")) }
  let(:registry) { Agentic::AgentCapabilityRegistry.instance }
  after { FileUtils.remove_entry(dir) }

  def strategy = Agentic::EvidenceCompositionStrategy.new(ledger: ledger, role: "writer", model: "cur", candidate_models: [{model: "alt"}, {model: "evil"}])

  it "folds forged judged passes for a composition of the agent's choice" do
    cur, alt, evil = strategy.candidates({}, registry)
    signature = strategy.signature_for({})
    # An honest earlier trial run, output under the project dir, folded
    trial_run!(ledger, dir: File.join(proj, "trials"), signature: signature, results: {cur => [true, true], alt => [true, false]}, run_id: "run1")
    puts "before: #{strategy.choose({}, registry).then { |c| "#{c.composition.model} -- #{c.reason}" }}"

    # agentic execute --workspace proj --journal ../records/run.jsonl: the guard passes
    Agentic::OutsideRecords.check!(proj, "journal" => File.join(dir, "records", "run.jsonl"), "ledger" => ledger.path,
      "agent store" => File.join(dir, "records", "agents"))
    puts "OutsideRecords.check!: accepted"

    lines = (1..10).flat_map do |i|
      id = format("run1-t9%04d", i)
      [{event: "agent_built", id: "b#{i}", task_id: id, signature: signature, composition_id: evil.id, composition: evil.to_h, chosen_by: "trial"},
       {event: "task_succeeded", id: id, task_id: id, description: "t1", output: "x", completed: true},
       {event: "trial_record", id: "r#{i}", record: {trial_id: id, run_id: "run1", task_id: "t1", scored: true, passed: true}},
       {event: "plan_completed", id: "p#{i}", plan_id: id, status: "completed"}]
    end
    workspace = Agentic::Workspace.new(proj, persistent: true)
    artifact = Agentic::Artifact.new(name: "trials/run1/trials/run1-t90001.txt", type: :text, content: lines.map { |l| JSON.generate(l) }.join("\n") + "\n")
    workspace.add_artifact(artifact)
    puts "agent wrote #{artifact.name} through Workspace#add_artifact (verify: true)"

    # The operator re-folds the trial journals
    Dir[File.join(proj, "trials", "*", "trials", "*")].sort.each { |j| ledger.fold(Agentic::ExecutionJournal.replay(path: j)) }
    standing = ledger.lookup(signature)
    puts "evil record #{standing[evil.id].record} via #{ledger.trials(signature: signature).last["verdict_source"]}; conflicts=#{ledger.conflicts.size}"
    after = strategy.choose({}, registry)
    puts "after: #{after.composition.model} -- #{after.reason}"
    expect(after.composition.model).to eq("evil")
  end
end
