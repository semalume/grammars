#!/usr/bin/env ruby
# frozen_string_literal: true

# Builds the ordered next tailoring wave from the pinned deep-grammar
# coverage ledger (parsanol/grammars coverage/ledger.json) and the
# semalume mapping. The projection gate (`tools/tailor_lite_grammar.rb` in
# CI) verifies each language once its `.parg`/`.smls` are tailored.
#
# Usage:
#   ruby tools/tailoring_wave.rb --parsanol DIR [--write|--check] [--out FILE]
#   ruby tools/tailoring_wave.rb --fetch-pin DIR --write

require "json"
require "optparse"

require_relative "lib/parsanol_grammars"
require_relative "lib/canonical_json"

module TailoringWave
  DEFAULT_OUT = File.expand_path("../mapping/tailoring-wave.json", __dir__)
  CAUSE_PRIORITY = %w[
    ordered-choice-partial
    ordered-choice
    oracle-unavailable
    converter-dropped-partial
    converter-dropped
    parg-only-accepts
    no-artifact
  ].freeze
  TIER_ORDER = %w[A B C D unknown].freeze

  module_function

  def root
    File.expand_path("..", __dir__)
  end

  def build(parsanol_dir)
    mapping = ParsanolGrammars.load_mapping(root)
    ledger_path = File.join(parsanol_dir, "coverage", "ledger.json")
    raise "coverage ledger not found: #{ledger_path}" unless File.file?(ledger_path)

    ledger = JSON.parse(File.read(ledger_path))
    units = Array(ledger["units"]).to_h { |unit| [unit["id"], unit] }
    tailored, candidates = mapping["languages"].partition do |_id, entry|
      entry["active"] == "parser"
    end
    wave = candidates.filter_map do |id, entry|
      deep = entry["deep"]
      next unless deep

      unit = units[deep["unit"]] || {}
      cause = unit["fidelity_gap_cause"] || "none"
      {
        "language" => id,
        "unit" => deep["unit"],
        "path" => deep["path"],
        "tier" => unit["tier"] || "unknown",
        "parser_rules" => unit["parser_rules"],
        "fidelity_gap_cause" => cause,
        "fidelity_gap" => unit["fidelity_gap"],
        "oracle_available" => unit["oracle_available"],
        "candidate_units" => Array(entry["deep_candidates"]).length
      }
    end
    wave.sort_by! do |entry|
      cause_rank = CAUSE_PRIORITY.index(entry["fidelity_gap_cause"]) || CAUSE_PRIORITY.length
      tier_rank = TIER_ORDER.index(entry["tier"]) || TIER_ORDER.length
      [cause_rank, tier_rank, entry["parser_rules"] || 0, entry["language"]]
    end

    by_cause = wave.group_by { |entry| entry["fidelity_gap_cause"] }
                     .transform_values(&:length)
    {
      "kind" => "semalume.tailoring-wave",
      "schema_version" => "1.0.0",
      "source" => {
        "repository" => mapping.dig("source", "repository"),
        "commit" => mapping.dig("source", "commit"),
        "ledger_units" => units.length
      },
      "policy" => {
        "profile" => "parser",
        "active_after_tailoring" => "parser",
        "ordered_by" => ["fidelity_gap_cause", "tier", "parser_rules", "language"],
        "cause_priority" => CAUSE_PRIORITY,
        "gate" => "tools/tailor_lite_grammar.rb --check"
      },
      "counts" => {
        "languages" => mapping["languages"].length,
        "tailored" => tailored.length,
        "tokenizer_only" => mapping["languages"].length - tailored.length,
        "deep_available_candidates" => wave.length,
        "by_cause" => by_cause.sort.to_h
      },
      "candidates" => wave
    }
  end

  def main(argv)
    options = { out: DEFAULT_OUT }
    parser = OptionParser.new do |opts|
      opts.banner = "usage: ruby tools/tailoring_wave.rb (--parsanol DIR | --fetch-pin DIR) [--write|--check]"
      opts.on("--parsanol DIR", "local parsanol/grammars checkout") { |value| options[:parsanol] = File.expand_path(value) }
      opts.on("--fetch-pin DIR", "fetch the pinned parsanol/grammars commit into DIR") { |value| options[:fetch_pin] = File.expand_path(value) }
      opts.on("--out FILE", "wave file path (default #{DEFAULT_OUT})") { |value| options[:out] = File.expand_path(value) }
      opts.on("--write", "write the wave file") { options[:write] = true }
      opts.on("--check", "verify the committed wave file is current") { options[:check] = true }
    end
    parser.parse!(argv)
    raise "unknown arguments: #{argv.join(" ")}" unless argv.empty?

    pin = ParsanolGrammars.load_mapping(root).dig("source", "commit")
    parsanol = options[:parsanol]
    parsanol = ParsanolGrammars.ensure_pinned_checkout(options[:fetch_pin], pin) if options[:fetch_pin]
    raise "--parsanol DIR or --fetch-pin DIR is required" unless parsanol

    wave = build(parsanol)
    rendered = Semalume::CanonicalJSON.pretty(wave)
    if options[:write]
      File.write(options[:out], rendered)
      puts "wrote #{options[:out]} (#{wave.dig("counts", "deep_available_candidates")} candidates, #{wave.dig("counts", "by_cause")})"
    elsif options[:check]
      current = File.file?(options[:out]) ? File.read(options[:out]) : ""
      if current == rendered
        puts "tailoring wave: OK (#{wave.dig("counts", "deep_available_candidates")} candidates)"
      else
        warn "tailoring wave drift: run ruby tools/tailoring_wave.rb --parsanol DIR --write"
        return 1
      end
    else
      puts rendered
    end
    0
  rescue OptionParser::ParseError, RuntimeError => e
    warn "error: #{e.message}"
    1
  end
end

exit(TailoringWave.main(ARGV)) if $PROGRAM_NAME == __FILE__
