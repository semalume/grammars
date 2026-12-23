#!/usr/bin/env ruby
# frozen_string_literal: true

# Resolves a semalume.collection against one or more bundle manifests (or
# bundle directories) using the contract v1 semver constraint grammar, and
# emits a pinned semalume.lock. With --verify LOCK, re-resolves the same
# collection and reports deterministic mismatches (missing entry, version
# mismatch, checksum mismatch, ...) exiting 1.

require "json"
require "optparse"

require_relative "lib/canonical_json"
require_relative "lib/data_support"
require_relative "lib/semver"

module ResolveCollection
  SCHEMA_VERSION = "1.0.0"
  KINDS = %w[language theme formatting].freeze

  class ResolutionError < StandardError; end

  module_function

  def load_bundle(path, schema_dir)
    manifest, _base_dir, manifest_path = Semalume::DataSupport.load_bundle_manifest(path)
    errors = Semalume::DataSupport.validate_instance(manifest, "bundle.schema.json", schema_dir: schema_dir)
    unless errors.empty?
      raise ResolutionError, "#{manifest_path}: bundle manifest failed schema validation:\n#{errors.join("\n")}"
    end
    expected = Semalume::CanonicalJSON.checksum(manifest)
    if manifest["checksum"] != expected
      raise ResolutionError, "#{manifest_path}: bundle checksum mismatch: manifest #{manifest["checksum"].inspect} != computed #{expected}"
    end
    manifest
  end

  def resolve(collection, bundles, include_embedded_override: nil, schema_dir: Semalume::DataSupport.default_schema_dir)
    errors = Semalume::DataSupport.validate_instance(collection, "collection.schema.json", schema_dir: schema_dir)
    raise ResolutionError, "collection failed schema validation:\n#{errors.join("\n")}" unless errors.empty?

    alias_map = collection["aliases"] || {}
    available = Semalume::DataSupport.available_versions(bundles, action: "resolve")
    selected = {}

    { "language" => collection["languages"], "theme" => collection["themes"],
      "formatting" => collection["formatting"] }.each do |kind, requirements|
      next if requirements.nil? || requirements.empty?

      grouped = {}
      requirements.each do |requirement|
        raw_id = requirement["id"]
        id = alias_map.key?(raw_id) ? alias_map[raw_id] : raw_id
        (grouped[id] ||= []) << requirement["version"]
      end

      grouped.keys.sort.each do |id|
        constraints = grouped[id]
        parsed_constraints = constraints.map do |constraint|
          begin
            Semalume::Semver.parse_constraint(constraint)
          rescue ArgumentError => e
            raise ResolutionError, "invalid version constraint for #{kind} #{id.inspect}: #{e.message}"
          end
        end
        candidates = available.dig(kind, id)
        if candidates.nil? || candidates.empty?
          raise ResolutionError, "no available #{kind} #{id.inspect} in provided bundle(s)"
        end
        matching = candidates.select do |version, _ref|
          tuple = Semalume::Semver.parse(version)
          parsed_constraints.all? do |comparators|
            comparators == :any ||
              comparators.all? { |operator, target| Semalume::Semver.compare_operator(operator, tuple, target) }
          end
        end
        if matching.empty?
          available_versions = candidates.keys.sort_by { |version| Semalume::Semver.sort_key(version) }.join(", ")
          raise ResolutionError,
                "no version of #{kind} #{id.inspect} satisfies #{constraints.join(" and ").inspect} " \
                "(available: #{available_versions})"
        end
        _version, ref = matching.max_by { |version, _candidate| Semalume::Semver.sort_key(version) }
        selected[[kind, id]] = ref
      end
    end

    include_embedded = if include_embedded_override.nil?
                         collection.key?("include_embedded") ? collection["include_embedded"] : true
                       else
                         include_embedded_override
                       end
    pull_embedded_closure(selected, available) if include_embedded

    entries = selected.map { |_key, ref| lock_entry(ref) }.sort_by { |entry| [entry["kind"], entry["id"]] }
    top_bundle = bundles.max_by { |bundle| Semalume::Semver.sort_key(bundle["bundle_version"]) }

    lock = {
      "kind" => "semalume.lock",
      "schema_version" => SCHEMA_VERSION,
      "collection" => { "id" => collection["id"], "version" => collection["version"] },
      "bundle_version" => top_bundle["bundle_version"],
      "vocabulary_version" => top_bundle["vocabulary_version"],
      "entries" => entries
    }
    errors = Semalume::DataSupport.validate_instance(lock, "lockfile.schema.json", schema_dir: schema_dir)
    raise ResolutionError, "lockfile failed schema validation:\n#{errors.join("\n")}" unless errors.empty?

    lock
  end

  def pull_embedded_closure(selected, available)
    queue = []
    selected.each do |(kind, _id), ref|
      next unless kind == "language"

      Array(ref["embedded"]).each { |embedded_id| queue << [embedded_id, ref["id"]] }
    end
    processed = {}
    until queue.empty?
      embedded_id, parent_id = queue.shift
      next if processed[embedded_id]

      processed[embedded_id] = true
      existing = selected[["language", embedded_id]]
      if existing
        Array(existing["embedded"]).each do |nested|
          queue << [nested, embedded_id] unless processed[nested]
        end
        next
      end
      candidates = available.dig("language", embedded_id)
      if candidates.nil? || candidates.empty?
        raise ResolutionError, "embedded language #{embedded_id.inspect} required by #{parent_id.inspect} " \
                               "is not present in provided bundle(s)"
      end
      _version, ref = candidates.max_by { |version, _candidate| Semalume::Semver.sort_key(version) }
      selected[["language", embedded_id]] = ref
      Array(ref["embedded"]).each do |nested|
        queue << [nested, embedded_id] unless processed[nested]
      end
    end
  end

  def lock_entry(ref)
    entry = {
      "kind" => ref["kind"],
      "id" => ref["id"],
      "version" => ref["version"],
      "schema_version" => ref["schema_version"] || SCHEMA_VERSION,
      "checksum" => ref["checksum"]
    }
    if ref["file_sha256"].is_a?(Hash) && !ref["file_sha256"].empty?
      entry["file_sha256"] = ref["file_sha256"].sort.to_h
    end
    return entry unless ref["kind"] == "language"

    %w[grammar_checksum source_hash].each do |field|
      if ref[field].nil? || ref[field].to_s.empty?
        raise ResolutionError, "bundle entry for language #{ref["id"].inspect} is missing #{field}"
      end

      entry[field] = ref[field]
    end
    entry["embedded"] = Array(ref["embedded"]).uniq.sort
    entry
  end

  # Returns deterministic mismatch messages: missing/unexpected entries,
  # version mismatches, checksum mismatches (checksum, grammar_checksum,
  # source_hash) and embedded mismatches, ordered by (kind, id).
  def verify(lock, resolved, collection)
    mismatches = []
    locked_collection = lock["collection"] || {}
    if locked_collection["id"] != collection["id"] || locked_collection["version"] != collection["version"]
      mismatches << "collection mismatch: locked #{locked_collection["id"]}@#{locked_collection["version"]}, " \
                    "resolved #{collection["id"]}@#{collection["version"]}"
    end
    %w[bundle_version vocabulary_version].each do |field|
      next if lock[field] == resolved[field]

      mismatches << "#{field} mismatch: locked #{lock[field].inspect}, resolved #{resolved[field].inspect}"
    end

    locked_entries = {}
    Array(lock["entries"]).each do |entry|
      locked_entries[[entry["kind"], entry["id"]]] = entry
    end
    resolved_entries = {}
    Array(resolved["entries"]).each do |entry|
      resolved_entries[[entry["kind"], entry["id"]]] = entry
    end

    keys = (locked_entries.keys | resolved_entries.keys).sort_by { |kind, id| [kind.to_s, id.to_s] }
    keys.each do |key|
      locked = locked_entries[key]
      actual = resolved_entries[key]
      label = "#{key[0]} #{key[1]}"
      if locked.nil?
        mismatches << "missing entry: #{label} (resolved #{actual["version"]})"
        next
      end
      if actual.nil?
        mismatches << "unexpected entry: #{label} (locked #{locked["version"]})"
        next
      end
      if locked["version"] != actual["version"]
        mismatches << "version mismatch: #{label}: locked #{locked["version"]}, resolved #{actual["version"]}"
      end
      %w[checksum grammar_checksum source_hash].each do |field|
        next if locked[field] == actual[field]

        mismatches << "#{field} mismatch: #{label}: locked #{locked[field].inspect}, resolved #{actual[field].inspect}"
      end
      if locked["file_sha256"] != actual["file_sha256"]
        mismatches << "file_sha256 mismatch: #{label}: locked #{locked["file_sha256"].inspect}, " \
                      "resolved #{actual["file_sha256"].inspect}"
      end
      if locked["embedded"] != actual["embedded"]
        mismatches << "embedded mismatch: #{label}: locked #{locked["embedded"].inspect}, resolved #{actual["embedded"].inspect}"
      end
    end
    mismatches
  end

  def main(argv)
    options = {
      bundles: [],
      out: "semalume.lock.json",
      include_embedded: nil,
      schema_dir: Semalume::DataSupport.default_schema_dir
    }
    OptionParser.new do |parser|
      parser.banner = "usage: ruby tools/resolve_collection.rb --collection FILE --bundle PATH [--out FILE | --verify FILE]"
      parser.on("--collection FILE", "Collection manifest JSON") { |value| options[:collection] = value }
      parser.on("--bundle PATH", "Bundle manifest or bundle directory (repeatable)") { |value| options[:bundles] << value }
      parser.on("--out FILE", "Lockfile output path (default semalume.lock.json)") { |value| options[:out] = value }
      parser.on("--verify FILE", "Re-resolve and compare against an existing lockfile") { |value| options[:verify] = value }
      parser.on("--include-embedded", "Force the embedded closure to be included") { options[:include_embedded] = true }
      parser.on("--no-include-embedded", "Do not pull in the embedded closure") { options[:include_embedded] = false }
      parser.on("--schema-dir DIR", "JSON Schema directory") { |value| options[:schema_dir] = value }
    end.parse!(argv)
    raise "--collection FILE is required" unless options[:collection]
    raise "--bundle PATH is required" if options[:bundles].empty?
    raise "unexpected arguments: #{argv.join(" ")}" unless argv.empty?

    collection = Semalume::DataSupport.load_json(options[:collection], what: "collection")
    bundles = options[:bundles].map { |path| load_bundle(path, options[:schema_dir]) }
    resolved = resolve(collection, bundles,
                       include_embedded_override: options[:include_embedded],
                       schema_dir: options[:schema_dir])

    if options[:verify]
      locked = Semalume::DataSupport.load_json(options[:verify], what: "lockfile")
      mismatches = verify(locked, resolved, collection)
      if mismatches.empty?
        puts "ok: #{options[:verify]} matches #{collection["id"]}@#{collection["version"]} " \
             "(#{resolved["entries"].length} entries)"
        0
      else
        mismatches.each { |message| puts message }
        1
      end
    else
      Semalume::DataSupport.write_json(options[:out], resolved)
      puts "wrote #{options[:out]} (#{resolved["entries"].length} entries)"
      0
    end
  rescue OptionParser::ParseError, ArgumentError, RuntimeError, ResolutionError, Errno::ENOENT => e
    warn "error: #{e.message}"
    1
  end
end

exit(ResolveCollection.main(ARGV)) if $PROGRAM_NAME == __FILE__
