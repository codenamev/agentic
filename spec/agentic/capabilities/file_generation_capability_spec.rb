# frozen_string_literal: true

require "spec_helper"

RSpec.describe Agentic::Capabilities::FileGenerationCapability do
  let(:workspace_path) { "/tmp/agentic_filegen_#{SecureRandom.hex(8)}" }
  let(:workspace) { Agentic::Workspace.new(workspace_path) }

  after do
    FileUtils.rm_rf(workspace_path) if Dir.exist?(workspace_path)
  end

  def agent_returning(artifacts)
    agent = instance_double("Agentic::Agent")
    allow(agent).to receive(:execute_with_workspace)
      .and_return(JSON.generate("artifacts" => artifacts))
    agent
  end

  describe ".execute" do
    it "fails closed when the workspace rejects an artifact" do
      agent = agent_returning([
        {"name" => "notes.md", "content" => "# Notes"},
        {"name" => "../escape.md", "content" => "# Escape"}
      ])

      expect {
        described_class.execute(
          agent: agent,
          inputs: {workspace: workspace, task_description: "Write two files"}
        )
      }.to raise_error(SecurityError, /path traversal/)

      expect(File).not_to exist(File.expand_path("../escape.md", workspace_path))
    end

    it "skips an artifact that fails for a non-security reason and keeps the rest" do
      agent = agent_returning([
        {"name" => "notes.md", "content" => "# Notes"},
        {"name" => "broken.md", "content" => "# Broken"},
        {"name" => "README.md", "content" => "# Readme"}
      ])
      allow(workspace).to receive(:add_artifact).and_call_original
      allow(workspace).to receive(:add_artifact)
        .with(have_attributes(name: "broken.md"))
        .and_raise(StandardError, "disk full")
      allow(Agentic.logger).to receive(:error)

      result = described_class.execute(
        agent: agent,
        inputs: {workspace: workspace, task_description: "Write three files"}
      )

      expect(result[:success]).to be(true)
      expect(result[:artifacts].map { |a| a[:name] }).to eq(["notes.md", "README.md"])
      expect(Agentic.logger).to have_received(:error).with(/disk full/)
    end

    context "when the response breaks the JSON contract" do
      let(:good) { JSON.generate("artifacts" => [{"name" => "notes.md", "content" => "# Notes"}]) }
      let(:inputs) { {workspace: workspace, task_description: "Write notes"} }

      before { allow(Agentic.logger).to receive(:warn) }

      it "parses an object wrapped in prose without re-asking" do
        agent = instance_double("Agentic::Agent")
        allow(agent).to receive(:execute_with_workspace)
          .and_return("Approved, so here are the files:\n```json\n#{good}\n```\nDone.")

        result = described_class.execute(agent: agent, inputs: inputs)

        expect(result[:success]).to be(true)
        expect(result[:artifacts].map { |a| a[:name] }).to eq(["notes.md"])
        expect(agent).to have_received(:execute_with_workspace).once
      end

      it "re-asks once for JSON only, with tools off, and uses the second answer" do
        agent = instance_double("Agentic::Agent")
        allow(agent).to receive(:execute_with_workspace)
          .and_return("The tool said yes, so I wrote the notes file.", good)

        result = described_class.execute(agent: agent, inputs: inputs)

        expect(result[:success]).to be(true)
        expect(result[:artifacts].map { |a| a[:name] }).to eq(["notes.md"])
        expect(agent).to have_received(:execute_with_workspace)
          .with(/\[Correction\].*ONLY that JSON object/m, workspace, tools: false).once
      end

      it "carries the first turn's tool results into the re-ask verbatim" do
        agent = instance_double("Agentic::Agent")
        turn = Agentic::LlmResponse.success("Done.", turn: Agentic::ChatTurn.new(message: RubyLLM::Message.new(role: :assistant, content: "Done."), tool_results: ["note saved: \"owls are awake\" #7"]))
        prompts = []
        allow(agent).to receive(:execute_with_workspace) do |prompt, *_args, **_opts, &on_response|
          prompts << prompt
          on_response&.call(turn)
          (prompts.size == 1) ? "Done, I saved the note." : good
        end

        described_class.execute(agent: agent, inputs: inputs)

        expect(prompts.first).not_to include("[Tool Results]")
        expect(prompts.last).to include("[Tool Results]", JSON.generate(turn.tool_results))
      end

      it "does not re-ask after a person denied a tool call" do
        agent = instance_double("Agentic::Agent")
        turn = Agentic::LlmResponse.success("It was denied.", turn: Agentic::ChatTurn.new(message: RubyLLM::Message.new(role: :assistant, content: "It was denied."), tool_results: ["denied"], denied: true))
        allow(agent).to receive(:execute_with_workspace) do |*_args, **_opts, &on_response|
          on_response&.call(turn)
          "The call was denied, so I wrote nothing."
        end

        expect { described_class.execute(agent: agent, inputs: inputs) }
          .to raise_error(Agentic::Errors::ToolDeniedError, /denied/)
        expect(agent).to have_received(:execute_with_workspace).once
      end

      it "writes nothing after a denial even when the reply is valid artifact JSON" do
        agent = instance_double("Agentic::Agent")
        turn = Agentic::LlmResponse.success("{}", turn: Agentic::ChatTurn.new(message: RubyLLM::Message.new(role: :assistant, content: "{}"), tool_results: ["denied"], denied: true))
        allow(agent).to receive(:execute_with_workspace) do |*_args, **_opts, &on_response|
          on_response&.call(turn)
          good
        end
        expect(described_class.send(:parse_artifact_descriptions, good)).not_to be_empty

        expect { described_class.execute(agent: agent, inputs: inputs) }
          .to raise_error(Agentic::Errors::ToolDeniedError, /denied/)
        expect(workspace.all_artifacts).to be_empty
        expect(agent).to have_received(:execute_with_workspace).once
      end

      it "fails after one re-ask rather than looping" do
        agent = instance_double("Agentic::Agent")
        allow(agent).to receive(:execute_with_workspace).and_return("no json here")

        result = described_class.execute(agent: agent, inputs: inputs)

        expect(result[:success]).to be(false)
        expect(result[:error]).to match(/Failed to parse JSON/)
        expect(agent).to have_received(:execute_with_workspace).twice
      end
    end
  end
end
