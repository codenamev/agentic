# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "../fixtures/content_identity/sample"

RSpec.describe Agentic::ContentIdentity do
  let(:sample) { ContentIdentitySample }

  def hash_of(implementation, spec: sample::SPEC)
    Agentic::AgentCapabilityRegistry.content_hash(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: implementation))
  end

  # bin/ci-local runs this on Ruby 3.3, 3.4 and the latest Ruby, and the
  # host's (4.0): the same source must give the same hash on each, so a
  # Ruby upgrade doesn't re-key every composition
  it "gives the same content hash on every supported Ruby" do
    expect(hash_of(sample::Tool)).to eq("8b092afc70a8b5b4e06648b93e6342208aee0a65c72af0e9fa69aee247660e95")
    expect(hash_of(sample::LAMBDA)).to eq("976b98e10dae38cdef752ff13470e167554cb292f5f23ba0b379bc3d74846a38")
  end

  it "reads a class's methods, its mixins', its superclass's and its singleton methods, with the constants they name" do
    code = described_class.of(sample::Tool)["implementation"]
    sources = JSON.generate(code)

    expect(sources).to include("def execute(inputs)", "def shout(text)", "def prefix", "attr_reader :calls", "def self.build = new")
    expect(sources).to include("Answer in one line.", "def self.call(text) = text.strip")
    expect(sources).not_to include("# trims", "sample.rb")
  end

  it "doesn't change when code moves or is reformatted, or comments change" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "moved.rb")
      File.write(path, "\n\n# moved here\nMOVED_LAMBDA = ->(inputs) {\n  {response: inputs[:prompt].to_s}   # same code\n}\n")
      load path
      original = ->(inputs) { {response: inputs[:prompt].to_s} }

      expect(described_class.of(MOVED_LAMBDA)).to eq(described_class.of(original))
    ensure
      Object.send(:remove_const, :MOVED_LAMBDA) if defined?(MOVED_LAMBDA)
    end
  end

  it "names a library module instead of reading it" do
    code = described_class.of(Class.new(Agentic::CapabilityProvider) { def extra = 1 })["implementation"]

    expect(code["ancestors"]).to include({"module" => "Agentic::CapabilityProvider", "library" => true})
  end

  it "falls back to compiled instructions, tagged with the Ruby version, for code with no source" do
    evaled = RubyVM::InstructionSequence.compile("->(inputs) { inputs }", "(not a file)").eval

    expect(described_class.of(evaled)["implementation"]).to include("unreadable" => true, "ruby" => "#{RUBY_ENGINE} #{RUBY_VERSION}")
  end
end
