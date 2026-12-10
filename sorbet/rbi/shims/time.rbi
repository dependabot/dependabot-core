# typed: strong
# frozen_string_literal: true

class Time
  # Ruby accepts timestamp strings and coerces float years.
  sig do
    params(
      year: T.any(Integer, Float, String),
      month: T.any(Integer, String),
      day: T.any(Integer, String),
      hour: T.any(Integer, String),
      min: T.any(Integer, String),
      sec: T.any(Numeric, String),
      tz: T.any(Numeric, String)
    ).void
  end
  # rubocop:disable-next Metrics/ParameterLists, Naming/MethodParameterName -- Mirrors Ruby's constructor interface.
  def initialize(year = 0, month = 1, day = 1, hour = 0, min = 0, sec = 0, tz = 0); end
end
