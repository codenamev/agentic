# frozen_string_literal: true

# Runs the E2 (#155) pilot for one provider through agentic's trial runner.
#   bundle exec ruby .architecture/experiments/e2/run.rb openai     --dry-run
#   bundle exec ruby .architecture/experiments/e2/run.rb openrouter --budget 2.00
# Keys come from OPENAI_ACCESS_TOKEN (agentic's own setting) and
# OPENROUTER_API_KEY (passed to RubyLLM). Output goes to trials/ (git-ignored).
require "agentic"

provider = ARGV.shift or abort "usage: run.rb openai|openrouter [--dry-run] [--budget USD]"
dry_run = ARGV.delete("--dry-run")
budget = ARGV.include?("--budget") ? Float(ARGV[ARGV.index("--budget") + 1]) : 2.00
dir = __dir__

Agentic.configure do |c|
  c.ruby_llm { |r| r.openrouter_api_key = ENV["OPENROUTER_API_KEY"] } if ENV["OPENROUTER_API_KEY"]
end

result = Agentic::Trials.run(
  suite: File.join(dir, "suite.yml"),
  matrix: File.join(dir, "matrix-#{provider}.yml"),
  repetitions: 3,
  budget: budget,
  seed: 20_261_223,              # fixed in advance (see 001-e2-noise-pilot.md)
  underpowered: true,            # a 25-task pilot sizes the real verdicts; it isn't one
  dry_run: !!dry_run,
  out: File.expand_path("../../../trials/e2-#{provider}", dir)
)
puts "status: #{result.status}"
