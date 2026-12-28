#!/usr/bin/env ruby
# frozen_string_literal: true

# Validates one or more Semalume manifest JSON files against their JSON Schema
# in schema/ (selected by the manifest's kind field; override with --schema).

require "json"
require "optparse"

require_relative "lib/compiled_plan"
require_relative "lib/data_support"
require_relative "lib/json_schema"

module ValidateManifests
  module_function

  def validate_file(path, schema_dir:, schema_override: nil)
    data = Semalume::DataSupport.load_json(path)
    schema_path = if schema_override
                    schema_override
                  else
                    schema_name = Semalume::DataSupport.schema_for_kind(data["kind"])
                    if schema_name.nil?
                      return ["unknown manifest kind #{data["kind"].inspect} (use --schema FILE)"]
                    end

                    File.join(schema_dir, schema_name)
                  end
    unless File.file?(schema_path)
      return ["schema file not found: #{schema_path}"]
    end

    errors = Semalume::DataSupport.schema_errors(data, schema_path)
    return errors unless errors.empty?
    if data["kind"] == "semalume.compiled-plan"
      begin
        Semalume::CompiledPlan.validate(data)
      rescue StandardError => e
        return [e.message]
      end
    end
    []
  rescue RuntimeError => e
    [e.message]
  end

  def main(argv)
    options = {
      schema_dir: Semalume::DataSupport.default_schema_dir,
      schema: nil
    }
    OptionParser.new do |parser|
      parser.banner = "usage: ruby tools/validate_manifests.rb [--schema FILE] [--schema-dir DIR] FILE..."
      parser.on("--schema FILE", "Validate against this JSON Schema file instead of the kind mapping") { |value| options[:schema] = value }
      parser.on("--schema-dir DIR", "JSON Schema directory") { |value| options[:schema_dir] = value }
    end.parse!(argv)
    raise "at least one manifest file is required" if argv.empty?

    failed = false
    argv.each do |path|
      errors = validate_file(path, schema_dir: options[:schema_dir], schema_override: options[:schema])
      if errors.empty?
        puts "valid: #{path}"
      else
        failed = true
        errors.each { |message| warn "error: #{path}: #{message}" }
      end
    end
    failed ? 1 : 0
  rescue OptionParser::ParseError, RuntimeError, Errno::ENOENT => e
    warn "error: #{e.message}"
    1
  end
end

exit(ValidateManifests.main(ARGV)) if $PROGRAM_NAME == __FILE__
