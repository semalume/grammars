#!/usr/bin/env ruby
# frozen_string_literal: true

# Schema-diff gate between the canonical contract metamodel
# (models/contracts.json), the generated JSON Schemas under schema/, and the
# shared runtime conformance fixtures under conformance/ consumed by the
# Rust, Python, TypeScript and Ruby tests.
#
# Usage:
#   ruby tools/contracts_sync.rb --check
#   ruby tools/contracts_sync.rb --write   (refresh schemas and fixture profiles from model)

require "json"
require "optparse"

require_relative "lib/canonical_json"

module ContractsSync
  ROOT = File.expand_path("..", __dir__)
  MODEL_PATH = File.join(ROOT, "models", "contracts.json")

  module_function

  def load_json(path)
    JSON.parse(File.read(path))
  rescue Errno::ENOENT
    raise "#{path}: file not found"
  rescue JSON::ParserError => e
    raise "#{path}: invalid JSON: #{e.message}"
  end

  SCHEMA_FILES = {
    "format_result" => {
      "path" => "schema/format-result.schema.json",
      "id" => "https://semalume.org/schema/format-result.schema.json",
      "title" => "Semalume format result"
    },
    "engine_error" => {
      "path" => "schema/engine-error.schema.json",
      "id" => "https://semalume.org/schema/engine-error.schema.json",
      "title" => "Semalume engine error payload"
    }
  }.freeze

  def generated_schema(contract, meta)
    {
      "$schema" => "https://json-schema.org/draft/2020-12/schema",
      "$id" => meta["id"],
      "title" => meta["title"]
    }.merge(contract["schema"] || {})
  end

  def validate_model(model)
    errors = []
    errors << "model kind must be semalume.contracts" unless model["kind"] == "semalume.contracts"
    errors << "model schema_version must be 1.0.0" unless model["schema_version"] == "1.0.0"
    contracts = model["contracts"]
    errors << "model contracts must be an object" unless contracts.is_a?(Hash)
    return errors unless contracts.is_a?(Hash)

    format = contracts["format_result"]
    if format.is_a?(Hash)
      errors << "format_result result_fields must be non-empty" unless format["result_fields"].is_a?(Array) && !format["result_fields"].empty?
      errors << "format_result edit_fields must be non-empty" unless format["edit_fields"].is_a?(Array) && !format["edit_fields"].empty?
      errors.concat(validate_format_schema(format))
    else
      errors << "format_result contract missing"
    end
    error = contracts["engine_error"]
    if error.is_a?(Hash)
      errors << "engine_error payload_fields must be non-empty" unless error["payload_fields"].is_a?(Array) && !error["payload_fields"].empty?
      codes = error["codes"]
      errors << "engine_error codes must be a unique non-empty string list" unless codes.is_a?(Array) && !codes.empty? && codes.uniq.length == codes.length && codes.all? { |code| code.is_a?(String) }
      errors.concat(validate_error_schema(error))
    else
      errors << "engine_error contract missing"
    end
    errors
  end

  def validate_format_schema(contract)
    schema = contract["schema"]
    return ["format_result schema missing"] unless schema.is_a?(Hash)

    errors = []
    properties = schema["properties"] || {}
    errors << "format_result schema properties must match result_fields" unless properties.keys.sort == Array(contract["result_fields"]).sort
    errors << "format_result schema must require every result field" unless Array(schema["required"]).sort == Array(contract["result_fields"]).sort
    errors << "format_result kind const differs from kind_value" unless properties.dig("kind", "const") == contract["kind_value"]
    errors << "format_result mode enum differs from modes" unless properties.dig("mode", "enum") == contract["modes"]
    edit = schema.dig("$defs", "edit")
    errors << "format_result $defs.edit missing" unless edit.is_a?(Hash)
    if edit.is_a?(Hash)
      edit_properties = edit["properties"] || {}
      errors << "format_result edit properties must match edit_fields" unless edit_properties.keys.sort == Array(contract["edit_fields"]).sort
      errors << "format_result edit must require every edit field" unless Array(edit["required"]).sort == Array(contract["edit_fields"]).sort
    end
    errors
  end

  def validate_error_schema(contract)
    schema = contract["schema"]
    return ["engine_error schema missing"] unless schema.is_a?(Hash)

    errors = []
    properties = schema["properties"] || {}
    errors << "engine_error schema properties must match payload_fields" unless properties.keys.sort == Array(contract["payload_fields"]).sort
    errors << "engine_error schema must require every payload field" unless Array(schema["required"]).sort == Array(contract["payload_fields"]).sort
    errors << "engine_error schema_version const differs from schema_version" unless properties.dig("schema_version", "const") == contract["schema_version"]
    errors << "engine_error code enum differs from codes" unless properties.dig("code", "enum") == contract["codes"]
    errors
  end

  def expected_format_profile(contract)
    {
      "result_fields" => contract["result_fields"],
      "edit_fields" => contract["edit_fields"],
      "kind" => contract["kind_value"],
      "modes" => contract["modes"]
    }
  end

  def expected_error_profile(contract)
    {
      "schema_version" => contract["schema_version"],
      "payload_fields" => contract["payload_fields"],
      "codes" => contract["codes"]
    }
  end

  def check(model)
    errors = validate_model(model)
    return errors unless errors.empty?

    contracts = model["contracts"]
    format_contract = contracts["format_result"]
    format_path = File.join(ROOT, format_contract["fixture"])
    format_fixture = load_json(format_path)
    errors << "#{format_contract["fixture"]}: kind mismatch" unless format_fixture["kind"] == format_contract["fixture_kind"]
    expected = expected_format_profile(format_contract)
    expected.each do |key, value|
      errors << "#{format_contract["fixture"]}: profile.#{key} differs from models/contracts.json" unless format_fixture.dig("profile", key) == value
    end
    Array(format_fixture["vectors"]).each do |vector|
      errors << "#{format_contract["fixture"]}: vector #{vector["name"]} mode invalid" unless format_contract["modes"].include?(vector["mode"])
      errors << "#{format_contract["fixture"]}: vector #{vector["name"]} lacks formatted" unless vector.key?("formatted")
    end

    SCHEMA_FILES.each do |name, meta|
      contract = contracts[name]
      path = File.join(ROOT, meta["path"])
      expected_schema = generated_schema(contract, meta)
      if !File.file?(path)
        errors << "#{meta["path"]}: missing generated schema"
      elsif load_json(path) != expected_schema
        errors << "#{meta["path"]}: schema differs from models/contracts.json"
      end
    end

    error_contract = contracts["engine_error"]
    error_path = File.join(ROOT, error_contract["fixture"])
    error_fixture = load_json(error_path)
    errors << "#{error_contract["fixture"]}: kind mismatch" unless error_fixture["kind"] == error_contract["fixture_kind"]
    expected_error = expected_error_profile(error_contract)
    expected_error.each do |key, value|
      errors << "#{error_contract["fixture"]}: profile.#{key} differs from models/contracts.json" unless error_fixture.dig("profile", key) == value
    end
    Array(error_fixture["vectors"]).each do |vector|
      unless error_contract["codes"].include?(vector["code"])
        errors << "#{error_contract["fixture"]}: vector #{vector["name"]} uses unknown code #{vector["code"].inspect}"
      end
      errors << "#{error_contract["fixture"]}: vector #{vector["name"]} details must be an object" unless vector["details"].is_a?(Hash)
    end
    errors
  end

  def write(model)
    errors = validate_model(model)
    raise errors.join("\n") unless errors.empty?

    contracts = model["contracts"]
    SCHEMA_FILES.each do |name, meta|
      path = File.join(ROOT, meta["path"])
      File.write(path, JSON.pretty_generate(generated_schema(contracts[name], meta)) + "\n")
    end
    {
      contracts["format_result"] => expected_format_profile(contracts["format_result"]),
      contracts["engine_error"] => expected_error_profile(contracts["engine_error"])
    }.each do |contract, profile|
      path = File.join(ROOT, contract["fixture"])
      fixture = load_json(path)
      fixture["profile"] = profile
      File.write(path, Semalume::CanonicalJSON.pretty(fixture))
    end
  end

  def main(argv)
    check_only = false
    write_mode = false
    OptionParser.new do |opts|
      opts.banner = "usage: ruby tools/contracts_sync.rb [--check|--write]"
      opts.on("--check", "fail when conformance fixtures drift from the metamodel") { check_only = true }
      opts.on("--write", "update fixture profiles from the metamodel") { write_mode = true }
    end.parse!(argv)
    model = load_json(MODEL_PATH)
    if write_mode
      write(model)
      puts "updated conformance fixture profiles from models/contracts.json"
      0
    else
      errors = check(model)
      if errors.empty?
        puts "contract metamodel: OK"
        0
      else
        errors.each { |error| warn "contract drift: #{error}" }
        1
      end
    end
  rescue OptionParser::ParseError, RuntimeError => e
    warn "error: #{e.message}"
    1
  end
end

exit(ContractsSync.main(ARGV)) if $PROGRAM_NAME == __FILE__
