require_relative "../ci"; require "securerandom"; require "set"; require "time"
Dir["#{__dir__}/*.rb"].sort.each { |f| n=File.basename(f,".rb"); next if n=="run"; Object.send(:remove_const,:X) if defined?(X); load f
r = CI.of(X)["implementation"]; puts "#{n.ljust(13)}#{(h(X) rescue $!.class)} #{r["constants"].to_s[0,90].tr(" ","") unless r["constants"].size>5} #{r["libraries"]}" }
