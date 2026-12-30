# frozen_string_literal: true

require "spec_helper"
require "stringio"
require "tmpdir"
require_relative "../../support/ledger_helpers"

RSpec.describe Agentic::CLI::LedgerCommands do
  include LedgerHelpers

  let(:dir) { Dir.mktmpdir("agentic_ledger_cli") }
  let(:ledger_path) { File.join(dir, "ledger.json") }
  let(:ledger) { Agentic::CompositionLedger.new(path: ledger_path) }
  let(:journal_path) { File.join(dir, "run.jsonl") }
  let(:composition) { Agentic::Composition.new(capabilities: [{name: "summarize", version: "1.0.0"}], model: "model-b") }
  let(:output) { StringIO.new }

  around do |example|
    original = $stdout
    $stdout = output
    example.run
  ensure
    $stdout = original
    FileUtils.remove_entry(dir)
  end

  before do
    plan!(ledger)
    journal = Agentic::ExecutionJournal.new(path: journal_path)
    journal.record(:agent_built, task_id: "t1", description: "Write", signature: "writer:summarize",
      composition_id: composition.id, composition: composition.to_h, chosen_by: "default", reason: "r")
    journal.record(:task_succeeded, task_id: "t1", description: "Write", output: "ok", cost: 0.0012,
      prompt_tokens: 10, completion_tokens: 5, total_tokens: 15)
    journal.record(:plan_completed, plan_id: "plan-1", status: "completed")
  end

  def cli(*args)
    Agentic::CLI.start(["ledger", *args, "--path", ledger_path])
  end

  it "folds journals once and says so" do
    cli("fold", journal_path)
    cli("fold", journal_path)

    expect(output.string).to include("#{journal_path}: recorded 1 trial(s)", "#{journal_path}: nothing new to fold")
    expect(ledger.lookup("writer:summarize")[composition.id]).to have_attributes(runs: 0, unjudged: 1)
  end

  it "refuses a missing journal" do
    expect { described_class.new([], path: ledger_path).fold(File.join(dir, "nope.jsonl")) }
      .to raise_error(Thor::Error, /No journal at/)
  end

  it "shows totals computed from trials, usage, verdicts and promotion per signature" do
    ledger.fold(Agentic::ExecutionJournal.replay(path: journal_path), evaluation: evaluation("t1" => true))
    current = composition.with_model("model-a", nil)
    plan, ids = trial_run!(ledger, dir: dir, signature: "writer:summarize", results: {current => [false] * 8, composition => [true] * 8})
    promote!(ledger, signature: "writer:summarize", candidate: composition, current: current, plan: plan, trials: ids)
    cli("show")
    expect(output.string).to include("recommended by verdict", "not approved")
    cli("approve", "writer:summarize", composition.id, "--by", "Ada")
    cli("approvals")
    cli("show")

    text = output.string
    expect(text).to include("writer:summarize", composition.id, "won 9/9", "15 tokens", "$0.0012",
      "summarize@1.0.0 on model-b", "promoted", "approved by Ada", "verdict v-", "promote #{composition.id}", "in force")
  end

  it "says how many runs are unjudged, and that a legacy ledger is kept but not counted" do
    File.write(ledger_path, JSON.generate("format" => 1, "folded_plans" => ["p"], "signatures" => {"old:x" => {}}))
    cli("fold", journal_path)
    cli("show")

    expect(output.string).to include("won 0/0", "1 unjudged", "legacy, unjudged evidence and not counted", "agentic ledger reset")
    expect(ledger.signatures).to eq(["writer:summarize"])
  end

  it "shows one signature, and says when the ledger is empty" do
    cli("show")
    expect(output.string).to include("is empty")

    cli("fold", journal_path)
    cli("show", "--signature", "writer:summarize")
    expect(output.string).to include(composition.id)
    expect { described_class.new([], path: ledger_path, signature: "other:x").show }.to raise_error(Thor::Error, /No evidence for other:x/)
  end

  it "forgets a signature" do
    cli("fold", journal_path)
    cli("forget", "writer:summarize")

    expect(output.string).to include("Forgot writer:summarize")
    expect(ledger.signatures).to be_empty
    expect { described_class.new([], path: ledger_path).forget("writer:summarize") }.to raise_error(Thor::Error)
  end

  it "asks before a reset, and resets with --yes" do
    cli("fold", journal_path)
    command = described_class.new([], path: ledger_path)
    allow(command).to receive(:yes?).and_return(false)
    command.reset
    expect(ledger.signatures).to eq(["writer:summarize"])

    cli("reset", "--yes")
    expect(ledger.signatures).to be_empty
    expect(output.string).to include("Left the ledger as it was", "Reset #{ledger_path}")
  end
end
