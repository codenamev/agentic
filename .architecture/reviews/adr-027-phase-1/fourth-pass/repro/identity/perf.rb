require "bundler/setup"; require "agentic"; require "benchmark"
mode = ARGV[0]
CI = Agentic::ContentIdentity
# Treat agentic's own lib as user code
CI.singleton_class.prepend(Module.new { def owner_of(f, g = installed_gems) = (r = super; r[1] == "agentic" ? [:user] : r) })
Zeitwerk::Loader.eager_load_all if mode == "eager"
CAPX = ->(i) { Agentic::PlanOrchestrator.new; i }
AGENT = ->(i) { Agentic::Agent; i }
[CAPX, AGENT].each { |c| r=nil; t = Benchmark.realtime { r = CI.of(c) } rescue (puts "RAISES #{$!.class} #{$!.message[0,100]}"; next)
i=r["implementation"]
puts "#{mode}: #{t.round(3)}s files=#{i["files"].size} defs=#{i["definitions"].size} consts=#{i["constants"].size} unreadable=#{i["unreadable"].size} libs=#{i["libraries"].keys}"
begin; puts Digest::SHA256.hexdigest(JSON.generate(r))[0,12]; rescue => e; puts "JSON #{e.class} #{e.message}"; end }
