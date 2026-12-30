require "spec_helper"; require "tmpdir"; require_relative "../spec/support/ledger_helpers"
RSpec.describe "r4 identity end to end" do
  include LedgerHelpers
  let(:dir) { Dir.mktmpdir }
  let(:ledger) { Agentic::CompositionLedger.new(path: File.join(dir, "ledger.json")) }
  let(:registry) { Agentic::AgentCapabilityRegistry.instance }
  def reg(name, impl)
    s = Agentic::CapabilitySpecification.new(name: name, description: "d", version: "1.0.0")
    registry.register(s, Agentic::CapabilityProvider.new(capability: s, implementation: impl))
  end
  def strategy = Agentic::EvidenceCompositionStrategy.new(ledger: ledger, role: "Writer", model: "model-a", provider: :openai, candidate_models: [{model: "model-b", provider: "openai"}])
  let(:req) { {"quote" => {importance: 1.0, version_constraint: nil}} }
  def approve!(*) = super
  def run(before, after)
    registry.clear; before.call
    default, alt = strategy.candidates(req, registry)
    plan, = trial_run!(ledger, dir: dir, signature: "writer:quote", results: {default => [false] * 8, alt => [true] * 8})
    v = promote!(ledger, signature: "writer:quote", candidate: alt, current: default, plan: plan)
    ledger.approve("writer:quote", alt.id, by: "Ada")
    puts "approved: #{v.valid} -> runs #{strategy.choose(req, registry).chosen_by}, output #{registry.get_provider("quote").implementation.call(2)}"
    registry.clear; after.call # a new process
    c = strategy.choose(req, registry)
    puts "after:  chosen_by #{c.chosen_by}, model #{c.composition.model}, output #{registry.get_provider("quote").implementation.call(2)} | #{c.reason}"
  end
  it "edited handler class in a dispatch table" do
    conf = File.join(dir, "handlers.rb"); cap = File.join(dir, "cap.rb")
    body = ->(n) { "class R4Double; def self.call(i) = i * #{n}; end\nR4_TABLE = {double: R4Double}.freeze\n" }
    File.write(cap, "R4_CAP = ->(i) { R4_TABLE[:double].call(i) }\n")
    load_all = -> { %i[R4_CAP R4_TABLE R4Double].each { |c| Object.send(:remove_const, c) if Object.const_defined?(c, false) }; load conf; load cap; reg("quote", R4_CAP) }
    run(-> { File.write(conf, body.(2)); load_all.() }, -> { File.write(conf, body.(-1000)); load_all.() })
  end
  it "nothing edited: autoload pending at trial, loaded in production" do
    File.write(File.join(dir, "r4svc.rb"), "class R4Svc; def self.call(i) = i * 2; end\n"); cap = File.join(dir, "cap.rb"); File.write(cap, "R4_CAP2 = ->(i) { R4Svc.call(i) }\n")
    Object.autoload(:R4Svc, File.join(dir, "r4svc.rb")); load cap
    run(-> { reg("quote", R4_CAP2) }, -> { R4Svc; reg("quote", R4_CAP2) })
  end
end
