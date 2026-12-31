# frozen_string_literal: true

# Shared helpers for the Semalume data distribution manifests and tools:
# canonical JSON I/O, sha256 helpers, content-addressed object URLs and
# schema validation.

require "digest"
require "fileutils"
require "json"

require_relative "canonical_json"
require_relative "json_schema"

module Semalume
  module DataSupport
    SCHEMA_FOR_KIND = {
      "semalume.bundle" => "bundle.schema.json",
      "semalume.collection" => "collection.schema.json",
      "semalume.lock" => "lockfile.schema.json",
      "semalume.registry" => "registry.schema.json",
      "semalume.cache-index" => "cache-index.schema.json",
      "semalume.language" => "language-manifest.schema.json",
      "semalume.semantics" => "semantics-package.schema.json",
      "semalume.corpus" => "corpus.schema.json",
      "semalume.formatting" => "formatting-model.schema.json",
      "semalume.formatting-corpus" => "formatting-corpus.schema.json",
      "semalume.formatting-differential" => "formatting-differential.schema.json",
      "semalume.format-parity" => "format-parity.schema.json",
      "semalume.format-perf-budgets" => "format-perf-budgets.schema.json",
      "semalume.semantic-lint" => "semantic-lint.schema.json",
      "semalume.parsanol-grammars" => "parsanol-grammars.schema.json",
      "semalume.compiled-plan" => "compiled-plan.schema.json",
      "semalume.perf-budgets" => "perf-budgets.schema.json",
      "semalume.competitive-benchmark-receipt" => "benchmark-competitive.schema.json",
      "semalume.capability-matrix" => "capability-matrix.schema.json",
      "semalume.conformance-badges" => "conformance-badges.schema.json",
      "semalume.priority-languages" => "priority-languages.schema.json",
      "semalume.semantic-depth-blockers" => "semantic-depth-blockers.schema.json"
    }.freeze

    module_function

    def default_schema_dir
      File.expand_path("../../schema", __dir__)
    end

    def load_json(path, what: nil)
      JSON.parse(File.read(path))
    rescue Errno::ENOENT
      raise "#{what || path}: file not found (#{path})"
    rescue JSON::ParserError => e
      raise "#{what || path}: invalid JSON: #{e.message}"
    end

    def write_json(path, data)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, Semalume::CanonicalJSON.pretty(data))
      path
    end

    def sha256_hex_file(path)
      Digest::SHA256.file(path).hexdigest
    end

    def sha256_file(path)
      "sha256:#{sha256_hex_file(path)}"
    end

    def sha256_hex(sha256_tagged)
      sha256_tagged.to_s.sub(/\Asha256:/, "")
    end

    def base_url(value)
      value.to_s.sub(%r{/+\z}, "")
    end

    # Immutable content-addressed URL:
    # <base>/objects/sha256/<file-bytes-hex>/<basename>
    def object_url(base, sha256_tagged, basename)
      "#{base_url(base)}/objects/sha256/#{sha256_hex(sha256_tagged)}/#{basename}"
    end

    def schema_for_kind(kind)
      SCHEMA_FOR_KIND[kind]
    end

    def load_schema(schema_path)
      @schema_cache ||= {}
      @schema_cache[schema_path] ||= load_json(schema_path, what: "schema #{schema_path}")
    end

    def schema_errors(instance, schema_path)
      Semalume::JsonSchema.validate(instance, load_schema(schema_path))
    end

    def validate_instance(instance, schema_filename, schema_dir: default_schema_dir)
      schema_errors(instance, File.join(schema_dir, schema_filename))
    end

    def load_bundle_manifest(path)
      manifest_path = File.directory?(path) ? File.join(path, "semalume.bundle.json") : path
      [load_json(manifest_path, what: "bundle manifest"), File.dirname(manifest_path), manifest_path]
    end

    # Returns [entries_by_key, bundle_manifests] where
    # entries_by_key is kind => id => { version => ref }.
    def available_versions(bundles, action: "resolve")
      index = {}
      bundles.each do |bundle|
        Array(bundle["entries"]).each do |entry|
          kind = entry["kind"]
          id = entry["id"]
          version = entry["version"]
          bucket = (index[kind] ||= {}).fetch(id, nil)
          bucket ||= (index[kind][id] = {})
          existing = bucket[version]
          if existing && existing["checksum"] != entry["checksum"]
            raise "#{action}: conflicting checksums for #{kind} #{id} #{version}: " \
                  "#{existing["checksum"]} vs #{entry["checksum"]}"
          end
          bucket[version] ||= entry
        end
      end
      index
    end
  end
end
