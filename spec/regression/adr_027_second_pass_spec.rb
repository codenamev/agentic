# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "agentic/cli"
require_relative "../support/ledger_helpers"
require_relative "../support/trials_helpers"

# Regression specs for the second adversarial pass on ADR-027 Phase 1
# (PR #174, "Second pass" in .architecture/reviews/adr-027-phase-1-adversarial.md
# and the notes in adr-027-phase-1/second-pass/). Each example is built from
# a reviewer's reproduction and failed on b5473aa.
#
# Where a fix added an API, the setup calls it only when it exists, so an
# example fails on b5473aa by its assertion, not by a missing method.
RSpec.describe "ADR-027 second pass" do
  include LedgerHelpers
  include TrialsHelpers

  let(:dir) { Dir.mktmpdir("adr027_second") }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:configuration) { offline_configuration }
  let(:spec_task) do
    Agentic::Task.new(description: "Add the numbers", input: {}, capabilities: ["summarize"],
      agent_spec: Agentic::AgentSpecification.new(name: "tester", description: "Adds", instructions: "Answer with a number."))
  end

  around do |example|
    @trial_dir = dir
    VCR.turned_off { example.run }
  ensure
    WebMock.reset!
    FileUtils.remove_entry(dir)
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

  def tasks(count = 20)
    (1..count).map { |i| {"id" => "t#{i}", "input" => "Task #{i}?", "assertions" => [{"type" => "contains", "value" => "ok"}]} }
  end

  # A verdict matrix over the runtime twin of spec_task: model a (current)
  # against model b (candidate)
  def twin_matrix(**extra)
    matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05},
      "base" => {"role" => "tester", "purpose" => "Adds", "instructions" => "Answer with a number.", "model" => "test-model",
                 "provider" => "openai", "settings" => {"temperature" => 0},
                 "capabilities" => [{"name" => "summarize", "version" => "1.0.0"}, {"name" => "text_generation", "version" => "1.0.0"}]},
      "factors" => [{"name" => "model", "levels" => [{"name" => "a"}, {"name" => "b", "model" => {"name" => "test-model-b", "provider" => "openai"}}]}],
      **extra)
  end

  # The trial runner's real verdict, folded: b passes every task, a none
  def run_trial(reply: ->(body) { (body["model"] == "test-model-b") ? "ok" : "no" }, **options)
    stub_model { |body| reply.call(body) }
    result = runner(suite: suite(tasks: tasks), matrix: twin_matrix, ledger: ledger, fold: true, **options).run
    allow_judge(result.verdict.judge)
    result
  end

  # Lists a judge in the configuration's allowlist, when there is one
  def allow_judge(identity)
    configuration.judges = [identity] if configuration.respond_to?(:judges=)
  end

  def runtime_choice
    provider = Agentic::AssemblingAgentProvider.new(Agentic::LlmConfig.new(model: "test-model", provider: :openai, temperature: 0),
      ledger: Agentic::CompositionLedger.new(path: ledger.path), candidate_models: [{model: "test-model-b", provider: "openai"}])
    provider.get_agent_for_task(spec_task).assembly
  end

  # The structural finding: selection acted on a promote verdict by itself
  describe "S1: recommend-only selection (ADR-027 Phase 2)" do
    it "doesn't run a promoted composition until a person approves its verdict" do
      result = run_trial
      expect(result.verdict).to have_attributes(valid: true, outcome: "promote")

      # Scores may still favour it (the trials are evidence), but the
      # verdict itself gives no promoted shortcut
      unapproved = runtime_choice
      expect(unapproved.reason).not_to include("promoted by verdict")
      expect(unapproved.reason).to include("not approved")

      ledger.approve(ledger.signatures.first, result.verdict.candidate, by: "Ada") if ledger.respond_to?(:approve)
      approved = runtime_choice
      expect(approved.composition.id).to eq(result.verdict.candidate)
      expect(approved.reason).to include("promoted by verdict #{result.verdict.id}")
    end

    it "refuses an approval no valid promote verdict backs, from the CLI too" do
      errors = StringIO.new
      $stderr = errors
      $stdout = StringIO.new
      begin
        Agentic::CLI.start(["ledger", "approve", "tester:summarize+text_generation", "abc123", "--by", "Ada", "--path", ledger.path])
      rescue SystemExit
        nil
      end
      expect(errors.string).to include("no valid, unexpired promote verdict recommends abc123")
    ensure
      $stderr = STDERR
      $stdout = STDOUT
    end
  end
end
