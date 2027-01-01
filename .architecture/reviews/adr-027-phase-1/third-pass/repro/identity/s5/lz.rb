Object.autoload :LazyThing, File.join(__dir__, "lazy.rb")
LZ = ->(x) { LazyThing.go(x) }
LazyThing if ENV["PRELOAD"]
