require_relative "zed"; require_relative "report"
CAP = ->(x) { Report.render(Zed.call(x)) }
