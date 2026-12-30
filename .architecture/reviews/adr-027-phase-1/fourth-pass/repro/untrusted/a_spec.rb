# frozen_string_literal: true
require "spec_helper"
require "tmpdir"
require "async"
require_relative "../support/ledger_helpers"
require_relative "../support/trials_helpers"
RSpec.describe "r4 selection" do
  include LedgerHelpers
  include TrialsHelpers
  let(:dir) { Dir.mktmpdir("r4") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:registry) { Agentic::AgentCapabilityRegistry.instance }
  let(:requirements) { {"summarize" => {importance: 1.0, version_constraint: nil}} }
  let(:signature) { "writer:summarize" }
  let(:strategy) { Agentic::EvidenceCompositionStrategy.new(ledger: ledger, role: "Writer", model: "model-a", provider: :openai, candidate_models: [{model: "model-b", provider: "openai"}]) }
  let(:default) { strategy.candidates(requirements, registry)[0] }
  let(:alt) { strategy.candidates(requirements, registry)[1] }
  before do
    registry.clear
    spec = Agentic::CapabilitySpecification.new(name: "summarize", description: "S", version: "1.0.0")
    registry.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: ->(_) { {} }))
  end
  def out(*a) = File.open(ENV.fetch("R4OUT"), "a") { |f| f.puts(*a) }
  def attempts(c, *lines, at: nil)
    path = File.join(dir, "run-#{SecureRandom.hex(4)}.jsonl")
    j = Agentic::ExecutionJournal.new(path: path)
    lines.each_with_index do |(e, f), i|
      j.record(:agent_built, task_id: "t#{i}", signature: signature, composition_id: c.id, composition: c.to_h, chosen_by: "default", reason: "r")
      j.record(e, {task_id: "t#{i}", description: "d", at: at.is_a?(Time) ? at.utc.iso8601(3) : at}.compact.merge(f))
    end
    j.record(:plan_completed, plan_id: SecureRandom.uuid, status: "completed")
    ledger.fold(Agentic::ExecutionJournal.replay(path: path))
  end
  def approve_alt!(reported: nil)
    plan, = trial_run!(ledger, dir: dir, signature: signature, results: {default => [false] * 8, alt => [true] * 8})
    promote!(ledger, signature: signature, candidate: alt, current: default, plan: plan, model: model_identity(alt, reported: reported))
    approve!(ledger, signature: signature, candidate: alt)
  end
  def pick = strategy.choose(requirements, registry)
  def show(label) = (c = pick; out "#{label}: runs #{(c.composition == alt) ? "APPROVED" : "default"} | #{c.reason[0, 260]}")
  def err(t, **x) = [:task_failed, {error: "e", error_type: t}.merge(x)]

  it "A1 one failure's alias model name ends approval" do
    out "== A1 (ledger level)"
    approve_alt!(reported: "model-b-2026-01-01")
    show "after approval"
    attempts(alt, [:task_succeeded, {output: "x", model: "model-b-2026-01-01"}]); show "after a success reporting the snapshot"
    attempts(alt, err("Agentic::Errors::LlmTimeoutError", model: "model-b")); show "after ONE timeout (model: configured alias)"
    ledger.reset_breaker(signature, alt.id, by: "Ada"); show "after reset-breaker"
    approve!(ledger, signature: signature, candidate: alt); show "after approving the verdict again"
    allow(Time).to receive(:now).and_return(Time.now + 86_400); show "a day later"
  end

  it "A2 same, end to end: real orchestrator, provider, journal, HTTP stub" do
    out "== A2 (end to end)"
    VCR.turned_off do
      mode = :ok
      sent = []
      stub_request(:post, TrialsHelpers::ENDPOINT).to_return do |request|
        b = JSON.parse(request.body); sent << b["model"]
        raise Faraday::TimeoutError, "Net::ReadTimeout" if mode == :timeout
        next({status: 400, headers: {"Content-Type" => "application/json"}, body: {error: {message: "bad input", type: "invalid_request_error"}}.to_json}) if mode == :bad
        {status: 200, headers: {"Content-Type" => "application/json"}, body: {id: "r", object: "response", model: "#{b["model"]}-2026-01-01", status: "completed",
          output: [{type: "message", id: "m", role: "assistant", content: [{type: "output_text", text: "ok"}]}], usage: {input_tokens: 1, output_tokens: 1, total_tokens: 2}}.to_json}
      end
      cfg = offline_configuration
      allow(Agentic).to receive(:configuration).and_return(cfg)
      llm = Agentic::LlmConfig.new(model: "model-a", provider: :openai)
      prov = Agentic::AssemblingAgentProvider.new(llm, ledger: ledger, candidate_models: [{model: "model-b", provider: "openai"}])
      mk = -> { Agentic::Task.new(description: "zzz", agent_spec: Agentic::AgentSpecification.new(name: "Writer", description: "w", instructions: "i")) }
      go = -> {
        j = Agentic::ExecutionJournal.new(path: File.join(dir, "e2e-#{SecureRandom.hex(3)}.jsonl"))
        o = Agentic::PlanOrchestrator.new(retry_policy: {max_retries: 0}, lifecycle_hooks: j.lifecycle_hooks(ledger: ledger))
        o.add_task(mk.call); allow_any_instance_of(Agentic::RetryHandler).to receive(:sleep)
        o.execute_plan(prov)
        ev = Agentic::ExecutionJournal.replay(path: j.path).events
        b = ev.find { |e| e[:event] == "agent_built" }
        f = ev.find { |e| %w[task_failed task_succeeded].include?(e[:event]) }
        [b, f]
      }
      b, = go.call
      sig = b[:signature]
      d = Agentic::Composition.from_h(b[:composition])
      st = prov.send(:strategy_for, mk.call)
      reqs = Agentic.agent_assembly_engine.analyze_requirements(mk.call)
      cand = st.candidates(reqs, Agentic.agent_assembly_engine.registry).find { |c| c.model == "model-b" }
      plan, ids = trial_run!(ledger, dir: dir, signature: sig, results: {d => [false] * 8, cand => [true] * 8})
      v = promote!(ledger, signature: sig, candidate: cand, current: d, plan: plan, trials: ids, model: model_identity(cand, reported: "model-b-2026-01-01"))
      out "verdict valid=#{v.valid} #{v.invalid_reasons}"
      approve!(ledger, signature: sig, candidate: cand)
      line = ->(l) { b, f = go.call; out "#{l}: ran #{b.dig(:composition, :model)} chosen_by=#{b[:chosen_by]} -> #{f[:event]} #{f[:error_type]} journaled model=#{f[:model]}\n     #{b[:reason][0, 200]}" }
      line.call("run 1"); line.call("run 2")
      mode = ENV["R4BAD"] ? :bad : :timeout; line.call("run 3 (#{mode})")
      mode = :ok; line.call("run 4 (provider healthy)"); line.call("run 5")
    end
  end

  it "B1 clock ahead / planted future at" do
    out "== B1 future timestamps"
    approve_alt!
    attempts(alt, *[err("Agentic::Errors::LlmServerError")] * 3, at: Time.now + 30 * 86_400)
    show "3 errors dated 30 days ahead"
    attempts(alt, [:task_succeeded, {output: "ok"}]); show "after a later success (now)"
    real = Time.now
    allow(Time).to receive(:now).and_return(real + 7 * 86_400); show "a week later"
  end
  it "B2 far-future success disables breaker" do
    out "== B2"
    approve_alt!
    attempts(alt, [:task_succeeded, {output: "ok"}], at: "2099-01-01T00:00:00.000Z")
    attempts(alt, *[err("Agentic::Errors::LlmServerError")] * 20)
    show "20 errors after one success dated 2099"
  end
  it "C malformed fields brick the slot" do
    [["at number", {at: 5}], ["error_type number", {error_type: 5}], ["at hash", {at: {"a" => 1}}]].each do |n, x|
      ledger.reset!
      approve_alt!
      begin
        attempts(alt, err("Agentic::Errors::LlmServerError"), err("Agentic::Errors::LlmServerError", **{environment: "network"}.merge(x)), err("Agentic::Errors::LlmServerError"))
        show "C #{n}"
      rescue => e
        out "C #{n}: choose raises #{e.class}: #{e.message[0, 100]}"
      end
    end
  end
end
