require_relative "svc"
CAP = ->(x) { Object.const_get("S" + "vc").call(x) }
