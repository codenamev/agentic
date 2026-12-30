require "csv"; require "set"; require "json"
CAP = ->(x) { CSV.parse_line(x).to_set.to_a.to_json }
