# frozen_string_literal: true

require "spec_helper"
require_relative "../../support/trials_helpers"

RSpec.describe "Agentic::Trials suites and matrices" do
  include TrialsHelpers

  around do |example|
    Dir.mktmpdir("agentic-trials-files") do |dir|
      @dir = dir
      example.run
    end
  end

  it "loads a YAML suite and a JSON matrix" do
    File.write(File.join(@dir, "suite.yml"), YAML.dump(suite_data))
    File.write(File.join(@dir, "matrix.json"), JSON.generate(matrix_data))

    suite = Agentic::Trials::Suite.load(File.join(@dir, "suite.yml"))
    matrix = Agentic::Trials::Matrix.load(File.join(@dir, "matrix.json"))

    expect(suite.tasks.map(&:id)).to eq(%w[add mul])
    expect(matrix.factors.map(&:name)).to eq(%w[hint])
    expect(matrix.effect_of_interest).to eq("main" => 0.5)
  end

  it "refuses a suite whose tasks can't be judged" do
    data = suite_data(tasks: [{"id" => "a", "input" => "x"}, {"id" => "a", "input" => "y", "assertions" => [{"type" => "smells", "value" => 1}]}])

    expect { Agentic::Trials::Suite.new(data) }.to raise_error(Agentic::Errors::TrialRefusedError) do |error|
      expect(error.reasons).to include("task ids repeat: a", "task a has neither assertions nor a scorer")
      expect(error.reasons.last).to start_with("task a has unknown assertions")
    end
  end

  it "refuses a verdict without two versions and a declared minimum gain" do
    expect { matrix(design: {"type" => "verdict"}) }
      .to raise_error(Agentic::Errors::TrialRefusedError, /declared before the run/)
  end

  it "refuses a block mounted somewhere unknown" do
    factors = [{"name" => "p", "levels" => [{"name" => "a"}, {"name" => "b", "blocks" => [{"block" => "doc", "mount" => "system"}]}]}]

    expect { matrix(factors: factors, blocks: {"doc" => {"content" => "x"}}) }
      .to raise_error(Agentic::Errors::TrialRefusedError, /mounts doc at system/)
  end

  it "places one block byte for byte at each mount point" do
    content = "DOCS: use x."
    factors = [{"name" => "p", "levels" => %w[instructions input tool].map { |m| {"name" => m, "blocks" => [{"block" => "doc", "mount" => m}]} }}]
    m = matrix(factors: factors, blocks: {"doc" => {"version" => "2", "content" => content}})
    task = suite.tasks.first
    assemblies = Agentic::Trials::Design.conditions(m).to_h { |c| [c.levels["p"], Agentic::Trials::Assembly.new(m, c)] }

    expect(assemblies["instructions"].instructions).to end_with("\n\n#{content}")
    expect(assemblies["input"].prompt(task)).to eq("#{content}\n\n#{task.input}")
    expect(assemblies["tool"].tool_blocks.map { |b| b["content"] }).to eq([content])
    expect(assemblies.values.map { |a| a.parts.first.values_at("version", "mount", "sha256") }.map(&:last).uniq.size).to eq(1)
  end
end
