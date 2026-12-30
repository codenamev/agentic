require "bundler/setup"; require "agentic"
require_relative "../p3/cap"; require_relative "../p10/inf"; require_relative "../p10/bin"; require_relative "../p10/cyc"
R = Agentic::AgentCapabilityRegistry.instance
reg = ->(n, impl) { s = Agentic::CapabilitySpecification.new(name: n, description: "d", version: "1.0.0"); R.register(s, Agentic::CapabilityProvider.new(capability: s, implementation: impl)) }
t = ->(l, &b) { begin; b.call; puts "#{l}: ok"; rescue StandardError, SystemStackError => e; puts "#{l}: #{e.class}: #{e.message[0,120]}"; end }
t.("memo first") { reg.("memo", MEMO) }; MEMO.call("a"); t.("memo again after one call") { reg.("memo", MEMO) }
t.("names Float::INFINITY") { reg.("inf", INF) }; t.("binary constant") { reg.("bin", BINC) }; t.("cyclic array") { reg.("cyc", CYC) }
P1 = ->(i) { i }; P2 = ->(i) { {x: 1} }; P3 = ->(i) { {x: 2} }
t.("P1>>P2") { reg.("pipe", P1 >> P2) }; t.("P1>>P3 same name/version (must conflict)") { reg.("pipe", P1 >> P3) }
