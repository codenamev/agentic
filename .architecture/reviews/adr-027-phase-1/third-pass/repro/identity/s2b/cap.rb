module Cfg; STOP = File.read(File.join(__dir__, "words.txt")).split; end
CAP = ->(x) { x - Cfg::STOP }
