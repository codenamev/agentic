require_relative "../ci"; require_relative "../proto"; require "securerandom"; require "set"; require "time"
Dir["#{__dir__}/*.rb"].sort.each { |f| n=File.basename(f,".rb"); next if n.start_with?("run"); Object.send(:remove_const,:X) if defined?(X); load f; puts "#{n} #{h(X)}" }
