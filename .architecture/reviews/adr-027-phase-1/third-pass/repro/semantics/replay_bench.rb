require "json"
require "agentic"
require "benchmark"
require "tmpdir"
Dir.mktmpdir do |dir|
  [2_000, 8_000, 32_000].each do |n|
    path = File.join(dir, "j#{n}.jsonl")
    File.open(path, "w") do |f|
      n.times do |i|
        f.puts JSON.generate(event: "task_succeeded", at: Time.now.utc.iso8601(3), id: "e#{i}", task_id: "t#{i}", description: "d", output: "o")
        f.puts JSON.generate(event: "plan_completed", at: Time.now.utc.iso8601(3), id: "p#{i}", plan_id: "plan#{i}", status: "completed") if i % 10 == 9
      end
    end
    t = Benchmark.realtime { Agentic::ExecutionJournal.replay(path: path) }
    puts "attempts=#{n} replay_s=#{t.round(3)}"
  end
end
