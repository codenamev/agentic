# frozen_string_literal: true

# Reference solutions for the E2 tasks. Used only by self_check.rb to prove
# the hidden tests in tasks.rb are right; never shown to a candidate.
require "date"
require "uri"

module E2Reference
  module_function

  def parse_duration(str)
    m = str.match(/\A(?:(\d+)h)?\s*(?:(\d+)m)?\s*(?:(\d+)s)?\z/)
    return nil if m.nil? || str.strip.empty? || m.captures.all?(&:nil?)
    h, mi, s = m.captures.map(&:to_i)
    h * 3600 + mi * 60 + s
  end

  ROMAN = {"M" => 1000, "CM" => 900, "D" => 500, "CD" => 400, "C" => 100, "XC" => 90, "L" => 50, "XL" => 40,
           "X" => 10, "IX" => 9, "V" => 5, "IV" => 4, "I" => 1}.freeze

  def int_to_roman(n)
    ROMAN.reduce(+"") { |out, (sym, val)| out << sym * (n / val).tap { n %= val } }
  end

  def roman_to_int(str)
    return nil unless str.match?(/\A[MDCLXVI]+\z/)
    total = 0
    i = 0
    while i < str.size
      two = str[i, 2]
      if ROMAN.key?(two) && two.size == 2
        total += ROMAN[two]
        i += 2
      else
        total += ROMAN.fetch(str[i])
        i += 1
      end
    end
    (total.between?(1, 3999) && int_to_roman(total) == str) ? total : nil
  end

  def semver_compare(a, b)
    pa, pb = [a, b].map { |v| v.split("+", 2).first.split("-", 2) }
    core = pa[0].split(".").map(&:to_i) <=> pb[0].split(".").map(&:to_i)
    return core unless core.zero?
    return 0 if pa[1].nil? && pb[1].nil?
    return 1 if pa[1].nil?
    return -1 if pb[1].nil?
    ia, ib = pa[1].split("."), pb[1].split(".")
    ia.zip(ib).each do |x, y|
      return 1 if y.nil?
      xn, yn = x.match?(/\A\d+\z/), y.match?(/\A\d+\z/)
      c = if xn && yn then x.to_i <=> y.to_i
      elsif xn then -1
      elsif yn then 1
      else x <=> y
      end
      return c unless c.zero?
    end
    (ia.size < ib.size) ? -1 : 0
  end

  def csv_split(line)
    fields = []
    field = +""
    quoted = false
    i = 0
    while i < line.size
      ch = line[i]
      if quoted
        if ch == '"' && line[i + 1] == '"'
          field << '"'
          i += 1
        elsif ch == '"'
          quoted = false
        else
          field << ch
        end
      elsif ch == '"'
        quoted = true
      elsif ch == ","
        fields << field
        field = +""
      else
        field << ch
      end
      i += 1
    end
    fields << field
  end

  def luhn_valid?(str)
    s = str.delete(" ")
    return false unless s.match?(/\A\d{2,}\z/)
    sum = s.reverse.chars.each_with_index.sum do |c, i|
      d = c.to_i
      if i.odd?
        d *= 2
        d -= 9 if d > 9
      end
      d
    end
    (sum % 10).zero?
  end

  def ipv4?(str)
    parts = str.split(".", -1)
    parts.size == 4 && parts.all? { |p| p.match?(/\A(0|[1-9]\d{0,2})\z/) && p.to_i <= 255 }
  end

  def rle_decode(str)
    return "" if str.empty?
    return nil unless str.match?(/\A(?:[1-9]\d*[a-zA-Z])+\z/)
    str.scan(/(\d+)([a-zA-Z])/).map { |n, c| c * n.to_i }.join
  end

  def balanced?(str)
    pairs = {")" => "(", "]" => "[", "}" => "{"}
    stack = []
    quoted = false
    str.each_char do |c|
      if c == '"'
        quoted = !quoted
      elsif quoted
        next
      elsif "([{".include?(c)
        stack << c
      elsif pairs.key?(c)
        return false unless stack.pop == pairs[c]
      end
    end
    stack.empty?
  end

  MINOR = %w[a an the of in on and or but].freeze

  def title_case(str)
    words = str.split(" ")
    words.each_with_index.map do |w, i|
      parts = w.split("-")
      parts.each_with_index.map do |part, j|
        down = part.downcase
        first = i.zero? && j.zero?
        last = i == words.size - 1 && j == parts.size - 1
        (MINOR.include?(down) && !first && !last) ? down : down.capitalize
      end.join("-")
    end.join(" ")
  end

  def human_bytes(n)
    units = %w[B KB MB GB TB]
    value = n.abs.to_f
    i = 0
    while value >= 1024 && i < units.size - 1
      value /= 1024
      i += 1
    end
    num = value.round(1)
    text = (num == num.to_i) ? num.to_i.to_s : num.to_s
    "#{"-" if n.negative?}#{text} #{units[i]}"
  end

  def normalize_phone(str)
    return nil if str.match?(/[A-Za-z]/)
    d = str.gsub(/\D/, "")
    d = d[1..] if d.size == 11 && d.start_with?("1")
    (d.size == 10) ? "+1#{d}" : nil
  end

  def flatten_keys(hash, prefix = nil, out = {})
    hash.each do |k, v|
      key = prefix ? "#{prefix}.#{k}" : k.to_s
      if (v.is_a?(Hash) || v.is_a?(Array)) && !v.empty?
        flatten_keys(v.is_a?(Array) ? v.each_with_index.to_h { |x, i| [i, x] } : v, key, out)
      else
        out[key] = v
      end
    end
    out
  end

  def merge_intervals(intervals)
    intervals.sort_by(&:first).each_with_object([]) do |(s, e), out|
      if out.any? && s <= out.last[1]
        out.last[1] = [out.last[1], e].max
      else
        out << [s, e]
      end
    end
  end

  def parse_query(str)
    return {} if str.empty?
    str.split("&").each_with_object({}) do |pair, h|
      k, v = pair.split("=", 2)
      k = URI.decode_www_form_component(k)
      v = v ? URI.decode_www_form_component(v) : ""
      h[k] = h.key?(k) ? Array(h[k]) + [v] : v
    end
  end

  ONES = %w[zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen].freeze
  TENS = %w[_ _ twenty thirty forty fifty sixty seventy eighty ninety].freeze

  def below_thousand(n)
    parts = []
    if n >= 100
      parts << "#{ONES[n / 100]} hundred"
      n %= 100
    end
    if n >= 20
      parts << ((n % 10).zero? ? TENS[n / 10] : "#{TENS[n / 10]}-#{ONES[n % 10]}")
    elsif n.positive?
      parts << ONES[n]
    end
    parts.join(" ")
  end

  def int_to_words(n)
    return "zero" if n.zero?
    thousands, rest = n.divmod(1000)
    [thousands.positive? ? "#{below_thousand(thousands)} thousand" : nil, rest.positive? ? below_thousand(rest) : nil].compact.join(" ")
  end

  def version_bump(version, part)
    core, pre = version.split("-", 2)
    ma, mi, pa = core.split(".").map(&:to_i)
    case part
    when "major" then "#{ma + 1}.0.0"
    when "minor" then "#{ma}.#{mi + 1}.0"
    else pre ? "#{ma}.#{mi}.#{pa}" : "#{ma}.#{mi}.#{pa + 1}"
    end
  end

  def dedupe_words(words)
    words.uniq(&:downcase)
  end

  def time_ago(seconds)
    if seconds < 45 then "just now"
    elsif seconds < 90 then "1 minute ago"
    elsif seconds < 45 * 60 then "#{(seconds / 60.0).round} minutes ago"
    elsif seconds < 90 * 60 then "1 hour ago"
    elsif seconds < 22 * 3600 then "#{(seconds / 3600.0).round} hours ago"
    elsif seconds < 36 * 3600 then "yesterday"
    else "#{(seconds / 86_400.0).round} days ago"
    end
  end

  def mask_email(email)
    return nil unless email.count("@") == 1
    local, domain = email.split("@", -1)
    return nil if local.empty? || domain.empty?
    masked = (local.size <= 2) ? "*" * local.size : local[0] + "*" * (local.size - 2) + local[-1]
    "#{masked}@#{domain}"
  end

  def chunk_by_sum(nums, max)
    nums.each_with_object([]) do |n, out|
      if out.any? && out.last.sum + n <= max && out.last.sum <= max
        out.last << n
      else
        out << [n]
      end
    end
  end

  def camel_to_snake(str)
    str.gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2').gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
  end

  def next_weekday(date_string, weekday)
    target = Date::DAYNAMES.index(weekday.capitalize)
    d = Date.iso8601(date_string) + 1
    d += 1 until d.wday == target
    d.iso8601
  end

  def business_days(from, to)
    a, b = Date.iso8601(from), Date.iso8601(to)
    return -business_days(to, from) if b < a
    ((a + 1)..b).count { |d| (1..5).cover?(d.wday) }
  end

  def word_wrap(text, width)
    lines = []
    current = +""
    text.split(" ").each do |word|
      if current.empty?
        current = word.dup
      elsif current.size + 1 + word.size <= width
        current << " " << word
      else
        lines << current
        current = word.dup
      end
    end
    lines << current unless current.empty?
    lines.join("\n")
  end

  def luhn_check_digit(digits)
    (0..9).find { |d| luhn_valid?("#{digits}#{d}") }
  end
end
