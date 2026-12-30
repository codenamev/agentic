# frozen_string_literal: true

require "spec_helper"
require_relative "../../support/trials_helpers"

RSpec.describe Agentic::Trials::Judge do
  include TrialsHelpers

  around do |example|
    Dir.mktmpdir("agentic-judge-spec") do |dir|
      @dir = dir
      example.run
    end
  end

  def scorer(body)
    path = File.join(@dir, "score.rb")
    File.write(path, "require 'json'\n#{body}\n")
    path
  end

  def judge_for(tasks)
    s = Agentic::Trials::Suite.new(suite_data(tasks: tasks))
    [described_class.new(s, started_commit: "abc123"), s.tasks.first]
  end

  it "runs the built-in assertions in another process" do
    judge, task = judge_for([{"id" => "t", "input" => "x", "assertions" => [
      {"type" => "contains", "value" => "4"}, {"type" => "matches", "value" => "\\A\\d+\\z"}, {"type" => "not_contains", "value" => "five"}
    ]}])

    expect(judge.score(task, "4")).to include("passed" => true)
    expect(judge.score(task, "4 apples")).to include("passed" => false, "detail" => ["matches \\A\\d+\\z"])
    expect(judge.score(task, nil)).to include("passed" => nil, "error" => "the run did not complete")
  end

  it "gives a scorer no keys, no home and no git history" do
    path = scorer(<<~RUBY)
      $stdin.read
      git = system("git", "log", "-1", out: File::NULL, err: File::NULL)
      File.write ENV.fetch("AGENTIC_VERDICT_FILE"), JSON.generate("passed" => true, "detail" => {"env" => ENV.keys.sort, "pwd" => Dir.pwd, "git" => git})
    RUBY
    judge, task = judge_for([{"id" => "t", "input" => "x", "scorer" => path}])
    ENV["TRIAL_SPEC_SECRET"] = "must-not-leak"
    detail = begin
      judge.score(task, "anything")["detail"]
    ensure
      ENV.delete("TRIAL_SPEC_SECRET")
    end

    expect(detail["env"]).to include("GIT_CEILING_DIRECTORIES", "GIT_DIR", "HOME", "PATH")
    expect(detail["env"].grep(/SECRET|KEY|TOKEN|OPENAI|ANTHROPIC/)).to be_empty
    expect(detail["pwd"]).not_to start_with(Dir.pwd)
    expect(detail["git"]).to be(false)
  end

  it "reads the verdict from exit status when the scorer prints no JSON" do
    judge, task = judge_for([{"id" => "t", "input" => "x", "scorer" => scorer("exit($stdin.read.include?('yes') ? 0 : 1)")}])

    expect(judge.score(task, "yes")["passed"]).to be(true)
    expect(judge.score(task, "no")["passed"]).to be(false)
  end

  it "leaves the run unscored when the scorer changes after the trial started" do
    path = scorer("puts JSON.generate('passed' => true)")
    judge, task = judge_for([{"id" => "t", "input" => "x", "scorer" => path}])
    File.write(path, "puts '{\"passed\": true}' # edited by the candidate")

    expect(judge.score(task, "x")).to include("passed" => nil, "error" => /changed after the trial started/)
  end

  it "records its identity" do
    judge, = judge_for([{"id" => "t", "input" => "x", "scorer" => scorer("puts 1")}])

    expect(judge.identity).to include("version" => "j1", "error_rate" => 0.0, "started_commit" => "abc123",
      "scorers" => {"score.rb" => Digest::SHA256.file(File.join(@dir, "score.rb")).hexdigest})
  end
end
