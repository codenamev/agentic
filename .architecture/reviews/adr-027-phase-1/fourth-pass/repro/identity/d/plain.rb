module Greet; PREFIX = "hi"; def self.call(i) = "#{PREFIX} #{i}"; end; X = ->(i) { Greet.call(i) }
