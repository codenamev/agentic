require "bundler/setup"; require "agentic"; require "tmpdir"; require "logger"
Agentic.logger.level = :fatal rescue nil
l = Zeitwerk::Loader.new; l.push_dir("#{__dir__}/app"); l.enable_reloading if false; l.setup
l.eager_load if ARGV[0] == "eager"
require_relative "cap"
R = Agentic::AgentCapabilityRegistry.instance
SPEC = -> { Agentic::CapabilitySpecification.new(name: "quote", description: "d", version: "1.0.0") }
reg = -> { R.register(SPEC.(), Agentic::CapabilityProvider.new(capability: SPEC.(), implementation: QUOTE)) }
reg.(); puts "#{ARGV[0]}: content_hash #{R.content_hash("quote")[0,12]}"
QUOTE.call(n: 2)
begin; reg.(); puts "  registering the same lambda again after one call: ok"; rescue => e; puts "  registering the same lambda again after one call: #{e.class}: #{e.message}"; end
