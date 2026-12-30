require "spec_helper"
require "tmpdir"
require "agentic/cli"
require_relative "../support/ledger_helpers"
RSpec.describe "r4 approvals" do
  include LedgerHelpers
  let(:dir) { Dir.mktmpdir("r4") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:sig) { "writer:summarize" }
  def comp(m) = Agentic::Composition.new(model: m, provider: "openai", host: "h")
  let(:cur) { comp("cur") }
  let(:x) { comp("x") }
  let(:y) { comp("y") }
  before { allow_judge! }
  after { Agentic.configuration.judges = []; Agentic.configuration.proof_limits = {} }
  def clock(offset) = allow(Time).to(receive(:now).and_wrap_original { |o| o.call + offset })
  def judged(cand, wins, outcome, validity_s: 30 * 86_400, judge: LedgerHelpers::JUDGE)
    plan, ids = trial_run!(ledger, dir: dir, signature: sig, results: {cur => [!wins] * 8, cand => [wins] * 8})
    v = ledger.record_verdict(Agentic::Verdict.new(plan: plan.reference, outcome: outcome, signature: sig, candidate: cand.id, current: cur.id, trials: ids,
      validity: {"expires_at" => (Time.now.utc + validity_s).iso8601}, judge: judge, model: model_identity(cand)))
    puts "   recorded #{outcome}: valid=#{v.valid} #{v.invalid_reasons.join("; ")}"
    v
  end
  def st = ledger.lookup(sig)
  def name(id) = {x.id => "X", y.id => "Y", cur.id => "CUR", nil => "none"}[id]
  def attempts(c, n, type: "Agentic::Errors::LlmServerError", at: Time.now, trial: false)
    j = Agentic::ExecutionJournal.new(path: File.join(dir, "#{SecureRandom.hex(4)}.jsonl"))
    n.times do |i|
      j.record(:agent_built, task_id: "t#{i}", signature: sig, composition_id: c.id, composition: c.to_h, chosen_by: "default", reason: "r")
      j.record(type ? :task_failed : :task_succeeded, {task_id: "t#{i}", description: "d", at: (at + i * 0.01).utc.iso8601(3)}.merge(type ? {error: "e", error_type: type} : {output: "ok"}))
    end
    j.record(:plan_completed, plan_id: SecureRandom.uuid, status: "completed")
    ledger.fold(Agentic::ExecutionJournal.replay(path: j.path))
  end
  it "a clock back" do
    judged(x, true, "promote"); ledger.approve(sig, x.id, by: "Ada")
    clock(-3600)
    judged(x, false, "reject")
    puts "A. after a valid reject recorded with clock 1h back: in force=#{name(st.promoted_id)} recommendation=#{name(st.recommendation&.candidate)}"
  end
  it "a2 approval clock back" do
    judged(x, true, "promote"); ledger.approve(sig, x.id, by: "Ada")
    judged(y, true, "promote")
    clock(-3600); ledger.approve(sig, y.id, by: "Bob")
    puts "A2. Bob approved Y after X (clock back 1h): runs #{name(st.promoted_id)}"
  end
  it "b resurrect" do
    judged(x, true, "promote"); ledger.approve(sig, x.id, by: "Ada")
    judged(y, true, "promote"); ledger.approve(sig, y.id, by: "Bob")
    puts "B. runs #{name(st.promoted_id)}"
    Agentic::CLI.start(["ledger", "approvals", "--path", ledger.path])
    judged(y, false, "reject")
    puts "B. after Y rejected: runs #{name(st.promoted_id)}"
  end
  it "c judges" do
    j2 = LedgerHelpers::JUDGE.merge("version" => "2")
    judged(x, true, "promote"); ledger.approve(sig, x.id, by: "Ada")
    Agentic.configuration.judges = [LedgerHelpers::JUDGE, j2]
    judged(x, false, "reject", judge: j2)
    puts "C. J2 rejects: #{name(st.promoted_id)}"
    Agentic.configuration.judges = [LedgerHelpers::JUDGE]
    puts "C. J2 delisted: #{name(st.promoted_id)}"
  end
  it "d breaker" do
    judged(x, true, "promote"); ledger.approve(sig, x.id, by: "Ada")
    attempts(x, 3, at: Time.now + 3600) # another machine, clock 1h fast
    attempts(x, 5, type: nil, at: Time.now)
    b = -> { st[x.id].breaker }
    puts "D. machine 1h ahead errs 3x, then 5 successes here: breaker=#{b.call.inspect}"
    clock(3600 + 800); puts "D. 73 min later: open=#{!b.call.nil?}"
    clock(3600 + 1000); puts "D. 77 min later: open=#{!b.call.nil?}"
  end
  it "e same ms" do
    judged(x, true, "promote")
    fixed = Time.now
    r = []
    20.times { ledger.approve(sig, x.id, by: "a") }
    puts "E. ties: approvals sorted stable? #{ledger.approvals.map { |a| a["id"] } == ledger.to_h["approvals"].keys}"
  end
end
