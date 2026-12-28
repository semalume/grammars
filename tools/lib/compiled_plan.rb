# frozen_string_literal: true

# Validation for canonical `semalume.compiled-plan` JSON artifacts.

require "json"

require_relative "canonical_json"
require_relative "data_support"

module Semalume
  module CompiledPlan
    SHA_PATTERN = /\Asha256:[0-9a-f]{64}\z/

    module_function

    def load(path, what: "compiled plan")
      Semalume::DataSupport.load_json(path, what: what)
    end

    def validate(plan, language_id: nil, grammar_checksum: nil, semantics_checksum: nil, source_hash: nil)
      raise "compiled plan must be a JSON object" unless plan.is_a?(Hash)
      raise "compiled plan kind #{plan["kind"].inspect} is not semalume.compiled-plan" unless plan["kind"] == "semalume.compiled-plan"
      unless plan["schema_version"].is_a?(String) && plan["schema_version"].start_with?("1.")
        raise "compiled plan schema_version #{plan["schema_version"].inspect} is unsupported"
      end
      raise "compiled plan plan_format_version must be 1" unless plan["plan_format_version"] == 1
      raise "compiled plan is missing codegen_version" unless plan["codegen_version"].is_a?(String) && !plan["codegen_version"].empty?
      main_language = plan["main_language"]
      raise "compiled plan is missing main_language" unless main_language.is_a?(String) && !main_language.empty?
      if language_id && main_language != language_id
        raise "compiled plan main_language #{main_language.inspect} does not match language #{language_id.inspect}"
      end
      expected = Semalume::CanonicalJSON.checksum(plan)
      raise "compiled plan checksum mismatch: declared #{plan["checksum"].inspect}, computed #{expected}" unless plan["checksum"] == expected

      languages = plan["languages"]
      raise "compiled plan languages must be a non-empty array" unless languages.is_a?(Array) && !languages.empty?
      ids = languages.map { |entry| entry.is_a?(Hash) ? entry["id"] : nil }
      raise "compiled plan languages must all have string ids" unless ids.all? { |id| id.is_a?(String) && !id.empty? }
      raise "compiled plan languages contain duplicates" unless ids.uniq.length == ids.length
      raise "compiled plan main_language #{main_language.inspect} is not listed" unless ids.include?(main_language)

      sources = plan["sources"]
      raise "compiled plan sources must be a non-empty array" unless sources.is_a?(Array) && !sources.empty?
      if language_id
        source = sources.find { |entry| entry.is_a?(Hash) && entry["language"] == language_id }
        raise "compiled plan sources do not include language #{language_id.inspect}" if source.nil?

        {
          "grammar_checksum" => grammar_checksum,
          "semantics_checksum" => semantics_checksum,
          "source_hash" => source_hash
        }.each do |field, expected_value|
          next if expected_value.nil?

          actual = source[field]
          raise "compiled plan #{field} #{actual.inspect} does not match language artifact #{expected_value.inspect}" unless actual == expected_value
        end
        sources.each do |entry|
          next unless entry.is_a?(Hash)

          %w[grammar_checksum semantics_checksum source_hash].each do |field|
            value = entry[field]
            raise "compiled plan source #{entry["language"].inspect} has invalid #{field}" unless value.is_a?(String) && SHA_PATTERN.match?(value)
          end
        end
      end
      plan
    end

    def validate_file(path, **options)
      validate(load(path, what: "compiled plan #{path}"), **options)
    end
  end
end
