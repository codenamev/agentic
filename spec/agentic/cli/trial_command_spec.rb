# frozen_string_literal: true

require "spec_helper"
require "stringio"
require_relative "../../support/trials_helpers"

# `agentic trial` with --dry-run: every request is built and none is sent
# (VCR stays on with no cassette, so a request would fail the example)
RSpec.describe "agentic trial" do
  include TrialsHelpers

  let(:output) { StringIO.new }
  let(:errors) { StringIO.new }

  around do |example|
    Dir.mktmpdir("agentic-trial-cli") do |dir|
      @dir = dir
      stdout, stderr = $stdout, $stderr
      $stdout, $stderr = output, errors
      example.run
    ensure
      $stdout, $stderr = stdout, stderr
    end
  end

  def write(name, data)
    File.join(@dir, name).tap { |path| File.write(path, YAML.dump(data)) }
  end

  let(:suite_path) { write("suite.yml", suite_data) }

  def trial(matrix, *flags)
    Agentic::CLI.start(["trial", suite_path, "--matrix", write("matrix.yml", matrix), "--seed", "3", *flags])
  end

  it "prints the power and the request identity check, and sends nothing" do
    trial(matrix_data.merge("base" => matrix_data["base"].merge("model" => "gpt-4o-mini")), "--dry-run")

    expect(output.string).to include("full design: 2 conditions x 2 tasks x 3 = 12 runs (seed 3)",
      "Smallest detectable main effect:", "every condition sends a distinct request", "Dry run: nothing was sent")
  end

  it "explains a refusal" do
    same = matrix_data(factors: [{"name" => "noop", "levels" => [{"name" => "a"}, {"name" => "b"}]}])
    same["base"] = same["base"].merge("model" => "gpt-4o-mini")

    expect { trial(same, "--dry-run") }.to raise_error(SystemExit)
    expect(errors.string).to include("Trial refused:", "c01 (noop=a) and c02 (noop=b) send identical requests")
  end
end
