# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe Agentic::OutsideRecords do
  around do |example|
    Dir.mktmpdir("outside_records") do |dir|
      @dir = File.realpath(dir)
      @workspace = File.join(@dir, "ws")
      FileUtils.mkdir_p(@workspace)
      example.run
    end
  end

  def check(records)
    described_class.check!(@workspace, records)
  end

  it "passes records outside the workspace, and records the run doesn't keep" do
    expect { check("journal" => File.join(@dir, "run.jsonl"), "ledger" => nil) }.not_to raise_error
  end

  it "refuses a record inside the workspace, naming each one" do
    expect { check("journal" => File.join(@workspace, "a", "run.json"), "ledger" => File.join(@workspace, "ledger.json")) }
      .to raise_error(Agentic::Errors::RecordInWorkspaceError, /the journal .*the ledger .*inside the workspace/) { |e|
        expect(e.records.keys).to eq(%w[journal ledger])
      }
  end

  it "refuses a directory record that holds the workspace" do
    expect { check("agent store" => @dir) }.to raise_error(Agentic::Errors::RecordInWorkspaceError, /agent store/)
  end

  it "follows symlinks, dangling ones included" do
    File.symlink(File.join(@workspace, "run.json"), File.join(@dir, "dangling.json"))
    File.symlink(@workspace, File.join(@dir, "link"))

    expect { check("journal" => File.join(@dir, "dangling.json")) }.to raise_error(Agentic::Errors::RecordInWorkspaceError)
    expect { check("ledger" => File.join(@dir, "link", "ledger.json")) }.to raise_error(Agentic::Errors::RecordInWorkspaceError)
  end

  it "doesn't take a sibling with a common prefix for the workspace" do
    expect { check("journal" => File.join(@dir, "ws-other", "run.json")) }.not_to raise_error
  end
end
