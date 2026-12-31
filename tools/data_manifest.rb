#!/usr/bin/env ruby
# frozen_string_literal: true

# Builds and verifies the canonical data-build manifest consumed by the gem
# release, the site data snapshot refresh, and data contract tests.
#
# A canonical data artifact directory holds two trees built from one compiled
# artifact set:
#   artifacts/...  compiled artifacts packaged into the Ruby gem
#   registry/...   bundle manifest, tarball and registry index for the site
# plus SHA256SUMS (sha256sum -c compatible) and manifest.json (canonical
# metadata, per-file checksums, tree digests and manifest checksum).
#
# Usage:
#   ruby tools/data_manifest.rb create --root DIR --out DIR/manifest.json \
#     [--bundle-version V] [--registry-version V] \
#     [--source KIND=REPO@COMMIT ...] [--tool NAME=VERSION ...]
#   ruby tools/data_manifest.rb verify --root DIR [--manifest PATH]

require "digest"
require "fileutils"
require "json"
require "optparse"

require_relative "lib/canonical_json"
require_relative "lib/data_support"

module DataManifest
  KIND = "semalume.data-build"
  SCHEMA_VERSION = "1.0.0"
  TREES = %w[artifacts registry].freeze
  MANIFEST_NAME = "manifest.json"
  CHECKSUMS_NAME = "SHA256SUMS"
  ATTESTATION_PREDICATE = "https://slsa.dev/provenance/v1"
  ATTESTATION_VERIFY = "gh attestation verify <file> --repo <repository that ran the data-build workflow> --signer-workflow semalume/grammars/.github/workflows/data-build.yml"

  class Error < StandardError; end

  module_function

  # Provenance pointers recorded in the manifest. Static for a given bundle
  # version so a rebuild produces identical manifest bytes; the attestation
  # itself is issued by the workflow run that builds the artifact.
  def provenance(bundle_version)
    version = bundle_version.to_s
    version = "<bundle_version>" if version.empty?
    {
      "attestation" => {
        "predicate_type" => ATTESTATION_PREDICATE,
        "workflow" => ".github/workflows/data-build.yml",
        "subjects" => [
          MANIFEST_NAME,
          CHECKSUMS_NAME,
          "registry/index.json",
          "registry/bundles/#{version}/semalume.bundle.json",
          "registry/bundles/#{version}.tar.gz"
        ],
        "verify" => ATTESTATION_VERIFY
      },
      "reproducible_build" => {
        "workflow" => ".github/workflows/reproducibility.yml",
        "canonical_json" => true,
        "deterministic_tarball" => true
      }
    }
  end

  def payload_files(root)
    root = File.expand_path(root)
    Dir.glob(File.join(root, "**", "*"), File::FNM_DOTMATCH)
      .select { |path| File.file?(path) }
      .map { |path| path.delete_prefix("#{root}/") }
      .reject { |rel| rel == MANIFEST_NAME || rel == CHECKSUMS_NAME }
      .sort
  end

  def file_record(root, relative)
    path = File.join(root, relative)
    {
      "path" => relative,
      "sha256" => Semalume::DataSupport.sha256_file(path),
      "bytes" => File.size(path)
    }
  end

  def tree_digest(files, tree)
    lines = files
      .select { |record| record["path"].start_with?("#{tree}/") }
      .sort_by { |record| record["path"] }
      .map { |record| "#{record["sha256"].delete_prefix("sha256:")}  #{record["path"]}\n" }
    selected = files.select { |record| record["path"].start_with?("#{tree}/") }
    {
      "files" => selected.length,
      "bytes" => selected.sum { |record| record["bytes"] },
      "sha256" => "sha256:#{Digest::SHA256.hexdigest(lines.join)}"
    }
  end

  def checksums_text(files)
    files
      .sort_by { |record| record["path"] }
      .map { |record| "#{record["sha256"].delete_prefix("sha256:")}  #{record["path"]}\n" }
      .join
  end

  def build(root, bundle_version: nil, registry_version: nil, sources: {}, tools: {})
    root = File.expand_path(root)
    files = payload_files(root).map { |relative| file_record(root, relative) }
    trees = TREES.to_h { |tree| [tree, tree_digest(files, tree)] }
    missing = TREES.reject { |tree| trees.fetch(tree)["files"].positive? }
    raise Error, "canonical data artifact has empty tree(s): #{missing.join(", ")}" unless missing.empty?

    sums = checksums_text(files)
    sums_path = File.join(root, CHECKSUMS_NAME)
    File.write(sums_path, sums)

    manifest = {
      "kind" => KIND,
      "schema_version" => SCHEMA_VERSION,
      "bundle_version" => bundle_version,
      "registry_version" => registry_version,
      "sources" => sources,
      "tools" => tools,
      "provenance" => provenance(bundle_version),
      "trees" => trees,
      "files" => files,
      "checksums" => {
        "path" => CHECKSUMS_NAME,
        "sha256" => Semalume::DataSupport.sha256_file(sums_path),
        "bytes" => File.size(sums_path)
      }
    }
    manifest = Semalume::CanonicalJSON.with_checksum(manifest)
    manifest
  end

  def create(root:, out: nil, bundle_version: nil, registry_version: nil, sources: {}, tools: {})
    root = File.expand_path(root)
    out ||= File.join(root, MANIFEST_NAME)
    manifest = build(root, bundle_version: bundle_version, registry_version: registry_version,
                           sources: sources, tools: tools)
    FileUtils.mkdir_p(File.dirname(out))
    File.write(out, Semalume::CanonicalJSON.pretty(manifest))
    manifest
  end

  def verify_manifest_checksum(manifest, errors)
    expected = Semalume::CanonicalJSON.checksum(manifest)
    return if manifest["checksum"] == expected

    errors << "manifest checksum mismatch: recorded #{manifest["checksum"].inspect} != computed #{expected.inspect}"
  end

  def verify_files(manifest, root, errors)
    files = manifest["files"]
    unless files.is_a?(Array) && files.all? { |record| record.is_a?(Hash) }
      errors << "manifest files must be an array of file records"
      return []
    end
    paths = files.map { |record| record["path"] }
    if paths.any? { |path| !path.is_a?(String) || path.start_with?("/") || path.split("/").include?("..") }
      errors << "manifest contains an invalid file path"
      return []
    end
    if paths.uniq.length != paths.length
      errors << "manifest contains duplicate file paths"
    end

    actual_paths = payload_files(root)
    missing = paths - actual_paths
    extra = actual_paths - paths
    errors << "missing payload file(s): #{missing.sort.join(", ")}" unless missing.empty?
    errors << "unexpected payload file(s): #{extra.sort.join(", ")}" unless extra.empty?

    files.each do |record|
      path = File.join(root, record["path"])
      next unless File.file?(path)

      actual_sha = Semalume::DataSupport.sha256_file(path)
      errors << "#{record["path"]}: sha256 #{actual_sha} != manifest #{record["sha256"]}" unless actual_sha == record["sha256"]
      actual_bytes = File.size(path)
      errors << "#{record["path"]}: bytes #{actual_bytes} != manifest #{record["bytes"]}" unless actual_bytes == record["bytes"]
    end
    files
  end

  def verify_checksums_file(manifest, root, files, errors)
    sums_path = File.join(root, CHECKSUMS_NAME)
    unless File.file?(sums_path)
      errors << "#{CHECKSUMS_NAME} is missing"
      return
    end
    expected_text = checksums_text(files)
    actual_text = File.read(sums_path)
    unless actual_text == expected_text
      errors << "#{CHECKSUMS_NAME} does not match the manifest file list"
    end
    checksums = manifest["checksums"]
    return unless checksums.is_a?(Hash)

    actual_sha = Semalume::DataSupport.sha256_file(sums_path)
    errors << "#{CHECKSUMS_NAME}: sha256 #{actual_sha} != manifest #{checksums["sha256"]}" unless actual_sha == checksums["sha256"]
    actual_bytes = File.size(sums_path)
    errors << "#{CHECKSUMS_NAME}: bytes #{actual_bytes} != manifest #{checksums["bytes"]}" unless actual_bytes == checksums["bytes"]
  end

  def verify_trees(manifest, files, errors)
    trees = manifest["trees"]
    unless trees.is_a?(Hash)
      errors << "manifest trees must be an object"
      return
    end
    TREES.each do |tree|
      expected = tree_digest(files, tree)
      unless trees[tree] == expected
        errors << "tree #{tree} digest mismatch: recorded #{trees[tree].inspect} != computed #{expected.inspect}"
      end
    end
  end

  def verify_provenance(manifest, errors)
    return if manifest["provenance"] == provenance(manifest["bundle_version"])

    errors << "manifest provenance does not match the expected Semalume provenance pointers"
  end

  def verify(root:, manifest_path: nil)
    root = File.expand_path(root)
    manifest_path ||= File.join(root, MANIFEST_NAME)
    manifest = JSON.parse(File.read(manifest_path))
    errors = []
    errors << "manifest kind must be #{KIND.inspect}, got #{manifest["kind"].inspect}" unless manifest["kind"] == KIND
    errors << "manifest schema_version must be #{SCHEMA_VERSION.inspect}" unless manifest["schema_version"] == SCHEMA_VERSION
    verify_manifest_checksum(manifest, errors)
    verify_provenance(manifest, errors)
    files = verify_files(manifest, root, errors)
    verify_checksums_file(manifest, root, files, errors) if files.any?
    verify_trees(manifest, files, errors) if files.any?
    raise Error, "data manifest verification failed:\n#{errors.join("\n")}" unless errors.empty?

    manifest
  rescue Errno::ENOENT => e
    raise Error, "data manifest verification failed: #{e.message}"
  rescue JSON::ParserError => e
    raise Error, "data manifest verification failed: invalid JSON: #{e.message}"
  end

  def parse_sources(values)
    values.each_with_object({}) do |value, out|
      kind, spec = value.split("=", 2)
      repository, commit = spec.to_s.split("@", 2)
      raise Error, "invalid --source #{value.inspect} (expected KIND=REPO@COMMIT)" if kind.to_s.empty? || repository.to_s.empty? || commit.to_s.empty?

      out[kind] = { "repository" => repository, "commit" => commit }
    end
  end

  def parse_tools(values)
    values.each_with_object({}) do |value, out|
      name, version = value.split("=", 2)
      raise Error, "invalid --tool #{value.inspect} (expected NAME=VERSION)" if name.to_s.empty? || version.to_s.empty?

      out[name] = version
    end
  end

  def main(argv)
    command = argv.shift
    root = nil
    out = nil
    manifest_path = nil
    bundle_version = nil
    registry_version = nil
    source_values = []
    tool_values = []
    parser = OptionParser.new do |options|
      options.banner = "usage: ruby tools/data_manifest.rb create|verify --root DIR [options]"
      options.on("--root DIR", "canonical data tree root") { |value| root = value }
      options.on("--out FILE", "manifest output path (create)") { |value| out = value }
      options.on("--manifest FILE", "manifest path (verify; default <root>/manifest.json)") { |value| manifest_path = value }
      options.on("--bundle-version VERSION", "bundle version") { |value| bundle_version = value }
      options.on("--registry-version VERSION", "registry version") { |value| registry_version = value }
      options.on("--source KIND=REPO@COMMIT", "source repository commit (repeatable)") { |value| source_values << value }
      options.on("--tool NAME=VERSION", "tool version (repeatable)") { |value| tool_values << value }
    end
    parser.parse!(argv)
    raise Error, "unknown arguments: #{argv.join(" ")}" unless argv.empty?
    raise Error, "--root DIR is required" if root.nil? || root.empty?

    case command
    when "create"
      manifest = create(
        root: root, out: out, bundle_version: bundle_version, registry_version: registry_version,
        sources: parse_sources(source_values), tools: parse_tools(tool_values)
      )
      output = out || File.join(File.expand_path(root), MANIFEST_NAME)
      puts "wrote #{output} (#{manifest["files"].length} files, checksum #{manifest["checksum"]})"
      0
    when "verify"
      manifest = verify(root: root, manifest_path: manifest_path)
      trees = manifest["trees"].map { |name, tree| "#{name}=#{tree["files"]} files" }.join(", ")
      puts "verified #{manifest_path || File.join(root, MANIFEST_NAME)} (#{trees}, checksum #{manifest["checksum"]})"
      0
    else
      warn parser.banner
      64
    end
  rescue OptionParser::ParseError, Error, Errno::ENOENT => e
    warn "error: #{e.message}"
    1
  end
end

exit(DataManifest.main(ARGV)) if $PROGRAM_NAME == __FILE__
