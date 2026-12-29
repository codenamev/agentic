# usage: ruby h.rb LIB ENTRY EXPR
$LOAD_PATH.unshift ARGV[0]
require "agentic/version"; require "agentic/content_identity"
require File.expand_path(ARGV[1])
x = eval(ARGV[2])
id = Agentic::ContentIdentity.of(x)
puts "#{Digest::SHA256.hexdigest(JSON.generate(id))[0,16]} files=#{id["implementation"]["files"].size} libs=#{id["implementation"]["libraries"]} consts=#{id["implementation"]["constants"].keys}"
