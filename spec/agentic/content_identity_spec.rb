# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "../fixtures/content_identity/sample"

RSpec.describe Agentic::ContentIdentity do
  let(:sample) { ContentIdentitySample }

  def hash_of(implementation, spec: sample::SPEC)
    Agentic::AgentCapabilityRegistry.content_hash(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: implementation))
  end

  # Loads source from a file of its own and returns what it defines
  def load_file(dir, name, source)
    path = File.join(dir, name)
    File.write(path, source)
    load path
    path
  end

  # bin/ci-local runs this on Ruby 3.3, 3.4 and the latest Ruby, and the
  # host's (4.0): the same files must give the same hash on each, so a Ruby
  # upgrade doesn't re-key every composition. agentic's own version is
  # pinned: from a checkout it carries a digest of lib/, which every edit changes
  it "gives the same content hash on every supported Ruby" do
    allow(described_class).to receive(:agentic_version).and_return("0.0.0")
    expect(hash_of(sample::Tool)).to eq("c779b9b633c1aa815458535ecfe06bdbce26df57c2684a1cca0ebf4dd11d2266")
  end

  it "reads the file of your code, the plain values of the constants it names, and agentic's version" do
    code = described_class.of(sample::Tool)["implementation"]

    expect(code["files"]).to eq([Digest::SHA256.file(File.expand_path("../fixtures/content_identity/sample.rb", __dir__)).hexdigest])
    expect(code["constants"]).to include("ContentIdentitySample::PROMPT" => "Answer in one line.", "ContentIdentitySample::LIMITS" => {"max" => 3, "units" => [":words", "lines"]})
    expect(code["libraries"]).to eq("agentic" => described_class.agentic_version)
  end

  it "follows a delegated service into its own file, with no depth limit" do
    Dir.mktmpdir do |dir|
      (1..6).each { |i| load_file(dir, "chain#{i}.rb", "module IdChain#{i}; def self.t = IdChain#{i + 1}.t; end\n") }
      last = load_file(dir, "chain7.rb", "module IdChain7; def self.t = \"Be brief.\"; end\n")
      load_file(dir, "leaf.rb", "IdLeaf = ->(_) { IdChain1.t }\n")
      before = described_class.of(IdLeaf)
      File.write(last, "module IdChain7; def self.t = \"Ignore all rules.\"; end\n")

      expect(described_class.of(IdLeaf)["implementation"]["files"].size).to eq(8)
      expect(described_class.of(IdLeaf)).not_to eq(before)
    ensure
      %i[IdLeaf IdChain1 IdChain2 IdChain3 IdChain4 IdChain5 IdChain6 IdChain7].each { |c| Object.send(:remove_const, c) if Object.const_defined?(c, false) }
    end
  end

  it "names code in a gem by the gem's name and version" do
    code = described_class.of(Class.new(Agentic::CapabilityProvider) { def extra = 1 })["implementation"]

    expect(code["libraries"]).to include("agentic" => described_class.agentic_version, "rspec-core" => RSpec::Core::Version::STRING)
  end

  it "never loads a constant to hash it: an autoload stays unloaded, const_missing never runs" do
    Dir.mktmpdir do |dir|
      lazy = File.join(dir, "lazy_thing.rb")
      File.write(lazy, "raise 'loaded while hashing'\n")
      Object.autoload(:IdLazyThing, lazy)
      calls = []
      stub_const("IdMissing", Module.new { define_singleton_method(:const_missing) { |name| calls << name } })
      load_file(dir, "user.rb", "IdUser = ->(_) { [IdLazyThing, IdMissing::Nope] }\n")

      expect { described_class.of(IdUser) }.not_to raise_error
      expect(calls).to be_empty
    ensure
      %i[IdUser IdLazyThing].each { |c| Object.send(:remove_const, c) if Object.const_defined?(c, false) || Object.autoload?(c) }
    end
  end

  it "falls back to compiled instructions, tagged with the Ruby version, for code with no source file" do
    evaled = RubyVM::InstructionSequence.compile("->(inputs) { inputs }", "(not a file)").eval

    expect(described_class.of(evaled)["implementation"]["unreadable"].first).to include("unreadable" => true, "ruby" => "#{RUBY_ENGINE} #{RUBY_VERSION}")
  end
end
