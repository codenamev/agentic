class Pricing
  RATE = 3
  def self.call(i) = Rounder.call(i * RATE)
end
