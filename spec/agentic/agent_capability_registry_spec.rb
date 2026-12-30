# frozen_string_literal: true

require "spec_helper"

RSpec.describe Agentic::AgentCapabilityRegistry do
  let(:registry) { described_class.instance }
  let(:capability) do
    Agentic::CapabilitySpecification.new(
      name: "text_generation",
      description: "Generates text",
      version: "1.0.0",
      inputs: {prompt: {type: "string", required: true}},
      outputs: {response: {type: "string"}}
    )
  end
  let(:provider) do
    Agentic::CapabilityProvider.new(
      capability: capability,
      implementation: ->(inputs) { {response: inputs[:prompt]} }
    )
  end

  before do
    registry.clear
    registry.register(capability, provider)
  end

  describe "#find" do
    it "matches on named comparators" do
      expect(registry.find(name: "text_generation", min_version: "0.9.0")).to eq([capability])
      expect(registry.find(has_input: "prompt")).to eq([capability])
      expect(registry.find(has_output: :missing)).to be_empty
    end

    it "matches on the specification's data attributes as bare keys" do
      expect(registry.find(description: "Generates text")).to eq([capability])
      expect(registry.find("description" => "Something else")).to be_empty
    end

    it "does not dispatch unknown keys as method calls" do
      as_hash = capability.to_h
      expect(capability).not_to receive(:to_h)

      expect(registry.find(to_h: as_hash)).to be_empty
      expect(registry.find(object_id: capability.object_id)).to be_empty
    end

    it "treats a key that names a method needing arguments as a non-match instead of raising" do
      expect { registry.find(compatible_with?: true) }.not_to raise_error
      expect(registry.find(compatible_with?: true)).to be_empty
    end
  end

  # ADR-027 point 7: a name and version are never reused for other content
  describe "content hashes" do
    it "hashes a capability's specification and implementation" do
      expect(registry.content_hash("text_generation", "1.0.0")).to match(/\A\h{64}\z/)
      expect(registry.content_hash("text_generation")).to eq(registry.content_hash("text_generation", "1.0.0"))
      expect(registry.content_hash("missing", "1.0.0")).to be_nil
    end

    it "accepts the same content again" do
      copy = Agentic::CapabilityProvider.new(capability: capability, implementation: provider.implementation)

      expect { registry.register(capability, copy) }.not_to raise_error
    end

    it "refuses a changed implementation under an existing name and version" do
      changed = Agentic::CapabilityProvider.new(capability: capability, implementation: ->(inputs) { {response: inputs[:prompt].upcase} })

      expect { registry.register(capability, changed) }.to raise_error(Agentic::Errors::CapabilityConflictError, /text_generation v1\.0\.0/)
      expect(registry.get_provider("text_generation", "1.0.0")).to be(provider)
    end

    it "refuses a changed specification under an existing name and version" do
      reworded = Agentic::CapabilitySpecification.new(name: "text_generation", description: "Writes text", version: "1.0.0")

      expect { registry.register(reworded, Agentic::CapabilityProvider.new(capability: reworded, implementation: provider.implementation)) }
        .to raise_error(Agentic::Errors::CapabilityConflictError)
    end

    it "takes a new version for changed content" do
      expect { register_version_two }.not_to raise_error
      expect(registry.content_hash("text_generation", "2.0.0")).not_to eq(registry.content_hash("text_generation", "1.0.0"))
    end

    def register_version_two
      spec = Agentic::CapabilitySpecification.new(name: "text_generation", description: "Generates text", version: "2.0.0")
      registry.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: ->(inputs) { inputs }))
    end
  end

  describe "version ordering" do
    def register_version(version)
      spec = Agentic::CapabilitySpecification.new(name: "text_generation", description: "Generates text", version: version)
      registry.register(spec, Agentic::CapabilityProvider.new(capability: spec, implementation: ->(inputs) { inputs }))
      spec
    end

    it "picks the latest version when versions have different segment counts" do
      register_version("1.1")
      newest = register_version("1.1.1")

      expect(registry.get("text_generation")).to eq(newest)
      expect(registry.get_provider("text_generation").capability).to eq(newest)
      expect(registry.list["text_generation"][:latest]).to eq("1.1.1")
    end

    it "treats a missing segment as zero in min_version and max_version" do
      expect(registry.find(min_version: "1.0")).to eq([capability])
      expect(registry.find(max_version: "1")).to eq([capability])
      expect(registry.find(min_version: "1.1")).to be_empty
    end

    it "resolves equal versions to the later registration" do
      replacement = register_version("1.0")

      expect(registry.get("text_generation")).to eq(replacement)
      expect(registry.get_provider("text_generation").capability).to eq(replacement)
    end

    it "counts re-registering an existing version, with the same content, as the later registration" do
      register_version("1.0")
      registry.register(capability, provider)

      expect(registry.get("text_generation")).to eq(capability)
    end

    it "orders a fourth segment instead of ignoring it" do
      register_version("1.0.0.2")
      register_version("1.0.0.1")

      expect(registry.list["text_generation"][:latest]).to eq("1.0.0.2")
    end

    it "matches nothing for a bound that is not a dotted version" do
      [nil, "", "latest", "1.x", 1].each do |bound|
        expect(registry.find(min_version: bound)).to be_empty
        expect(registry.find(max_version: bound)).to be_empty
      end
    end

    it "compares versions numerically, not lexically" do
      register_version("1.9.0")
      newest = register_version("1.10.0")

      expect(registry.get("text_generation")).to eq(newest)
    end

    it "forgets versions on clear" do
      registry.clear

      expect(registry.get("text_generation")).to be_nil
      expect(registry.list).to eq({})
    end
  end
end
