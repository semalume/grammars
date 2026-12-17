# frozen_string_literal: true

# Canonical JSON + checksum helper shared by Semalume tooling.
# Matches the Parsanol artifact convention: recursively key-sorted objects,
# no insignificant whitespace, UTF-8 strings, integers only.

require "digest"
require "json"

module Semalume
  module CanonicalJSON
    module_function

    def canonicalize(object)
      case object
      when Hash
        object.keys.map(&:to_s).sort.each_with_object({}) do |key, out|
          value = object.key?(key) ? object[key] : object[key.to_sym]
          out[key] = canonicalize(value)
        end
      when Array
        object.map { |value| canonicalize(value) }
      else
        object
      end
    end

    def generate(object)
      JSON.generate(canonicalize(object))
    end

    def checksum(envelope, excluded: ["checksum"])
      payload = envelope.reject { |key, _value| excluded.include?(key.to_s) }
      "sha256:#{Digest::SHA256.hexdigest(generate(payload))}"
    end

    def with_checksum(envelope, excluded: ["checksum"])
      value = envelope.merge("checksum" => checksum(envelope, excluded: excluded))
      canonicalize(value)
    end

    def pretty(object)
      JSON.pretty_generate(canonicalize(object)) + "\n"
    end
  end
end
