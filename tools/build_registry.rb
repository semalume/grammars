#!/usr/bin/env ruby
# frozen_string_literal: true

# Builds a Semalume registry index (semalume.registry, contract v1) from one
# or more bundle directories/manifests and their deterministic tarballs.
#
# bundles[] sorted by bundle_version, artifacts[] sorted by (kind, id, version),
# licenses aggregated per artifact license, provenance collected per artifact.

require "fileutils"
require "json"
require "optparse"

require_relative "lib/canonical_json"
require_relative "lib/data_support"
require_relative "lib/semver"

module BuildRegistry
  DEFAULT_BASE_URL = "https://www.semalume.org/data"
  DEFAULT_REGISTRY_VERSION = "1.0.0"
  SCHEMA_VERSION = "1.0.0"

  class RegistryError < StandardError; end

  module_function

  def build(options)
    base_url = Semalume::DataSupport.base_url(options[:base_url])
    Semalume::Semver.parse(options[:registry_version], context: "--registry-version")
    raise "no bundle directories provided" if options[:bundles].empty?

    records = options[:bundles].map { |path| load_bundle_record(path, options[:schema_dir]) }
    records.each { |record| record[:tarball] = find_tarball(record, options) }

    bundles = records.map do |record|
      manifest = record[:manifest]
      bundle_version = manifest["bundle_version"]
      {
        "bundle_version" => bundle_version,
        "vocabulary_version" => manifest["vocabulary_version"],
        "runtime_compat" => manifest["runtime_compat"],
        "checksum" => manifest["checksum"],
        "manifest_url" => "#{base_url}/bundles/#{bundle_version}/semalume.bundle.json",
        "tarball_url" => "#{base_url}/bundles/#{bundle_version}.tar.gz",
        "tarball_sha256" => Semalume::DataSupport.sha256_file(record[:tarball])
      }
    end.sort_by { |bundle| Semalume::Semver.sort_key(bundle["bundle_version"]) }

    artifacts_by_key = {}
    provenance_by_key = {}
    records.each do |record|
      Array(record[:manifest]["entries"]).each do |entry|
        artifact = entry.reject { |key, _value| key == "provenance" }
        key = [entry["kind"], entry["id"], entry["version"]]
        if artifacts_by_key.key?(key)
          existing = artifacts_by_key[key]
          unless Semalume::CanonicalJSON.generate(existing) == Semalume::CanonicalJSON.generate(artifact)
            raise RegistryError, "conflicting refs for #{entry["kind"]} #{entry["id"]} #{entry["version"]} across bundles"
          end
        else
          artifacts_by_key[key] = artifact
        end
        next unless entry["provenance"].is_a?(Hash)

        provenance_key = [entry["id"], entry["kind"], Semalume::CanonicalJSON.generate(entry["provenance"])]
        provenance_by_key[provenance_key] ||= {
          "id" => entry["id"],
          "kind" => entry["kind"],
          "provenance" => entry["provenance"]
        }
      end
    end

    artifacts = artifacts_by_key.values.sort_by do |artifact|
      [artifact["kind"], artifact["id"], Semalume::Semver.sort_key(artifact["version"])]
    end

    licenses = Hash.new(0)
    artifacts.each do |artifact|
      license = artifact["license"]
      Array(license).compact.uniq.each { |name| licenses[name.to_s] += 1 }
    end

    provenance = provenance_by_key.values
      .sort_by { |record| [record["id"], record["kind"].to_s] }
      .map { |record| { "id" => record["id"], "provenance" => record["provenance"] } }

    vocabulary = build_vocabulary(records, base_url)

    registry = {
      "kind" => "semalume.registry",
      "schema_version" => SCHEMA_VERSION,
      "registry_version" => options[:registry_version],
      "vocabulary_version" => vocabulary["version"],
      "bundles" => bundles,
      "artifacts" => artifacts,
      "vocabulary" => vocabulary,
      "licenses" => licenses.sort.to_h,
      "provenance" => provenance
    }
    if options[:signature]
      registry["signature"] = Semalume::DataSupport.load_json(options[:signature], what: "signature")
    end
    registry["mirrors"] = options[:mirrors] unless options[:mirrors].empty?

    errors = Semalume::DataSupport.validate_instance(registry, "registry.schema.json", schema_dir: options[:schema_dir])
    raise RegistryError, "registry index failed schema validation:\n#{errors.join("\n")}" unless errors.empty?

    Semalume::DataSupport.write_json(options[:out], registry)
    registry
  end

  def load_bundle_record(path, schema_dir)
    manifest, base_dir, manifest_path = Semalume::DataSupport.load_bundle_manifest(path)
    errors = Semalume::DataSupport.validate_instance(manifest, "bundle.schema.json", schema_dir: schema_dir)
    unless errors.empty?
      raise RegistryError, "#{manifest_path}: bundle manifest failed schema validation:\n#{errors.join("\n")}"
    end
    expected = Semalume::CanonicalJSON.checksum(manifest)
    if manifest["checksum"] != expected
      raise RegistryError, "#{manifest_path}: bundle checksum mismatch: manifest #{manifest["checksum"].inspect} != computed #{expected}"
    end
    { manifest: manifest, base_dir: base_dir, manifest_path: manifest_path }
  end

  def find_tarball(record, options)
    bundle_version = record[:manifest]["bundle_version"]
    tarballs = options[:tarballs].map { |path| File.expand_path(path) }
    Array(options[:tarball_dirs]).each do |dir|
      Dir.glob(File.join(File.expand_path(dir), "*.tar.gz")).sort.each { |path| tarballs << path }
    end
    tarballs = tarballs.select { |path| File.file?(path) }.uniq
    preferred_names = ["#{bundle_version}.tar.gz", "#{bundle_version}.tgz"]
    matches = tarballs.select { |path| preferred_names.include?(File.basename(path)) }
    if matches.empty? && options[:bundles].length == 1 && tarballs.length == 1
      matches = tarballs
    end
    if matches.empty?
      raise RegistryError,
            "no tarball for bundle_version #{bundle_version} (pass --tarball PATH named #{bundle_version}.tar.gz)"
    end
    raise RegistryError, "multiple tarballs for bundle_version #{bundle_version}: #{matches.join(", ")}" if matches.length > 1

    matches.first
  end

  def build_vocabulary(records, base_url)
    keys = records.map do |record|
      manifest = record[:manifest]
      vocabulary = manifest["vocabulary"] || {}
      [
        manifest["vocabulary_version"],
        vocabulary["sha256"],
        File.basename(vocabulary["path"].to_s)
      ]
    end.uniq
    if keys.length > 1
      raise RegistryError, "bundles disagree on vocabulary: #{keys.inspect}"
    end

    records.each do |record|
      manifest = record[:manifest]
      relative = manifest.dig("vocabulary", "path").to_s
      path = File.join(record[:base_dir], relative)
      next unless File.file?(path)

      actual = Semalume::DataSupport.sha256_file(path)
      expected = manifest.dig("vocabulary", "sha256")
      if actual != expected
        raise RegistryError, "#{path}: vocabulary sha256 mismatch: bundle #{expected.inspect} != actual #{actual}"
      end
    end

    version, sha256, basename = keys.first
    {
      "version" => version,
      "url" => Semalume::DataSupport.object_url(base_url, sha256, basename),
      "sha256" => sha256
    }
  end

  def main(argv)
    options = {
      bundles: [],
      tarballs: [],
      tarball_dirs: [],
      mirrors: [],
      out: "index.json",
      base_url: DEFAULT_BASE_URL,
      registry_version: DEFAULT_REGISTRY_VERSION,
      signature: nil,
      schema_dir: Semalume::DataSupport.default_schema_dir
    }
    OptionParser.new do |parser|
      parser.banner = "usage: ruby tools/build_registry.rb --bundle-dir DIR --tarball PATH --out FILE [options]"
      parser.on("--bundle-dir DIR", "Bundle directory or manifest (repeatable)") { |value| options[:bundles] << value }
      parser.on("--bundle PATH", "Alias for --bundle-dir") { |value| options[:bundles] << value }
      parser.on("--tarball PATH", "Bundle tarball (repeatable; named <bundle_version>.tar.gz)") { |value| options[:tarballs] << value }
      parser.on("--tarball-dir DIR", "Directory containing <bundle_version>.tar.gz tarballs") { |value| options[:tarball_dirs] << value }
      parser.on("--out FILE", "Registry index output path (default index.json)") { |value| options[:out] = value }
      parser.on("--base-url URL", "Registry base URL (default #{DEFAULT_BASE_URL})") { |value| options[:base_url] = value }
      parser.on("--registry-version VERSION", "registry_version x.y.z (default #{DEFAULT_REGISTRY_VERSION})") { |value| options[:registry_version] = value }
      parser.on("--signature FILE", "Optional signature JSON object") { |value| options[:signature] = value }
      parser.on("--mirror URL", "Optional mirror base URL (repeatable)") { |value| options[:mirrors] << value }
      parser.on("--schema-dir DIR", "JSON Schema directory") { |value| options[:schema_dir] = value }
    end.parse!(argv)
    options[:bundles].concat(argv)
    raise "no bundle directories provided" if options[:bundles].empty?

    registry = build(options)
    puts "wrote #{options[:out]} (#{registry["bundles"].length} bundle(s), #{registry["artifacts"].length} artifact(s))"
    0
  rescue OptionParser::ParseError, ArgumentError, RuntimeError, RegistryError, Errno::ENOENT => e
    warn "error: #{e.message}"
    1
  end
end

exit(BuildRegistry.main(ARGV)) if $PROGRAM_NAME == __FILE__
