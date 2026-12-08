# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"

# Builds crates.io sparse index URLs and responses from crates.io API fixtures.
module CratesIndex
  extend T::Sig

  sig { params(name: String).returns(String) }
  def self.url(name)
    name = name.downcase
    path = case name.length
           when 1, 2 then "#{name.length}/#{name}"
           when 3 then "3/#{name[0]}/#{name}"
           else "#{name[0..1]}/#{name[2..3]}/#{name}"
           end
    "https://index.crates.io/#{path}"
  end

  sig { params(name: String, api_response: String).returns(String) }
  def self.response_from_api(name, api_response)
    releases = T.cast(JSON.parse(api_response).fetch("versions", []), T::Array[T::Hash[String, T.anything]])
    releases.map do |release|
      {
        "name" => name,
        "vers" => release.fetch("num"),
        "yanked" => release.fetch("yanked"),
        "pubtime" => release.fetch("created_at")
      }.to_json
    end.join("\n")
  end
end
