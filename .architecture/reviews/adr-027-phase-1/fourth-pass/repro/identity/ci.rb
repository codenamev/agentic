require "json"; require "digest"
root = ENV["ROOT"] || File.expand_path("..", __dir__)
require "#{root}/lib/agentic/version"
require "#{root}/lib/agentic/content_identity"
CI = Agentic::ContentIdentity
def h(x) = Digest::SHA256.hexdigest(JSON.generate(CI.of(x)))[0,12]
def show(l, x)
  puts "#{l}: #{h(x)}"
rescue SystemStackError, StandardError => e
  puts "#{l}: RAISES #{e.class}: #{e.message[0,110]}"
end
