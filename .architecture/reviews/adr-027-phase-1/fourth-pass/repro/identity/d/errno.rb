X = ->(i) { begin; i; rescue Errno::ENOENT, IOError; nil; end }
