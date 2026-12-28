# frozen_string_literal: true

source "https://rubygems.org"

# Specify your gem's dependencies in agentic.gemspec
gemspec

gem "rake", "~> 13.0"

gem "simplecov", ">= 1.3.3", "< 1.4", require: false # 1.3.3 fixes GHSA-22cm-mw22-5p4v and GHSA-4cj5-hmwx-r888; 1.4 needs Ruby >= 3.4, and CI still covers 3.3

gem "rspec", "~> 3.0"

gem "standard", "~> 1.3"

gem "vcr"
gem "webmock"
gem "timecop"
gem "memory_profiler"
gem "benchmark" # bundled gem since Ruby 3.5; not loadable by default on 4.0
