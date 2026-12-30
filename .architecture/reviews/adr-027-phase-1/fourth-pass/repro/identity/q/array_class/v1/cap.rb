CAP = ->(i){ STEPS.reduce(i) { |a,s| s.new.call(a) } }
