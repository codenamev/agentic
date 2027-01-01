# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "../support/ledger_helpers"

RSpec.describe "review3 approvals and hosts" do
  include LedgerHelpers
  let(:dir) { Dir.mktmpdir("r3a") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:registry) { Agentic::AgentCapabilityRegistry.instance }
  after { FileUtils.remove_entry(dir) }

  def strategy = Agentic::EvidenceCompositionStrategy.new(ledger: ledger, role: "writer", model: "cur", candidate_models: [{model: "alt"}, {model: "alt2"}])

  it "U5: a newer promote of another candidate silently ends an approval" do
    cur, alt, alt2 = strategy.candidates({}, registry)
    sig = strategy.signature_for({})
    plan, ids = trial_run!(ledger, dir: dir, signature: sig, results: {cur => [false] * 8, alt => [true] * 8}, run_id: "run1")
    allow_judge!
    v1 = ledger.record_verdict(Agentic::Verdict.new(plan: plan.reference, outcome: "promote", signature: sig, candidate: alt.id, current: cur.id,
      trials: ids, validity: validity, judge: LedgerHelpers::JUDGE, model: model_identity(alt)))
    approve!(ledger, signature: sig, candidate: alt)
    puts "approved alt: promoted=#{ledger.lookup(sig).promoted_id == alt.id}"
    plan2, ids2 = trial_run!(ledger, dir: dir, signature: sig, results: {cur => [false] * 8, alt2 => [true] * 8}, run_id: "run2")
    v2 = ledger.record_verdict(Agentic::Verdict.new(plan: plan2.reference, outcome: "promote", signature: sig, candidate: alt2.id, current: cur.id,
      trials: ids2, validity: validity, judge: LedgerHelpers::JUDGE, model: model_identity(alt2)))
    st = ledger.lookup(sig)
    puts "v1 valid=#{v1.valid} v2 valid=#{v2.valid}; promoted now=#{st.promoted_id.inspect}; recommendation=#{st.recommendation.candidate == alt2.id ? "alt2" : "?"}"
    puts "alt's latest verdict is still v1 (valid, approved, unexpired): #{st.verdicts.select { _1.candidate == alt.id }.last.id == v1.id}"
    puts "pick: #{strategy.choose({}, registry).reason}"
    expect(st.promoted_id).to be_nil
  end

  it "X3 re-check: an unknown host is its own value" do
    _, alt, = strategy.candidates({}, registry)
    puts "candidate host: #{alt.host.inspect}"
    v = Agentic::Verdict.new(plan: {}, outcome: "promote", signature: "s", candidate: alt.id, current: "c", trials: [], validity: validity,
      judge: LedgerHelpers::JUDGE, model: {"candidate" => {"requested" => "alt", "host" => "https://api.openai.com/v1", "agentic" => Agentic::VERSION, "ruby_llm" => RubyLLM::VERSION}})
    nil_host = Agentic::Verdict.new(plan: {}, outcome: "promote", signature: "s", candidate: alt.id, current: "c", trials: [], validity: validity, judge: LedgerHelpers::JUDGE,
      model: {"candidate" => {"requested" => "alt", "agentic" => Agentic::VERSION, "ruby_llm" => RubyLLM::VERSION}})
    known = alt.class.new(model: "alt", host: "https://api.openai.com/v1")
    puts "verdict@openai vs unknown-host candidate: #{strategy.proved_on?(v, alt)}"
    puts "verdict w/o host vs openai-host candidate: #{strategy.proved_on?(nil_host, known)}"
    puts "verdict w/o host vs unknown-host candidate: #{strategy.proved_on?(nil_host, alt)}"
  end
end
