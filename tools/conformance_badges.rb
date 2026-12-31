#!/usr/bin/env ruby
# frozen_string_literal: true

# Public conformance badges and capability-matrix data
# (semalume/grammars#230).
#
# Derives a machine-readable conformance-badge artifact and shields.io
# endpoint files from the language capability matrix, which is re-derived
# from committed sources, manifests and conformance receipts by
# tools/capability_matrix.rb — capabilities and tiers are never declared by
# hand.
#
# Outputs:
#   badges/index.json           semalume.conformance-badges artifact
#                               (schema/conformance-badges.schema.json):
#                               per-language tier/profile/capabilities,
#                               conformance evidence, shields payload, badge
#                               endpoint path, entry digest, source receipt
#                               digests and canonical checksum.
#   badges/summary.json         shields.io endpoint for the registry summary.
#   badges/languages/<id>.json  shields.io endpoint per language.
#
# Usage:
#   ruby tools/conformance_badges.rb --write
#   ruby tools/conformance_badges.rb --check
#   ruby tools/conformance_badges.rb --verify badges/index.json [--root DIR]
#
# Consumers verify a published artifact with:
#   ruby tools/conformance_badges.rb --verify badges/index.json
# The verifier validates the schema, re-computes the canonical checksum and
# every per-language entry digest, re-checks the counts and summary badge, and
# (when --root or the sibling languages/ badge directory is present) checks
# the badge endpoint payloads and the source receipt digests / fresh
# capability-matrix derivation.

require "json"
require "optparse"

require_relative "lib/canonical_json"
require_relative "lib/data_support"
require_relative "capability_matrix"

module ConformanceBadges
  ROOT = File.expand_path("..", __dir__)
  KIND = "semalume.conformance-badges"
  SCHEMA_VERSION = "1.0.0"
  TOOL = "grammars/tools/conformance_badges.rb"
  BADGES_DIR = "badges"
  BASE_URL = "https://raw.githubusercontent.com/semalume/grammars/main/badges"
  TIER_COLORS = {
    "tokenizer" => "blue",
    "parser" => "green",
    "lint" => "yellow",
    "semantic" => "brightgreen"
  }.freeze
  TIERS = %w[tokenizer parser lint semantic].freeze
  CAPABILITY_KEYS = %w[
    highlighting parser semantic_overlay semantic_lint diagnostics navigation
    recovery embedded_languages formatting
  ].freeze
  STATUSES = %w[available deferred not-applicable].freeze
  SOURCE_RECEIPTS = {
    "capability_matrix_receipt" => "receipts/language-capability-matrix.json",
    "semantic_lint_receipt" => "receipts/semantic-lint-conformance.json",
    "format_conformance_receipt" => "receipts/format-conformance.json"
  }.freeze

  module_function

  def schema_path
    File.join(ROOT, "schema", "conformance-badges.schema.json")
  end

  def badges_dir_for(root)
    File.join(root, BADGES_DIR)
  end

  def shields_for(entry)
    {
      "schemaVersion" => 1,
      "label" => "semalume",
      "message" => entry["tier"].to_s,
      "color" => TIER_COLORS.fetch(entry["tier"].to_s, "lightgrey")
    }
  end

  def summary_badge(counts)
    {
      "schemaVersion" => 1,
      "label" => "semalume",
      "message" => "#{counts['languages']} languages",
      "color" => "brightgreen"
    }
  end

  def conformance_for(entry)
    evidence = entry["evidence"].is_a?(Hash) ? entry["evidence"] : {}
    conformance = {}
    if evidence["semantic_lint"].is_a?(Hash)
      lint = evidence["semantic_lint"]
      conformance["semantic_lint"] = {
        "checks" => lint["checks"].to_i,
        "passed" => lint["passed"].to_i,
        "cases" => lint["cases"].to_i,
        "rules" => lint["rules"].to_i
      }
    end
    if evidence["formatting"].is_a?(Hash)
      conformance["formatting"] = { "checks" => evidence["formatting"]["checks"].to_i }
    end
    conformance
  end

  def entry_digest(entry)
    payload = entry.reject { |key, _value| key == "entry_digest" }
    Semalume::CanonicalJSON.checksum(payload)
  end

  # Derives the conformance-badges artifact from the registry root.
  # Returns [artifact, matrix].
  def derive(root, badge_base_url: BASE_URL)
    matrix, entries, errors = CapabilityMatrix.validate(root)
    raise "capability matrix validation failed:\n#{errors.first(20).join("\n")}" unless errors.empty?

    receipt_rel = SOURCE_RECEIPTS["capability_matrix_receipt"]
    receipt_path = File.join(root, receipt_rel)
    unless File.file?(receipt_path) && File.read(receipt_path) == CapabilityMatrix.render(matrix)
      raise "#{receipt_rel} is stale; run ruby tools/capability_matrix.rb --write first"
    end

    entries_by_id = entries.to_h { |entry| [entry["id"], entry] }
    base = badge_base_url.sub(%r{/+\z}, "")
    languages = matrix["languages"].map do |entry|
      id = entry["id"]
      manifest = entries_by_id.fetch(id)["manifest"]
      badge = {
        "id" => id,
        "title" => manifest["title"].to_s,
        "tier" => entry["tier"],
        "profile" => entry["grammar_profile"],
        "priority" => entry["priority"],
        "navigation_mode" => entry["navigation_mode"],
        "capabilities" => CAPABILITY_KEYS.to_h { |key| [key, entry["capabilities"][key]] },
        "conformance" => conformance_for(entry),
        "badge" => "languages/#{id}.json",
        "badge_url" => "#{base}/languages/#{id}.json",
        "shields" => shields_for(entry)
      }
      badge["entry_digest"] = entry_digest(badge)
      badge
    end

    source = SOURCE_RECEIPTS.to_h do |key, relative|
      path = File.join(root, relative)
      raise "missing source receipt #{relative}" unless File.file?(path)

      [key, { "path" => relative, "sha256" => Semalume::DataSupport.sha256_file(path) }]
    end

    artifact = {
      "kind" => KIND,
      "schema_version" => SCHEMA_VERSION,
      "tool" => TOOL,
      "badge_base_url" => base,
      "source" => source,
      "tier_colors" => TIER_COLORS,
      "counts" => badge_counts(matrix["counts"]),
      "summary_badge" => summary_badge(matrix["counts"]),
      "languages" => languages
    }
    artifact = Semalume::CanonicalJSON.with_checksum(artifact)
    [artifact, matrix]
  end

  def expected_files(artifact)
    files = {
      "index.json" => Semalume::CanonicalJSON.pretty(artifact),
      "summary.json" => Semalume::CanonicalJSON.pretty(artifact["summary_badge"])
    }
    artifact["languages"].each do |entry|
      files[entry["badge"]] = Semalume::CanonicalJSON.pretty(entry["shields"])
    end
    files
  end

  def write_badges(root, badges_dir, artifact)
    expected_files(artifact).each do |relative, text|
      path = File.join(badges_dir, relative)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, text)
    end
  end

  def check_badges(root, badges_dir)
    artifact, matrix = derive(root)
    files = expected_files(artifact)
    errors = []
    files.each do |relative, text|
      path = File.join(badges_dir, relative)
      if !File.file?(path)
        errors << "missing badges/#{relative}: run ruby tools/conformance_badges.rb --write"
      elsif File.read(path) != text
        errors << "drift in badges/#{relative}: run ruby tools/conformance_badges.rb --write"
      end
    end
    # Report extras without deleting them (removing source material needs owner approval).
    languages_dir = File.join(badges_dir, "languages")
    if File.directory?(languages_dir)
      known = artifact["languages"].map { |entry| "#{entry['id']}.json" }
      extras = Dir.children(languages_dir).sort - known
      extras.each { |name| errors << "unexpected badge file badges/languages/#{name} (not a registered language)" }
    end
    counts = matrix["counts"]
    if errors.empty?
      puts "conformance badges: OK (#{counts['languages']} languages, tiers #{counts['tiers']})"
      0
    else
      errors.first(40).each { |error| warn "conformance badges: #{error}" }
      warn "conformance badges: #{errors.length} error(s)" if errors.length > 40
      1
    end
  end

  # ------------------------------------------------------------------
  # Artifact verification (consumer-facing)
  # ------------------------------------------------------------------

  def badge_counts(counts)
    priority = counts["priority"].reject { |key, _value| %w[blocked_languages blockers_by_code].include?(key) }
    counts.merge("priority" => priority)
  end

  def recompute_counts(entries, tier_target)
    tier_counts = TIERS.to_h { |tier| [tier, 0] }
    capability_counts = CAPABILITY_KEYS.to_h { |key| [key, STATUSES.to_h { |status| [status, 0] }] }
    priority_tiers = TIERS.to_h { |tier| [tier, 0] }
    priority_caps = CAPABILITY_KEYS.to_h { |key| [key, STATUSES.to_h { |status| [status, 0] }] }
    priority_total = 0
    target_met = 0
    entries.each do |entry|
      tier = entry["tier"]
      return [nil, "unknown tier #{tier.inspect} for #{entry['id']}"] unless TIERS.include?(tier)

      tier_counts[tier] += 1
      CAPABILITY_KEYS.each { |key| capability_counts[key][entry.dig("capabilities", key)] += 1 }
      next if entry["priority"].nil?

      priority_total += 1
      priority_tiers[tier] += 1
      target_met += 1 if tier == tier_target
      CAPABILITY_KEYS.each { |key| priority_caps[key][entry.dig("capabilities", key)] += 1 }
    end
    [{
      "languages" => entries.length,
      "tiers" => tier_counts,
      "capabilities" => capability_counts,
      "priority" => {
        "total" => priority_total,
        "tier_target" => tier_target,
        "tiers" => priority_tiers,
        "target_met" => target_met,
        "capabilities" => priority_caps
      }
    }, nil]
  end

  def verify_artifact(path, root: nil, badges_dir: nil)
    errors = []
    artifact = JSON.parse(File.read(path))
    schema_errors = Semalume::DataSupport.schema_errors(artifact, schema_path)
    schema_errors.each { |error| errors << "schema: #{error}" }
    return errors unless schema_errors.empty?

    expected_checksum = Semalume::CanonicalJSON.checksum(artifact)
    errors << "checksum mismatch: artifact #{artifact['checksum']} vs recomputed #{expected_checksum}" unless artifact["checksum"] == expected_checksum

    ids = {}
    artifact["languages"].each do |entry|
      id = entry["id"]
      errors << "duplicate language #{id}" if ids[id]
      ids[id] = true
      digest = entry_digest(entry)
      errors << "#{id}: entry_digest mismatch (artifact #{entry['entry_digest']} vs recomputed #{digest})" unless entry["entry_digest"] == digest
      errors << "#{id}: badge path #{entry['badge'].inspect} != languages/#{id}.json" unless entry["badge"] == "languages/#{id}.json"
      expected_url = "#{artifact['badge_base_url']}/#{entry['badge']}"
      errors << "#{id}: badge_url #{entry['badge_url'].inspect} != #{expected_url.inspect}" unless entry["badge_url"] == expected_url
      expected_shield = shields_for(entry)
      errors << "#{id}: shields payload inconsistent with tier #{entry['tier']}" unless entry["shields"] == expected_shield
    end

    recomputed, count_error = recompute_counts(artifact["languages"], artifact.dig("counts", "priority", "tier_target"))
    if count_error
      errors << count_error
    else
      errors << "counts do not match language entries" unless recomputed == artifact["counts"]
    end
    errors << "summary_badge inconsistent with counts" unless artifact["summary_badge"] == summary_badge(artifact["counts"])

    # Per-language endpoint files next to the artifact, when present.
    endpoint_dir = badges_dir || File.join(File.dirname(File.expand_path(path)), "languages")
    if File.directory?(endpoint_dir)
      artifact["languages"].each do |entry|
        endpoint = File.join(endpoint_dir, "#{entry['id']}.json")
        unless File.file?(endpoint)
          errors << "#{entry['id']}: missing badge endpoint #{(badges_dir || 'languages')}/#{entry['id']}.json"
          next
        end
        begin
          payload = JSON.parse(File.read(endpoint))
        rescue JSON::ParserError => e
          errors << "#{entry['id']}: badge endpoint is not valid JSON: #{e.message}"
          next
        end
        errors << "#{entry['id']}: badge endpoint payload does not match the artifact shields payload" unless payload == entry["shields"]
      end
    end

    if root
      root = File.expand_path(root)
      artifact["source"].each do |key, source|
        file = File.join(root, source["path"])
        if !File.file?(file)
          errors << "source receipt #{source['path']} not found under #{root}"
        else
          actual = Semalume::DataSupport.sha256_file(file)
          errors << "source receipt #{source['path']} sha256 mismatch (artifact #{source['sha256']} vs actual #{actual})" unless actual == source["sha256"]
        end
      end
      if errors.empty?
        begin
          derived, = derive(root, badge_base_url: artifact["badge_base_url"])
          errors << "language entries do not match a fresh derivation from #{root}" unless derived["languages"] == artifact["languages"]
          errors << "counts do not match a fresh derivation from #{root}" unless derived["counts"] == artifact["counts"]
          errors << "source digests do not match a fresh derivation from #{root}" unless derived["source"] == artifact["source"]
        rescue StandardError => e
          errors << "fresh derivation failed: #{e.message}"
        end
      end
    end
    errors
  rescue Errno::ENOENT
    ["artifact not found: #{path}"]
  rescue JSON::ParserError => e
    ["artifact is not valid JSON: #{e.message}"]
  end

  # ------------------------------------------------------------------
  # CLI
  # ------------------------------------------------------------------

  def main(argv)
    options = { root: ROOT, badges_dir: nil, write: false, check: false, verify: nil }
    parser = OptionParser.new do |opts|
      opts.banner = "usage: ruby tools/conformance_badges.rb (--write | --check | --verify FILE) [--root DIR] [--badges-dir DIR]"
      opts.on("--root DIR", "registry root (default #{ROOT})") { |value| options[:root] = File.expand_path(value) }
      opts.on("--badges-dir DIR", "badges directory (default <root>/#{BADGES_DIR})") { |value| options[:badges_dir] = File.expand_path(value) }
      opts.on("--write", "write badges/index.json, badges/summary.json and badges/languages/*.json") { options[:write] = true }
      opts.on("--check", "verify the committed badges are current") { options[:check] = true }
      opts.on("--verify FILE", "verify a conformance-badge artifact") { |value| options[:verify] = value }
    end
    parser.parse!(argv)
    raise "unknown arguments: #{argv.join(' ')}" unless argv.empty?
    raise "--write, --check and --verify are mutually exclusive" if [options[:write], options[:check], !options[:verify].nil?].count(true) > 1

    if options[:verify]
      errors = verify_artifact(options[:verify], root: options[:root] == ROOT ? nil : options[:root], badges_dir: options[:badges_dir])
      if errors.empty?
        artifact = JSON.parse(File.read(options[:verify]))
        puts "conformance badge artifact verified: #{artifact['languages'].length} languages, checksum #{artifact['checksum']}"
        return 0
      end
      errors.first(40).each { |error| warn "conformance badges: #{error}" }
      warn "conformance badges: #{errors.length} error(s)" if errors.length > 40
      return 1
    end

    root = options[:root]
    badges_dir = options[:badges_dir] || badges_dir_for(root)
    if options[:write]
      artifact, matrix = derive(root)
      write_badges(root, badges_dir, artifact)
      counts = matrix["counts"]
      puts "wrote #{badges_dir}/index.json and #{artifact['languages'].length} badge endpoint(s) " \
           "(#{counts['languages']} languages, tiers #{counts['tiers']})"
      return 0
    end

    if options[:check]
      return check_badges(root, badges_dir)
    end

    artifact, = derive(root)
    puts Semalume::CanonicalJSON.pretty(artifact)
    0
  rescue OptionParser::ParseError, RuntimeError => e
    warn "error: #{e.message}"
    1
  end
end

exit(ConformanceBadges.main(ARGV)) if $PROGRAM_NAME == __FILE__
