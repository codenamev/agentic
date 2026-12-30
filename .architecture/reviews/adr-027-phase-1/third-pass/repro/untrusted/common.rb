$LOAD_PATH.unshift File.expand_path("../src/lib", __dir__)
require "agentic"
require "tmpdir"
require "fileutils"
Agentic.logger.level = Logger::FATAL rescue nil
DIR = Dir.mktmpdir("r3")
at_exit { FileUtils.rm_rf(DIR) }
