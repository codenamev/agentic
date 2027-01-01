# frozen_string_literal: true

require "spec_helper"

RSpec.describe "The brainstorming capability's temperature" do
  let(:registry) { Agentic::AgentCapabilityRegistry.instance }
  let(:temperatures) { [] }

  before do
    Agentic::Capabilities::Examples.register_all
    allow(Agentic).to receive(:client) do |config|
      temperatures << config.temperature
      instance_double(Agentic::LlmClient, complete: instance_double(Agentic::LlmResponse, content: "1. One\n2. Two"))
    end
  end

  after { registry.clear }

  it "is left unsent by default, because the default model doesn't support one" do
    registry.get_provider("brainstorming").execute(topic: "names")

    expect(temperatures).to eq([nil, nil])
  end

  it "is the creativity a caller asks for, for the ideas only" do
    registry.get_provider("brainstorming").execute(topic: "names", creativity: 0.9)

    expect(temperatures).to eq([0.9, nil])
  end
end
