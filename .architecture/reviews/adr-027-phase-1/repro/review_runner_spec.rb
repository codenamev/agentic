# frozen_string_literal: true

require "spec_helper"
require_relative "support/trials_helpers"

RSpec.describe "systems review: runner vs runtime" do
  include TrialsHelpers

  around do |example|
    Dir.mktmpdir("agentic-trials") do |dir|
      @trial_dir = dir
      VCR.turned_off { example.run }
    end
  ensure
    WebMock.reset!
  end

  it "R8: the runner's verdict candidate id is never a runtime candidate id" do
    stub_model { "4 and 9" }
    ledger = Agentic::CompositionLedger.new(path: File.join(@trial_dir, "ledger.json"))
    m = matrix(:design => {"type" => "verdict"}, "decision" => {"min_gain" => 0.1, "alpha" => 0.05},
      "factors" => [{"name" => "model", "levels" => [{"name" => "a"}, {"name" => "b", "model" => "test-model-b"}]}])
    result = runner(matrix: m, ledger: ledger, fold: true).run
    sig = ledger.signatures.first
    trial_ids = ledger.lookup(sig).entries.keys

    llm = Agentic::LlmConfig.new(model: "test-model", provider: :openai, temperature: 0)
    spec = Agentic::AgentSpecification.new(name: "tester", description: "tester", instructions: "Answer with a number.")
    instructions = Agentic::Composition.digest(JSON.generate([spec.name, spec.description, spec.instructions]))
    strategy = Agentic::EvidenceCompositionStrategy.new(ledger: ledger, role: "tester", model: "test-model", provider: :openai,
      candidate_models: [{model: "test-model-b", provider: :openai}], instructions: instructions, settings: Agentic::Composition.settings_of(llm))
    runtime_ids = strategy.candidates({}, Agentic::AgentCapabilityRegistry.instance).map(&:id)
    puts "signature=#{sig} trial composition ids=#{trial_ids} verdict candidate=#{result.verdict.candidate}"
    puts "runtime candidate ids=#{runtime_ids} runtime signature=#{strategy.signature_for({})}"
    expect(runtime_ids & trial_ids).to be_empty
  end

  it "R9: two runs without --out in the same second share one directory and the second overwrites plan.json" do
    stub_model { "4 and 9" }
    r = -> {
      Agentic::Trials::Runner.new(suite: suite, matrix: matrix, configuration: offline_configuration, io: StringIO.new,
        seed: 7, repetitions: 1, budget: 10.0, underpowered: true)
    }
    Dir.chdir(@trial_dir) do
      allow(Time).to receive(:now).and_return(Time.utc(2026, 12, 28, 12, 0, 0))
      a = r.call.run
      b = r.call.run
      puts "dirs: #{a.dir} #{b.dir}; run ids #{a.run_id} #{b.run_id}; manifest run_id now #{JSON.parse(File.read(File.join(a.dir, "manifest.json")))["run_id"]}"
      expect(a.dir).to eq(b.dir)
    end
  end
end
