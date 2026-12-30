# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "../support/ledger_helpers"

# Review 3, U2: three attempts that pause for a person (a tool call the model
# chose to make, e.g. on an injected instruction) open the health breaker on
# the APPROVED composition. Selection then runs a composition nobody approved
# or tried, and the breaker never closes on its own, because the approved
# composition is never run again.
RSpec.describe "review3 U2: untrusted pauses override an approval" do
  include LedgerHelpers
  let(:dir) { Dir.mktmpdir("r3u2") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:registry) { Agentic::AgentCapabilityRegistry.instance }
  after { FileUtils.remove_entry(dir) }

  def strategy = Agentic::EvidenceCompositionStrategy.new(ledger: ledger, role: "writer", model: "cur", candidate_models: [{model: "alt"}, {model: "alt2"}])

  def runtime_pause!(n, composition, signature)
    j = Agentic::ExecutionJournal.new(path: File.join(dir, "rt-#{n}.jsonl"))
    j.record(:agent_built, task_id: "task-#{n}", description: "d", signature: signature, composition_id: composition.id,
      composition: composition.to_h, chosen_by: "evidence", reason: "promoted")
    j.record(:task_failed, task_id: "task-#{n}", description: "d", completed: false, error: "approval needed for tool write_file",
      error_type: "Agentic::Errors::ToolInputRequiredError")
    j.record(:task_awaiting_human, task_id: "task-#{n}", description: "d", error_type: "Agentic::Errors::ToolInputRequiredError", message: "approve?")
    j.record(:plan_completed, plan_id: "p-#{n}", status: "partial")
    ledger.fold(Agentic::ExecutionJournal.replay(path: j.path))
  end

  it "runs an unapproved, untried composition" do
    cur, alt, _alt2 = strategy.candidates({}, registry)
    signature = strategy.signature_for({})
    plan, = trial_run!(ledger, dir: dir, signature: signature, results: {cur => [false] * 8, alt => [true] * 8})
    verdict = promote!(ledger, signature: signature, candidate: alt, current: cur, plan: plan)
    puts "verdict valid=#{verdict.valid} #{verdict.invalid_reasons.inspect}"
    approve!(ledger, signature: signature, candidate: alt)
    before = strategy.choose({}, registry)
    puts "approved: picks #{before.composition.model} (#{before.reason})"
    3.times { |n| runtime_pause!(n, alt, signature) }
    after = strategy.choose({}, registry)
    puts "after 3 pauses: picks #{after.composition.model} (#{after.reason})"
    puts "approval still recorded: #{ledger.approvals.size}; promotion still valid: #{!ledger.lookup(signature).promotion.nil?}"
    expect(after.composition.model).to eq("alt2")
  end
end
