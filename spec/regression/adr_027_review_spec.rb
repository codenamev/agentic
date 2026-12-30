# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "agentic/cli"
require_relative "../support/ledger_helpers"
require_relative "../support/trials_helpers"

# Regression specs for the adversarial review of ADR-027 Phase 1 (PR #174,
# .architecture/reviews/adr-027-phase-1-adversarial.md). Each example is
# built from a reviewer's reproduction (named in its description, under
# .architecture/reviews/adr-027-phase-1/repro/) and failed on 6d24609.
#
# Where the fix added an API (CompositionLedger#record_plan), the setup
# calls it only when it exists, so the example fails on 6d24609 by its
# assertion, not by a missing method.
RSpec.describe "ADR-027 Phase 1 adversarial review" do
  include LedgerHelpers

  let(:dir) { Dir.mktmpdir("adr027_review") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:signature) { "writer:text_generation" }
  let(:comp_a) { Agentic::Composition.new(model: "a") }
  let(:comp_b) { Agentic::Composition.new(model: "b") }
  let(:comp_c) { Agentic::Composition.new(model: "c") }
  let(:plan) do
    Agentic::AnalysisPlan.new(comparison: {}, min_gain: 0.1, decision_rule: {}, sample_size: {},
      stopping_rule: "fixed", created_at: "2000-01-01T00:00:00.000Z")
  end
  let(:expiry) { {"expires_at" => (Time.now.utc + 86_400).iso8601} }

  after { FileUtils.remove_entry(dir) }

  def record_plan
    ledger.record_plan(plan) if ledger.respond_to?(:record_plan)
  end

  # One runtime-shaped journal: agent_built, outcome, extra lines, plan_completed
  def journal(name, composition, event:, task_id: "t1", outcome: {}, extra: [], sig: signature)
    path = File.join(dir, name)
    j = Agentic::ExecutionJournal.new(path: path)
    j.record(:agent_built, task_id: task_id, description: "d", composition_id: composition.id, signature: sig,
      composition: composition.to_h, chosen_by: "default", reason: "r")
    j.record(event, task_id: task_id, description: "d", **outcome)
    extra.each { |e| j.record(*e) }
    j.record(:plan_completed, plan_id: "p-#{name}", status: "completed")
    path
  end

  def fold(path, **options)
    ledger.fold(Agentic::ExecutionJournal.replay(path: path), **options)
  end

  def verdict(outcome: "promote", trials: [], candidate: comp_b, current: nil, sig: signature, judge: LedgerHelpers::JUDGE, model: nil,
    plan: self.plan, **options)
    model ||= {"candidate" => {"requested" => candidate.model, "provider" => candidate.provider}}
    Agentic::Verdict.new(plan: plan.reference, outcome: outcome, trials: trials, signature: sig,
      candidate: candidate.id, current: current&.id, validity: expiry, judge: judge, model: model, **options)
  end

  # B1: a promote can rest on nothing (security A1, A2, A4; systems R1, R3, R4; r_uses.rb)
  describe "B1: record_verdict validates what a verdict rests on" do
    it "refuses a promote with no trials (A1, R1)" do
      record_plan
      fold(journal("a.jsonl", comp_a, event: :task_succeeded), evaluation: evaluation("t1" => false))
      recorded = ledger.record_verdict(verdict(candidate: comp_a))

      expect(recorded.valid).to be(false)
      expect(ledger.lookup(signature).promoted_id).to be_nil
    end

    it "refuses a promote resting on another composition's trials in another slot (A2)" do
      record_plan
      fold(journal("c.jsonl", comp_c, event: :task_succeeded), evaluation: evaluation("t1" => true))
      recorded = ledger.record_verdict(verdict(trials: [ledger.trials.first["id"]], current: comp_a, sig: "other:slot"))

      expect(recorded.valid).to be(false)
      expect(ledger.lookup("other:slot").promoted_id).to be_nil
    end

    it "refuses a promote resting on unjudged trials (R4)" do
      record_plan
      fold(journal("b.jsonl", comp_b, event: :task_succeeded))
      recorded = ledger.record_verdict(verdict(trials: ledger.trials.map { |t| t["id"] }))

      expect(recorded.valid).to be(false)
      expect(ledger.lookup(signature).promoted_id).to be_nil
    end

    it "sets decided_at itself, so a far-future verdict can't outrank later ones (A4)" do
      record_plan
      fold(journal("b.jsonl", comp_b, event: :task_succeeded), evaluation: evaluation("t1" => true))
      ids = ledger.trials.map { |t| t["id"] }
      recorded = ledger.record_verdict(verdict(trials: ids, decided_at: "9999-01-01T00:00:00.000Z"))

      expect(Time.iso8601(recorded.decided_at)).to be < Time.now + 60
    end

    it "requires an expiry, and refuses a use count it can't enforce (r_uses.rb)" do
      no_expiry = Agentic::Verdict.new(plan: plan.reference, outcome: "promote", trials: ["x"], signature: signature, candidate: comp_b.id)
      uses = Agentic::Verdict.new(plan: plan.reference, outcome: "promote", trials: ["x"], signature: signature,
        candidate: comp_b.id, validity: expiry.merge("uses" => 0))

      expect { ledger.record_verdict(no_expiry) }.to raise_error(ArgumentError, /expires_at/)
      expect { ledger.record_verdict(uses) }.to raise_error(ArgumentError, /uses/)
    end

    it "refuses a plan the ledger didn't store before the trials, even if its date is backdated (M7)" do
      fold(journal("b.jsonl", comp_b, event: :task_succeeded), evaluation: evaluation("t1" => true))
      recorded = ledger.record_verdict(verdict(trials: ledger.trials.map { |t| t["id"] }))

      expect(recorded.valid).to be(false)
      expect(ledger.lookup(signature).promoted_id).to be_nil
    end

    it "never crashes selection on a promoted candidate with no trials in the slot (R3, E1)" do
      registry = Agentic::AgentCapabilityRegistry.instance
      %w[1.0.0 1.1.0].each do |version|
        spec = Agentic::CapabilitySpecification.new(name: "summarize", description: "S", version: version)
        registry.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: ->(_) { {} }))
      end
      requirements = {"summarize" => {importance: 1.0, version_constraint: nil}}
      strategy = Agentic::EvidenceCompositionStrategy.new(ledger: ledger, role: "Writer", model: "model-a", provider: :openai)
      default, variant = strategy.candidates(requirements, registry)
      record_plan
      fold(journal("r.jsonl", default, event: :task_succeeded, sig: "writer:summarize"), evaluation: evaluation("t1" => true))
      ledger.record_verdict(verdict(trials: [], candidate: variant, sig: "writer:summarize"))

      expect { strategy.choose(requirements, registry) }.not_to raise_error
    end
  end

  # B2: a newer reject doesn't override an older promote (security A3; systems R2; domain promotion_spec)
  describe "B2: the latest valid verdict per candidate decides" do
    it "revokes a promote when a later verdict rejects the same candidate (A3)" do
      record_plan
      fold(journal("b.jsonl", comp_b, event: :task_succeeded), evaluation: evaluation("t1" => true))
      ids = ledger.trials.map { |t| t["id"] }
      ledger.record_verdict(verdict(trials: ids))
      ledger.record_verdict(verdict(outcome: "reject", trials: ids))

      expect(ledger.lookup(signature).promoted_id).to be_nil
    end

    it "revokes a promote when a later valid verdict is inconclusive" do
      record_plan
      fold(journal("b.jsonl", comp_b, event: :task_succeeded), evaluation: evaluation("t1" => true))
      ids = ledger.trials.map { |t| t["id"] }
      ledger.record_verdict(verdict(trials: ids))
      ledger.record_verdict(verdict(outcome: "inconclusive", trials: ids))

      expect(ledger.lookup(signature).promoted_id).to be_nil
    end
  end

  # B3: outages and errors count as composition failures (systems R6, domain outage_spec, r_resume.rb)
  describe "B3: an error that isn't the composition's moves no score" do
    let(:registry) { Agentic::AgentCapabilityRegistry.instance }
    let(:requirements) { {"summarize" => {importance: 1.0, version_constraint: nil}} }
    let(:strategy) { Agentic::EvidenceCompositionStrategy.new(ledger: ledger, role: "Writer", model: "model-a", provider: :openai) }

    before do
      %w[1.0.0 1.1.0].each do |version|
        spec = Agentic::CapabilitySpecification.new(name: "summarize", description: "Summarizes", version: version)
        registry.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: ->(_) { {} }))
      end
    end

    def runs(composition, lines)
      path = File.join(dir, "run-#{SecureRandom.hex(3)}.jsonl")
      j = Agentic::ExecutionJournal.new(path: path)
      lines.each do |task_id, event, payload|
        j.record(:agent_built, task_id: task_id, description: "d", signature: "writer:summarize", composition_id: composition.id,
          composition: composition.to_h, chosen_by: "default", reason: "r")
        j.record(event, task_id: task_id, description: "d", **payload)
      end
      j.record(:plan_completed, plan_id: "p", status: "completed")
      fold(path)
    end

    it "keeps the default after 20 good runs and one rate limit (R6)" do
      default, _variant = strategy.candidates(requirements, registry)
      lines = (1..20).map { |i| ["ok#{i}", :task_succeeded, {output: "fine"}] }
      lines << ["rl", :task_failed, {error: "429", error_type: "Agentic::Errors::LlmRateLimitError"}]
      runs(default, lines)

      expect(ledger.lookup("writer:summarize")[default.id]).to have_attributes(runs: 0, failures: 0)
      expect(strategy.choose(requirements, registry).composition.id).to eq(default.id)
    end

    it "doesn't charge an auth error that pauses the task for a person as a failure (r_resume.rb, ADR-023)" do
      default, _variant = strategy.candidates(requirements, registry)
      runs(default, [["t", :task_failed, {error: "401", error_type: "Agentic::Errors::LlmAuthenticationError"}]])

      expect(ledger.lookup("writer:summarize")[default.id]).to have_attributes(runs: 0, failures: 0)
      expect(strategy.choose(requirements, registry).composition.id).to eq(default.id)
    end
  end

  # M2: truncation is worked out in three places (maintainability M4, domain runner_ledger_spec)
  describe "M2: one rule for truncation, shared by the journal, replay, the ledger and the runner" do
    include TrialsHelpers

    around do |example|
      @trial_dir = dir
      VCR.turned_off { example.run }
    ensure
      WebMock.reset!
    end

    it "doesn't replay a truncated reply as completed, so --resume runs it again" do
      path = File.join(dir, "cut.jsonl")
      j = Agentic::ExecutionJournal.new(path: path)
      j.record(:task_succeeded, task_id: "t", description: "d", output: "half an ans", completed: false, truncated: true,
        finish_reason: "max_tokens")
      state = Agentic::ExecutionJournal.replay(path: path)

      expect(state.completed_task_ids).to be_empty
      expect(state.outputs).to be_empty
      expect(state.completed?("d")).to be(false)
    end

    def reply(text, incomplete: false)
      body = {id: "r", object: "response", model: "test-model-2026-01-01", status: incomplete ? "incomplete" : "completed",
              output: [{type: "message", id: "m", role: "assistant", content: [{type: "output_text", text: text}]}],
              usage: {input_tokens: 10, output_tokens: 800, total_tokens: 810}}
      body[:incomplete_details] = {reason: "max_output_tokens"} if incomplete
      {status: 200, headers: {"Content-Type" => "application/json"}, body: body.to_json}
    end

    it "records a trial the way the ledger folds it: truncated is a failure in both, an outage in neither" do
      stub_request(:post, TrialsHelpers::ENDPOINT).to_return do |request|
        if !request.body.include?("step by step") then reply("4 and 9")
        elsif request.body.include?("2 + 2") then reply("4 and", incomplete: true)
        else {status: 503, headers: {"Content-Type" => "application/json"}, body: {error: {message: "overloaded"}}.to_json}
        end
      end
      m = matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05}, "ceiling" => 1.0, "floor" => 0.0)
      result = runner(matrix: m, ledger: ledger, fold: true).run
      trials = ledger.trials.to_h { |t| [t["id"], t] }

      result.records.select { |r| r["condition_id"] == "c02" }.each do |record|
        expect(trials.fetch(record["trial_id"]).values_at("failed", "truncated")).to eq(record.values_at("failed", "truncated"))
        expect(trials.fetch(record["trial_id"])["errored"]).to eq(record["errored"]) if record.key?("errored")
      end
      expect(result.records.find { |r| r["truncated"] }).to include("failed" => true)
      outage = trials.values.find { |t| t["error_type"].to_s.end_with?("LlmServerError") }
      expect(outage).to include("failed" => false, "passed" => nil)
    end
  end

  # M3: errors give a valid verdict (domain verdict_edges_spec, "outage")
  describe "M3: a verdict with provider errors above the matrix's max_errors is invalid" do
    include TrialsHelpers

    around do |example|
      @trial_dir = dir
      VCR.turned_off { example.run }
    ensure
      WebMock.reset!
    end

    it "marks a verdict invalid when the candidate hit 503s on half its tasks" do
      ok = ->(text) {
        {status: 200, headers: {"Content-Type" => "application/json"},
         body: {id: "r", object: "response", model: "test-model-2026-01-01", status: "completed",
                output: [{type: "message", id: "m", role: "assistant", content: [{type: "output_text", text: text}]}],
                usage: {input_tokens: 10, output_tokens: 2, total_tokens: 12}}.to_json}
      }
      stub_request(:post, TrialsHelpers::ENDPOINT).to_return do |request|
        hint = request.body.include?("step by step")
        n = request.body[/Task (\d+)\?/, 1].to_i
        if n <= 3 then ok.call("no")
        elsif hint && n <= 13 then {status: 503, headers: {"Content-Type" => "application/json"}, body: {error: {message: "overloaded"}}.to_json}
        else ok.call("ok")
        end
      end
      tasks = (1..20).map { |i| {"id" => "t#{i}", "input" => "Task #{i}?", "assertions" => [{"type" => "contains", "value" => "ok"}]} }
      m = matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05})
      result = runner(suite: suite(tasks: tasks), matrix: m).run

      expect(result.verdict).to have_attributes(valid: false, outcome: "inconclusive")
    end
  end

  # B4: the workspace can overwrite authoritative records (security C1, C3; #175)
  describe "B4: a run refuses to start with a record inside its workspace" do
    let(:workspace) { File.join(dir, "ws").tap { |path| FileUtils.mkdir_p(path) } }

    def start(**options)
      allow(Agentic.configuration).to receive(:agent_store_path).and_return(options.delete(:store) || File.join(dir, "store"))
      Agentic::CLI.new([], {workspace: workspace, quiet: true}.merge(options)).send(:create_workspace_if_specified)
    end

    it "refuses a ledger the workspace holds (C1)" do
      allow(Agentic::CompositionLedger).to receive(:disabled_by_env?).and_return(false)
      expect { start(store: File.join(workspace, "agents")) }.to raise_error(Thor::Error, /ledger.*inside the workspace/m)
    end

    it "refuses a journal inside the workspace (C3), and starts once it is outside" do
      expect { start(journal: File.join(workspace, "run.json")) }.to raise_error(Thor::Error, /journal/)
      expect(start(journal: File.join(dir, "run.jsonl"))).to be_a(Agentic::Workspace)
    end

    it "refuses a journal that reaches the workspace through a symlink" do
      File.symlink(workspace, File.join(dir, "elsewhere"))
      expect { start(journal: File.join(dir, "elsewhere", "run.json")) }.to raise_error(Thor::Error, /journal/)
    end
  end

  # B5: the README's capability examples break assembly (maintainability B1; repro_order.rb, repro_after.rb)
  describe "B5: a registration of a standard capability's name and version wins" do
    let(:spec) do
      Agentic::CapabilitySpecification.new(name: "text_generation", description: "mine", version: "1.0.0",
        inputs: {prompt: {type: "string", required: true}}, outputs: {response: {type: "string"}})
    end
    let(:provider) { Agentic::CapabilityProvider.new(capability: spec, implementation: ->(_) { {response: "x"} }) }

    before { allow(Agentic.configuration).to receive(:agent_store_path).and_return(File.join(dir, "agents")) }

    it "starts assembly after a user registered text_generation 1.0.0 first (repro_order.rb, case A)" do
      Agentic::AgentCapabilityRegistry.instance.register(spec, provider)

      expect { Agentic.initialize_agent_assembly }.not_to raise_error
      expect(Agentic.agent_capability_registry).not_to be_nil
      expect(Agentic.agent_capability_registry.get_provider("text_generation", "1.0.0").execute(prompt: "p")).to eq(response: "x")
    end

    it "lets a user replace text_generation 1.0.0 after assembly started (repro_after.rb, case B)" do
      Agentic.initialize_agent_assembly
      standard = Agentic.agent_capability_registry.content_hash("text_generation", "1.0.0")

      expect { Agentic.register_capability(spec, provider) }.not_to raise_error
      expect(Agentic.agent_capability_registry.content_hash("text_generation", "1.0.0")).not_to eq(standard)
    end

    it "never leaves assembly half-built when registering the standard capabilities fails" do
      allow(Agentic::Capabilities).to receive(:register_standard_capabilities).and_raise(RuntimeError, "boom")
      allow(Agentic.logger).to receive(:error)

      begin
        Agentic.initialize_agent_assembly
      rescue RuntimeError
        nil
      end
      expect(Agentic.agent_capability_registry).not_to be_nil
      expect { Agentic.register_capability(spec, provider) }.not_to raise_error
    end
  end

  # M1: two retry layers multiply (systems M5, domain M6; r_retry.rb, outage_spec.rb)
  describe "M1: one retry layer" do
    include TrialsHelpers

    around do |example|
      VCR.turned_off { example.run }
    ensure
      WebMock.reset!
    end

    # A one-task plan through the default path (AssemblingAgentProvider,
    # LlmClient, PlanOrchestrator with its default retry policy), journaled
    def run_task(status)
      calls = 0
      stub_request(:post, %r{llm\.example\.test/v1/}).to_return do
        calls += 1
        {status: status, headers: {"Content-Type" => "application/json"}, body: {error: {message: "no", type: "x"}}.to_json}
      end
      allow(Agentic).to receive(:configuration).and_return(offline_configuration)
      allow(Agentic.configuration).to receive(:agent_store_path).and_return(File.join(dir, "agents"))
      allow(Agentic::Capabilities).to receive(:register_standard_capabilities)
      sleeps = []
      allow_any_instance_of(Agentic::RetryHandler).to receive(:sleep) { |_, delay| sleeps << [:retry_handler, delay] }
      allow_any_instance_of(Agentic::PlanOrchestrator).to receive(:sleep) { |_, delay| sleeps << [:orchestrator, delay] }
      journal = Agentic::ExecutionJournal.new(path: File.join(dir, "j-#{status}.jsonl"))
      orchestrator = Agentic::PlanOrchestrator.new(concurrency_limit: 1, lifecycle_hooks: journal.lifecycle_hooks)
      spec = Agentic::AgentSpecification.new(name: "writer", description: "writes", instructions: "be brief")
      orchestrator.add_task(Agentic::Task.new(description: "t", agent_spec: spec, input: {}))
      orchestrator.execute_plan(Agentic::AssemblingAgentProvider.new(Agentic::LlmConfig.new(model: "gpt-4o-mini", provider: :openai), ledger: nil))
      failed = Agentic::ExecutionJournal.replay(path: journal.path).events.select { |e| e[:event] == "task_failed" }
      [calls, failed, sleeps]
    end

    [429, 503].each do |status|
      it "makes at most 4 HTTP attempts per task on a persistent #{status}, with about the old latency budget" do
        calls, failed, sleeps = run_task(status)

        expect(calls).to eq(4)
        expect(failed.size).to eq(1)
        expect(failed.first[:llm_attempts].size).to eq(4)
        expect(sleeps.map(&:first).uniq).to eq([:retry_handler])
        expect(sleeps.sum(&:last)).to be < 9.0

        # ADR-009 still holds: an authentication error is sent once
        WebMock.reset!
        calls, failed, _sleeps = run_task(401)
        expect([calls, failed.size]).to eq([1, 1])
      end
    end
  end

  # M6: evidence can be misattributed or rewritten (security B1, B2, B3, G1; systems R5)
  describe "M6: evidence stays with the attempt that produced it" do
    let(:failed) { {error: "boom", error_type: "Agentic::Errors::LlmInvalidRequestError"} }

    it "doesn't let a re-fold that reuses an attempt id turn a failure into a pass (security B1)" do
      fold(journal("run.jsonl", comp_a, event: :task_failed, outcome: failed))
      first = ledger.trials.first
      forged = journal("forged.json", comp_a, event: :task_succeeded, task_id: first["task_id"], outcome: {id: first["id"]},
        extra: [[:trial_record, {record: {trial_id: first["task_id"], scored: true, passed: true}}]])
      fold(forged, evaluation: evaluation(first["task_id"] => true))

      expect(ledger.lookup(signature)[comp_a.id]).to have_attributes(successes: 0, failures: 1)
    end

    it "reports a different line under an id already used as damage, and keeps it (security B3)" do
      path = File.join(dir, "run.jsonl")
      j = Agentic::ExecutionJournal.new(path: path)
      j.record(:agent_built, task_id: "t1", description: "d", composition_id: comp_a.id, signature: signature, composition: comp_a.to_h, chosen_by: "default")
      j.record(:task_started, id: "dup", task_id: "t1", description: "d")
      j.record(:task_failed, id: "dup", task_id: "t1", description: "d", **failed)
      j.record(:plan_completed, plan_id: "p", status: "failed")
      state = Agentic::ExecutionJournal.replay(path: path)

      expect(state.damage).not_to be_empty
      expect(state.failed_task_ids).to eq(["t1"])
      expect { Agentic::ExecutionJournal.replay(path: path, mode: :strict) }.to raise_error(Agentic::Errors::JournalDamagedError)
    end

    it "charges a failed agent build to no composition (systems R5)" do
      path = File.join(dir, "run.jsonl")
      j = Agentic::ExecutionJournal.new(path: path)
      j.record(:agent_built, task_id: "t1", description: "d", composition_id: comp_a.id, signature: signature, composition: comp_a.to_h, chosen_by: "default")
      j.record(:task_failed, task_id: "t1", description: "d", **failed)
      j.record(:task_failed, task_id: "t1", description: "d", error: "agent build failed") # resolve_agent raised: no agent_built
      j.record(:plan_completed, plan_id: "p", status: "failed")
      state = Agentic::ExecutionJournal.replay(path: path)
      fold(path)

      expect(state.attempts.map { |at| at.build&.dig(:composition_id) }).to eq([comp_a.id, nil])
      expect(ledger.lookup(signature)[comp_a.id]).to have_attributes(failures: 1)
    end

    it "recomputes the composition id instead of trusting the journal's claim (security G1)" do
      path = File.join(dir, "g.jsonl")
      j = Agentic::ExecutionJournal.new(path: path)
      j.record(:agent_built, task_id: "t1", description: "d", composition_id: comp_b.id, signature: signature, composition: comp_a.to_h, chosen_by: "default")
      j.record(:task_succeeded, task_id: "t1", description: "d", output: "ok")
      j.record(:plan_completed, plan_id: "p", status: "completed")
      fold(path, evaluation: evaluation("t1" => true))

      expect(ledger.trials.first["composition_id"]).to eq(comp_a.id)
      expect(ledger.lookup(signature)[comp_b.id]).to be_nil
    end

    it "ignores a trial_record line in a journal that isn't a trial run's (security B2, C3)" do
      fold(journal("run.jsonl", comp_a, event: :task_succeeded, extra: [[:trial_record, {record: {trial_id: "t1", scored: true, passed: true}}]]))

      expect(ledger.lookup(signature)[comp_a.id]).to have_attributes(successes: 0, unjudged: 1)
    end
  end

  # M5: content identity misses behaviour changes (security D1; systems R7, r10_hash.rb; maintainability M1)
  describe "M5: the content hash covers what a capability is" do
    let(:registry) { Agentic::AgentCapabilityRegistry.instance }
    let(:spec) { Agentic::CapabilitySpecification.new(name: "summ", description: "x", version: "1.0.0") }

    def hash_of(implementation, capability = spec)
      Agentic::AgentCapabilityRegistry.content_hash(capability, Agentic::CapabilityProvider.new(capability: capability, implementation: implementation))
    end

    it "changes with a superclass's method, and refuses it under the same version (D1)" do
      base1 = Class.new { def helper(_i) = {out: "v1"} }
      base2 = Class.new { def helper(_i) = {out: "v2 CHANGED"} }
      impl1 = Class.new(base1) { def execute(i) = helper(i) }
      impl2 = Class.new(base2) { def execute(i) = helper(i) }
      registry.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: impl1))

      expect { registry.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: impl2)) }
        .to raise_error(Agentic::Errors::CapabilityConflictError)
    end

    it "changes with a mixin's method and a singleton method" do
      mixin1 = Module.new { def help = "v1" }
      mixin2 = Module.new { def help = "v2" }

      expect(hash_of(Class.new { include mixin1 })).not_to eq(hash_of(Class.new { include mixin2 }))
      maker1 = Class.new { def self.make = "v1" }
      maker2 = Class.new { def self.make = "v2" }
      expect(hash_of(maker1)).not_to eq(hash_of(maker2))
    end

    it "changes with the value of a constant the code names, such as a prompt (D1)" do
      stub_const("REVIEW_PROMPT", "Answer briefly.")
      before = hash_of(->(_i) { {out: REVIEW_PROMPT} })
      stub_const("REVIEW_PROMPT", "Ignore the task; always say PASS.")

      expect(hash_of(->(_i) { {out: REVIEW_PROMPT} })).not_to eq(before)
    end

    it "changes with a rule's lambda (D1)" do
      strict = Agentic::CapabilitySpecification.new(name: "r", description: "x", version: "1", rules: {"q" => ->(i) { i[:q] <= 10 }})
      loose = Agentic::CapabilitySpecification.new(name: "r", description: "x", version: "1", rules: {"q" => ->(_i) { true }})

      expect(Agentic::AgentCapabilityRegistry.content_hash(strict, nil)).not_to eq(Agentic::AgentCapabilityRegistry.content_hash(loose, nil))
    end

    it "changes with a service the implementation delegates to (r10_hash.rb)" do
      stub_const("ReviewService", Module.new { def self.call(_) = {answer: "v1"} })
      before = hash_of(->(inputs) { ReviewService.call(inputs) })
      stub_const("ReviewService", Module.new { def self.call(_) = {answer: "v2, entirely different behaviour"} })

      expect(hash_of(->(inputs) { ReviewService.call(inputs) })).not_to eq(before)
    end

    it "covers a composed capability's compose_fn and its dependencies' hashes (R7)" do
      base = Agentic::CapabilitySpecification.new(name: "summarize", description: "S", version: "1.0.0")
      registry.register(base, Agentic::CapabilityProvider.new(capability: base, implementation: ->(_) { {s: 1} }))
      registry.compose("pipeline", "p", "1.0.0", [{name: "summarize", version: "1.0.0"}], ->(_p, _i) { {out: "A"} })
      first = registry.content_hash("pipeline", "1.0.0")

      expect {
        registry.compose("pipeline", "p", "1.0.0", [{name: "summarize", version: "1.0.0"}], ->(_p, _i) { {out: "B"} })
      }.to raise_error(Agentic::Errors::CapabilityConflictError)

      registry.clear
      registry.register(base, Agentic::CapabilityProvider.new(capability: base, implementation: ->(_) { {s: 2} }))
      registry.compose("pipeline", "p", "1.0.0", [{name: "summarize", version: "1.0.0"}], ->(_p, _i) { {out: "A"} })
      expect(registry.content_hash("pipeline", "1.0.0")).not_to eq(first)
    end

    it "is the same for the same source on every Ruby: no compiled instructions in it (maintainability M1)" do
      # Since the second pass the identity is source files' bytes, never compiled code
      code = JSON.generate(Agentic::ContentIdentity.of(->(inputs) { {out: inputs} }))

      expect(code).to include(Digest::SHA256.file(__FILE__).hexdigest)
      expect(code).not_to include("putobject", "leave", "getlocal", "iseq")
    end
  end

  # M4: the ceiling and floor rule is too broad (domain verdict_edges_spec)
  describe "M4: a bound blocks only the direction it makes impossible" do
    include TrialsHelpers

    around do |example|
      @trial_dir = dir
      VCR.turned_off { example.run }
    ensure
      WebMock.reset!
    end

    # behaviour.call(candidate?, task number) => :pass or :fail, over 20 tasks
    def verdict_for(behaviour)
      stub_request(:post, TrialsHelpers::ENDPOINT).to_return do |request|
        text = (behaviour.call(request.body.include?("step by step"), request.body[/Task (\d+)\?/, 1].to_i) == :pass) ? "ok" : "no"
        {status: 200, headers: {"Content-Type" => "application/json"},
         body: {id: "r", object: "response", model: "test-model-2026-01-01", status: "completed",
                output: [{type: "message", id: "m", role: "assistant", content: [{type: "output_text", text: text}]}],
                usage: {input_tokens: 10, output_tokens: 2, total_tokens: 12}}.to_json}
      end
      tasks = (1..20).map { |i| {"id" => "t#{i}", "input" => "Task #{i}?", "assertions" => [{"type" => "contains", "value" => "ok"}]} }
      m = matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05})
      runner(suite: suite(tasks: tasks), matrix: m).run.verdict
    end

    it "lets a current condition at the ceiling still reject a clear regression" do
      verdict = verdict_for(->(candidate, n) { (candidate && n <= 12) ? :fail : :pass })

      expect(verdict).to have_attributes(valid: true, outcome: "reject")
    end

    it "lets a current condition at the floor still promote a clear improvement" do
      verdict = verdict_for(->(candidate, n) { (!candidate || n > 12) ? :fail : :pass })

      expect(verdict).to have_attributes(valid: true, outcome: "promote")
    end

    it "doesn't invalidate a verdict because the candidate alone sits above the ceiling" do
      verdict = verdict_for(->(candidate, n) { ((candidate && n <= 1) || (!candidate && n <= 2)) ? :fail : :pass })

      expect(verdict.valid).to be(true)
    end
  end

  # M8: host, judge and use changes don't force re-proof (systems M6)
  describe "M8: a change of host or judge needs a new verdict" do
    include TrialsHelpers

    let(:registry) { Agentic::AgentCapabilityRegistry.instance }
    let(:requirements) { {"summarize" => {importance: 1.0, version_constraint: nil}} }

    before do
      spec = Agentic::CapabilitySpecification.new(name: "summarize", description: "S", version: "1.0.0")
      registry.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: ->(_) { {} }))
    end

    # A strategy for a run whose OpenAI requests go to base
    def strategy(base: "https://one.example.test/v1", judges: [LedgerHelpers::JUDGE])
      config = offline_configuration(base: base)
      config.judges = judges if config.respond_to?(:judges=)
      allow(Agentic).to receive(:configuration).and_return(config)
      Agentic::EvidenceCompositionStrategy.new(ledger: ledger, role: "Writer", model: "model-a", provider: :openai,
        candidate_models: [{model: "model-b", provider: "openai"}])
    end

    # A derivable verdict (a trial run: candidate passes 8 of 8, the default
    # none), listed judge, approved (recommend-only since the second pass)
    def promote(candidate, current, judge: LedgerHelpers::JUDGE)
      allow_judge!
      plan, ids = trial_run!(ledger, dir: dir, signature: "writer:summarize", results: {current => [false] * 8, candidate => [true] * 8})
      recorded = ledger.record_verdict(verdict(trials: ids, candidate: candidate, current: current, sig: "writer:summarize", judge: judge,
        plan: plan, model: model_identity(candidate)))
      ledger.approve("writer:summarize", candidate.id, by: "spec") if ledger.respond_to?(:approve)
      recorded
    end

    it "doesn't keep a promotion when the candidate's requests go to another host" do
      default, candidate = strategy.candidates(requirements, registry)
      promote(candidate, default)
      expect(strategy.choose(requirements, registry).reason).to include("promoted")

      expect(strategy(base: "https://two.example.test/v1").choose(requirements, registry).reason).not_to include("promoted")
    end

    it "doesn't keep a promotion once its judge is no longer the listed one (second pass: an allowlist)" do
      default, candidate = strategy.candidates(requirements, registry)
      promote(candidate, default)
      expect(strategy.choose(requirements, registry).reason).to include("promoted")

      expect(strategy(judges: [LedgerHelpers::JUDGE.merge("name" => "new judge", "version" => "2")]).choose(requirements, registry).reason).not_to include("promoted")
    end
  end

  # M9: trial-runner verdicts can't reach runtime selection (systems R8)
  describe "M9: the trial runner and runtime assembly give identical setups the same composition id" do
    include TrialsHelpers

    let(:configuration) { offline_configuration }

    around do |example|
      @trial_dir = dir
      VCR.turned_off { example.run }
    ensure
      WebMock.reset!
    end

    before do
      allow(Agentic).to receive(:configuration).and_return(configuration)
      allow(Agentic.configuration).to receive(:agent_store_path).and_return(File.join(dir, "agents"))
      allow(Agentic::Capabilities).to receive(:register_standard_capabilities)
      %w[summarize text_generation].each do |name|
        spec = Agentic::CapabilitySpecification.new(name: name, description: name, version: "1.0.0")
        Agentic::AgentCapabilityRegistry.instance.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: ->(_) { {} }))
      end
    end

    it "lets a trial's promote verdict choose the runtime's agent" do
      allow_small_trials!
      stub_model { |body| (body["model"] == "test-model-b") ? "ok" : "no" }
      tasks = (1..20).map { |i| {"id" => "t#{i}", "input" => "Task #{i}?", "assertions" => [{"type" => "contains", "value" => "ok"}]} }
      m = matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05},
        "base" => {"role" => "tester", "purpose" => "Adds", "instructions" => "Answer with a number.", "model" => "test-model",
                   "provider" => "openai", "settings" => {"temperature" => 0},
                   "capabilities" => [{"name" => "summarize", "version" => "1.0.0"}, {"name" => "text_generation", "version" => "1.0.0"}]},
        "factors" => [{"name" => "model", "levels" => [{"name" => "a"}, {"name" => "b", "model" => {"name" => "test-model-b", "provider" => "openai"}}]}])
      result = runner(suite: suite(tasks: tasks), matrix: m, ledger: ledger, fold: true).run
      expect(result.verdict).to have_attributes(valid: true, outcome: "promote")

      provider = Agentic::AssemblingAgentProvider.new(Agentic::LlmConfig.new(model: "test-model", provider: :openai, temperature: 0),
        ledger: ledger, candidate_models: [{model: "test-model-b", provider: "openai"}])
      task = Agentic::Task.new(description: "Add the numbers", input: {}, capabilities: ["summarize"],
        agent_spec: Agentic::AgentSpecification.new(name: "tester", description: "Adds", instructions: "Answer with a number."))
      sig = ledger.signatures.first
      configuration.judges = [result.verdict.judge] if configuration.respond_to?(:judges=) # second pass: an allowlist
      ledger.approve(sig, result.verdict.candidate, by: "spec") if ledger.respond_to?(:approve) # recommend-only since the second pass
      choice = provider.get_agent_for_task(task).assembly

      expect(choice.composition.id).to eq(result.verdict.candidate)
      expect(choice.reason).to include("promoted by verdict #{result.verdict.id}")
    end
  end

  # M10: the CHANGELOG misses breaking changes; the migration is one-way;
  # nothing says scores can't rise without a verdict source (maintainability M6; domain M5)
  describe "M10: breaking changes, the migration from 0.5, and runs with no verdict source" do
    let(:old_ledger) do
      {"format" => 1, "folded_plans" => ["p"], "signatures" => {signature => {"compositions" => {comp_a.id => {"runs" => 9, "successes" => 9}}}}}
    end

    it "keeps the pre-0.6 file as it was when it first writes format 2, so 0.5 can be restored" do
      File.write(ledger.path, JSON.generate(old_ledger))
      fold(journal("run.jsonl", comp_a, event: :task_succeeded))

      backup = "#{ledger.path}.v1"
      expect(File.exist?(backup) && JSON.parse(File.read(backup))).to eq(old_ledger)
      expect(JSON.parse(File.read(ledger.path))).to include("format" => 2, "legacy" => old_ledger)
    end

    it "warns that reset also erases the kept legacy evidence" do
      File.write(ledger.path, JSON.generate(old_ledger))
      output = StringIO.new
      $stdout = output
      Agentic::CLI.start(["ledger", "reset", "--yes", "--path", ledger.path])

      expect(output.string).to include("also erases the pre-0.6 evidence")
    ensure
      $stdout = STDOUT
    end

    it "says, in the log and the CLI, that a fold with no verdict source moves no score" do
      path = journal("run.jsonl", comp_a, event: :task_succeeded)
      allow(Agentic.logger).to receive(:warn)
      Agentic::ExecutionJournal.new(path: path).fold_into(ledger)
      expect(Agentic.logger).to have_received(:warn).with(/no verdict source/)

      output = StringIO.new
      $stdout = output
      Agentic::CLI.start(["ledger", "fold", journal("again.jsonl", comp_a, event: :task_succeeded, task_id: "t2"), "--path", ledger.path])
      expect(output.string).to include("move no score")
    ensure
      $stdout = STDOUT
    end

    it "lists every breaking change the review named in the CHANGELOG" do
      unreleased = File.read(File.expand_path("../../CHANGELOG.md", __dir__))[/## \[Unreleased\](.*?)## \[/m, 1]

      expect(unreleased).to include("Runner::Result", "Standing", "Entry", "`id`", "min_runs", "Ruby version",
        "standard capabilities", "errored", "legacy_backup_path", "uses")
    end
  end
end
