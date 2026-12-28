# frozen_string_literal: true

# Proves the E2 scorer before any money is spent: run it the way a trial
# does (separate process, only PATH set, code in the container) on every
# task with (1) the reference solution, which must pass, (2) a wrong
# answer, which must fail, and (3) an output with no code, which must fail.
# Run: ruby self_check.rb
require "json"
require "open3"
require "tmpdir"
require_relative "tasks"

dir = __dir__
reference = File.read(File.join(dir, "reference.rb")) + "\ninclude E2Reference\n"

def score(dir, task_id, output)
  out, err, status = Open3.capture3({"PATH" => ENV.fetch("PATH")}, RbConfig.ruby, File.join(dir, "score.rb"),
    stdin_data: JSON.generate("task_id" => task_id, "input" => "", "output" => output),
    unsetenv_others: true, chdir: Dir.tmpdir)
  raise "scorer failed for #{task_id}: #{err}" unless status.success?
  JSON.parse(out)
end

problems = []
E2Tasks::TASKS.each do |t|
  good = score(dir, t[:id], "```ruby\n#{reference}\n```")
  problems << "#{t[:id]}: reference didn't pass (#{good["detail"]})" unless good["passed"] == true

  wrong = score(dir, t[:id], "```ruby\ndef #{t[:method]}(*) = :wrong\n```")
  problems << "#{t[:id]}: a wrong answer passed" unless wrong["passed"] == false

  empty = score(dir, t[:id], "I can't help with that.")
  problems << "#{t[:id]}: an answer with no code passed" unless empty["passed"] == false
  print "."
end
puts
if problems.empty?
  puts "ok: #{E2Tasks::TASKS.size} tasks; reference passes, wrong and empty answers fail"
else
  puts problems
  exit 1
end
