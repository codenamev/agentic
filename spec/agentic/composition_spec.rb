# frozen_string_literal: true

require "spec_helper"

RSpec.describe Agentic::Composition do
  let(:parts) do
    {capabilities: [{name: "web_search", version: "1.0.0"}, {name: "text_generation", version: "1.0.0"}],
     model: "gpt-4o-mini", provider: :openai}
  end

  describe "#id" do
    it "is 12 hex characters, stable for the same parts" do
      expect(described_class.new(**parts).id).to match(/\A\h{12}\z/)
      expect(described_class.new(**parts).id).to eq(described_class.new(**parts).id)
    end

    it "ignores capability order and key types" do
      shuffled = described_class.new(
        capabilities: [{"name" => "text_generation", "version" => "1.0.0"}, {name: :web_search, version: "1.0.0"}],
        model: "gpt-4o-mini", provider: "openai"
      )

      expect(shuffled.id).to eq(described_class.new(**parts).id)
    end

    it "changes with anything that affected the run (ADR-027 point 2)" do
      base = described_class.new(**parts)

      expect(base.with_model("gpt-4.1-mini", :openai).id).not_to eq(base.id)
      expect(base.with_capability_version("web_search", "1.1.0").id).not_to eq(base.id)
      expect(described_class.new(**parts, provider: nil).id).not_to eq(base.id)
      expect(described_class.new(**parts, instructions: described_class.digest("Be brief")).id).not_to eq(base.id)
      expect(described_class.new(**parts, settings: {max_tokens: 300}).id).not_to eq(base.id)
      expect(described_class.new(**parts, parts: [{kind: "block", id: "index", version: "1", sha256: "x", mount: "tool"}]).id).not_to eq(base.id)
      changed = parts[:capabilities].map { |c| (c[:name] == "web_search") ? c.merge(sha256: "other") : c }
      expect(described_class.new(**parts, capabilities: changed).id).not_to eq(base.id)
      moved = parts[:capabilities].map { |c| (c[:name] == "web_search") ? c.merge(mount: "instructions") : c }
      expect(described_class.new(**parts, capabilities: moved).id).not_to eq(base.id)
    end

    it "ignores settings left unset and key types" do
      config = Agentic::LlmConfig.new(model: "m", temperature: 0.0, max_tokens: 300)

      expect(described_class.new(settings: described_class.settings_of(config)).settings)
        .to eq("max_tokens" => 300, "temperature" => 0.0)
      expect(described_class.new(settings: {max_tokens: 300}).id).to eq(described_class.new(settings: {"max_tokens" => 300, "temperature" => nil}).id)
    end

    it "survives a JSON round trip" do
      base = described_class.new(**parts)
      copy = described_class.from_h(JSON.parse(JSON.generate(base.to_h)))

      expect(copy).to eq(base)
      expect(copy.id).to eq(base.id)
    end
  end

  it "is immutable and sorted" do
    composition = described_class.new(**parts)

    expect(composition).to be_frozen
    expect(composition.capabilities).to be_frozen
    expect(composition.capabilities.map { |c| c[:name] }).to eq(%w[text_generation web_search])
  end

  it "reads as capabilities on a model" do
    expect(described_class.new(**parts).to_s).to eq("text_generation@1.0.0, web_search@1.0.0 on gpt-4o-mini")
    expect(described_class.new.to_s).to eq("no capabilities")
  end

  describe ".signature" do
    it "joins the role and the sorted requirement names" do
      expect(described_class.signature(%w[web_search text_generation], "Market Researcher"))
        .to eq("market_researcher:text_generation+web_search")
    end

    it "is the same whatever the requirement order or duplicates" do
      expect(described_class.signature(%i[b a a], "x")).to eq(described_class.signature(%w[a b], "x"))
    end

    it "names a missing role agent" do
      expect(described_class.signature(["a"], nil)).to eq("agent:a")
    end
  end
end

RSpec.describe Agentic::AssemblyChoice do
  let(:composition) { Agentic::Composition.new(model: "m") }

  it "writes the agent_built fields" do
    choice = described_class.new(composition: composition, signature: "agent:a", chosen_by: :default, reason: "no evidence")

    expect(choice.to_journal).to eq(
      composition_id: composition.id, signature: "agent:a", composition: composition.to_h,
      chosen_by: "default", reason: "no evidence"
    )
  end

  it "records what attached apart from what was requested when they differ" do
    choice = described_class.new(composition: composition, signature: "agent:a", chosen_by: :default, reason: "r")
    attached = Agentic::Composition.new(model: "m", capabilities: [])
    requested = Agentic::Composition.new(model: "m", capabilities: [{name: "ghost", version: "1"}])

    expect(choice.attached(composition)).to be(choice)
    flagged = described_class.new(composition: requested, signature: "agent:a", chosen_by: :default, reason: "r").attached(attached)
    expect(flagged).to have_attributes(composition: attached, requested: requested, mismatch?: true)
    expect(flagged.to_journal).to include(composition_id: attached.id, parts_mismatch: true, requested_composition_id: requested.id)
  end

  it "refuses an unknown chooser" do
    expect {
      described_class.new(composition: composition, signature: "s", chosen_by: "dice", reason: "r")
    }.to raise_error(ArgumentError, /default, evidence, store/)
  end
end
