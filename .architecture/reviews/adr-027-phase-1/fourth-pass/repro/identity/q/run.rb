require_relative "../ci"
d = File.join(__dir__, ARGV[0]); load "#{d}/conf.rb"; load "#{d}/cap.rb"
print h(CAP), " "; load "#{d}/call.rb"
