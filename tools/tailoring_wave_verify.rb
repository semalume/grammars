#!/usr/bin/env ruby
# frozen_string_literal: true

# Executable verification pass over the scheduled tailoring wave
# (mapping/tailoring-wave.json, semalume/grammars#180).
#
# For every wave candidate, in scheduled order, this runs the deep-grammar
# tailor projection (`semalume-rs tailor`) against the pinned parsanol/grammars
# deep grammar and the language's committed `.smls` appearance bindings, and
# records whether the projection resolves or which blocker stops it:
#
#   resolved               the projection extracted, compiled and the embed
#                          closure is complete
#   selector-unresolved    a rule/path selector names a capture the deep
#                          grammar does not expose
#   stateful-deep-grammar  the deep grammar declares state slots; extraction
#                          preserves stateless grammars only
#   bindings-malformed     the `.smls` selector syntax is invalid
#   bindings-no-selectors  the `.smls` source declares no selectors
#   projection-does-not-compile  the extracted grammar failed to compile
#   embed-unresolved       an `embed` declaration names a sibling language
#                          without a `.smls` source (fail-closed closure)
#   tailor-failed          any other tailor failure
#
# The pass writes a deterministic machine-readable receipt
# (receipts/tailoring-wave-verification.json) that CI re-derives and compares
# (`--check`); engine version provenance is recorded outside the gated content.
#
# Usage:
#   ruby tools/tailoring_wave_verify.rb --parsanol DIR \
#     [--semalume-bin PATH] [--write|--check]
#   ruby tools/tailoring_wave_verify.rb --fetch-pin DIR --write
#   ruby tools/tailoring_wave_verify.rb --parsanol DIR --language apl

require "digest"
require "json"
require "open3"
require "optparse"
require "tmpdir"

require_relative "lib/canonical_json"
require_relative "lib/parsanol_grammars"
require_relative "tailor_lite_grammar"

module TailoringWaveVerify
  WAVE_PATH = "mapping/tailoring-wave.json"
  DEFAULT_RECEIPT = "receipts/tailoring-wave-verification.json"
  BLOCKER_CODES = %w[
    bindings-missing
    selector-unresolved
    stateful-deep-grammar
    bindings-malformed
    bindings-no-selectors
    projection-does-not-compile
    embed-unresolved
    tailor-failed
  ].freeze
  STATUSES = %w[resolved blocked].freeze

  SELECTOR_KEYWORDS = %w[rule path embed].freeze
  SELECTOR_MISSING = /
    (rule|path|embed)\s+selector\s+"([^"]*)"\s+names\s+capture\s+"([^"]*)"[^"]*
    ,\s+which\s+the\s+deep\s+grammar\s+does\s+not\s+expose
  /x
  STATE_SLOTS = /deep grammar declares state slots/
  NO_SELECTORS = /no rule, path or embed selectors found/
  MALFORMED_SELECTOR = /selector "(?:[^"]*)" must/
  UNSELECTABLE_SELECTOR = /selector is missing/
  PROJECTION_COMPILE = /extracted grammar does not compile/

  module_function

  def root
    File.expand_path("..", __dir__)
  end

  def sha256_file(path)
    "sha256:#{Digest::SHA256.hexdigest(File.binread(path))}"
  end

  # Parses the selector declarations from a `.smls` source the same way
  # semalume-rs tailor does (comment-stripped `rule`/`path`/`embed` lines, the
  # selector is the token after the keyword).
  def selector_declarations(smls_source)
    smls_source.each_line.filter_map do |raw|
      text = raw.split("#").first.to_s.strip
      tokens = text.split
      next unless SELECTOR_KEYWORDS.include?(tokens[0])

      { "kind" => tokens[0], "selector" => tokens[1].to_s }
    end
  end

  # Maps a semalume-rs tailor failure message onto a deterministic blocker
  # code; unknown messages stay `tailor-failed` with their first line.
  def classify_tailor_error(message)
    text = message.to_s.strip
    if (match = text.match(SELECTOR_MISSING))
      return {
        "code" => "selector-unresolved",
        "kind" => match[1],
        "selector" => match[2],
        "capture" => match[3]
      }
    end
    return { "code" => "stateful-deep-grammar" } if text.match?(STATE_SLOTS)
    return { "code" => "bindings-no-selectors" } if text.match?(NO_SELECTORS)
    return { "code" => "bindings-malformed" } if text.match?(MALFORMED_SELECTOR) || text.match?(UNSELECTABLE_SELECTOR)
    return { "code" => "projection-does-not-compile" } if text.match?(PROJECTION_COMPILE)

    { "code" => "tailor-failed", "detail" => text.lines.first.to_s.strip }
  end

  def missing_embeds(root, smls_source)
    TailorLiteGrammar.embed_declarations(smls_source).filter_map do |embed|
      id = embed[:language]
      next if File.file?(File.join(root, "languages", id, "#{id}.smls"))

      { "capture" => embed[:capture], "language" => id }
    end
  end

  # Runs tailor for one candidate. `runner` receives
  # (language:, deep_grammar:, smls:, out_dir:) and returns
  # { "ok" => bool, "report" => Hash, "error" => String }.
  def verify_candidate(candidate, root:, parsanol:, mapping:, runner:)
    id = candidate["language"]
    deep_rel = candidate["path"].to_s
    deep_path = File.join(parsanol, deep_rel)
    raise "deep grammar missing for #{id}: #{deep_path}" unless File.file?(deep_path)

    expected_deep = mapping.dig("languages", id, "deep", "sha256")
    actual_deep = sha256_file(deep_path)
    if expected_deep && expected_deep != actual_deep
      raise "deep grammar sha256 mismatch for #{id} (#{deep_rel}): #{actual_deep} != #{expected_deep}"
    end

    smls_rel = File.join("languages", id, "#{id}.smls")
    smls_path = File.join(root, smls_rel)
    base = {
      "language" => id,
      "unit" => candidate["unit"],
      "path" => deep_rel,
      "tier" => candidate["tier"],
      "parser_rules" => candidate["parser_rules"],
      "fidelity_gap_cause" => candidate["fidelity_gap_cause"],
      "fidelity_gap" => candidate["fidelity_gap"],
      "oracle_available" => candidate["oracle_available"],
      "deep_grammar" => { "path" => deep_rel, "sha256" => actual_deep }
    }

    unless File.file?(smls_path)
      return base.merge(
        "status" => "blocked",
        "blocker" => { "code" => "bindings-missing", "path" => smls_rel },
        "bindings" => nil
      )
    end

    smls_source = File.read(smls_path)
    selectors = selector_declarations(smls_source)
    embeds = TailorLiteGrammar.embed_declarations(smls_source)
    bindings = {
      "path" => smls_rel,
      "sha256" => sha256_file(smls_path),
      "selectors" => selectors.length,
      "embeds" => embeds.length
    }

    outcome = runner.call(language: id, deep_grammar: deep_path, smls: smls_path)
    if outcome["ok"]
      report = outcome["report"]
      missing = missing_embeds(root, smls_source)
      unless missing.empty?
        return base.merge(
          "status" => "blocked",
          "blocker" => { "code" => "embed-unresolved", "embeds" => missing },
          "bindings" => bindings
        )
      end

      provenance = TailorLiteGrammar.projection_provenance(
        report: report, embed_count: embeds.length,
        tool_version: outcome["tool_version"].to_s
      )
      return base.merge(
        "status" => "resolved",
        "blocker" => nil,
        "bindings" => bindings,
        "projection" => {
          "selectors" => provenance["selector_count"],
          "embeds" => provenance["embed_count"],
          "selected_captures" => Array(report["selected_captures"]).length,
          "kept_captures" => Array(report["kept_captures"]).length,
          "derived_grammar_sha256" => provenance["derived_grammar_sha256"],
          "report_digest" => provenance["report_digest"]
        }
      )
    end

    base.merge(
      "status" => "blocked",
      "blocker" => classify_tailor_error(outcome["error"]),
      "bindings" => bindings
    )
  end

  def summarize(candidates)
    by_blocker = Hash.new(0)
    by_cause = Hash.new(0)
    candidates.each do |entry|
      by_cause[entry["fidelity_gap_cause"]] += 1
      by_blocker[entry.dig("blocker", "code")] += 1 if entry["blocker"]
    end
    resolved = candidates.count { |entry| entry["status"] == "resolved" }
    {
      "candidates" => candidates.length,
      "resolved" => resolved,
      "blocked" => candidates.length - resolved,
      "by_status" => STATUSES.to_h { |status| [status, candidates.count { |c| c["status"] == status }] },
      "by_blocker" => by_blocker.sort.to_h,
      "by_scheduled_cause" => by_cause.sort.to_h
    }
  end

  def build_receipt(wave:, wave_sha256:, mapping:, candidates:, tool_version:)
    {
      "kind" => "semalume.tailoring-wave-verification",
      "schema_version" => "1.0.0",
      "tool" => "grammars/tools/tailoring_wave_verify.rb",
      "source" => {
        "wave" => WAVE_PATH,
        "wave_sha256" => wave_sha256,
        "repository" => mapping.dig("source", "repository"),
        "commit" => mapping.dig("source", "commit"),
        "ledger_units" => wave.dig("source", "ledger_units")
      },
      "policy" => {
        "statuses" => STATUSES,
        "blocker_codes" => BLOCKER_CODES,
        "ordered_as_scheduled" => true,
        "gate" => wave.dig("policy", "gate")
      },
      "counts" => summarize(candidates),
      "candidates" => candidates,
      "provenance" => {
        "engine" => { "tool" => "semalume-rs tailor", "version" => tool_version.to_s }
      }
    }
  end

  # Fields compared by --check: everything except environment provenance and
  # the source wave hash (which the wave content already implies); the engine
  # version is provenance-only and must not churn the gate.
  def gated_receipt(receipt)
    receipt.reject { |key, _| key == "provenance" }
  end

  def gated_digest(receipt)
    payload = Semalume::CanonicalJSON.generate(gated_receipt(receipt))
    "sha256:#{Digest::SHA256.hexdigest(payload)}"
  end

  def resolve_bin(value)
    return value if value && !value.empty?

    sibling = File.expand_path("../../semalume-rs/target/release/semalume-rs", __dir__)
    return sibling if File.executable?(sibling)

    "semalume-rs"
  end

  def semalume_version(semalume_bin)
    out, _status = Open3.capture2(semalume_bin, "version")
    out.strip.sub(/\Asemalume-rs\s+/, "")
  end

  # Default runner: shells out to `semalume-rs tailor` and reads the
  # extraction report it writes.
  def tailor_runner(semalume_bin)
    version = nil
    lambda do |language:, deep_grammar:, smls:|
      Dir.mktmpdir("tailoring-wave-verify") do |out_dir|
        stdout, stderr, status = Open3.capture3(
          semalume_bin, "tailor",
          "--language", language,
          "--deep-grammar", deep_grammar,
          "--smls", smls,
          "--out-dir", out_dir
        )
        unless status.success?
          next { "ok" => false, "error" => stderr.strip.empty? ? stdout.strip : stderr.strip }
        end

        version ||= semalume_version(semalume_bin)
        report = JSON.parse(File.read(File.join(out_dir, "extraction-report.json")))
        { "ok" => true, "report" => report, "tool_version" => version }
      end
    end
  end

  def run_pass(wave:, parsanol:, mapping:, root:, runner:)
    candidates = Array(wave["candidates"]).map do |candidate|
      verify_candidate(candidate, root: root, parsanol: parsanol, mapping: mapping, runner: runner)
    end
    candidates
  end

  def main(argv)
    options = { wave: File.join(root, WAVE_PATH), receipt: File.join(root, DEFAULT_RECEIPT) }
    parser = OptionParser.new do |opts|
      opts.banner = "usage: ruby tools/tailoring_wave_verify.rb (--parsanol DIR | --fetch-pin DIR) [--write|--check]"
      opts.on("--parsanol DIR", "local parsanol/grammars checkout at the pinned commit") { |v| options[:parsanol] = File.expand_path(v) }
      opts.on("--fetch-pin DIR", "fetch the pinned parsanol/grammars commit into DIR") { |v| options[:fetch_pin] = File.expand_path(v) }
      opts.on("--semalume-bin PATH", "semalume-rs binary") { |v| options[:semalume_bin] = v }
      opts.on("--wave FILE", "tailoring wave file (default #{WAVE_PATH})") { |v| options[:wave] = File.expand_path(v) }
      opts.on("--receipt FILE", "verification receipt (default #{DEFAULT_RECEIPT})") { |v| options[:receipt] = File.expand_path(v) }
      opts.on("--language ID", "verify a single wave candidate and print its result") { |v| options[:language] = v }
      opts.on("--write", "write the verification receipt") { options[:write] = true }
      opts.on("--check", "verify the committed receipt is current (drift gate)") { options[:check] = true }
    end
    parser.parse!(argv)
    raise "unknown arguments: #{argv.join(' ')}" unless argv.empty?
    raise "--write and --check are mutually exclusive" if options[:write] && options[:check]
    if options[:language] && (options[:write] || options[:check])
      raise "--language cannot be combined with --write or --check"
    end

    mapping = ParsanolGrammars.load_mapping(root)
    pin = mapping.dig("source", "commit")
    parsanol = options[:parsanol]
    parsanol = ParsanolGrammars.ensure_pinned_checkout(options[:fetch_pin], pin) if options[:fetch_pin]
    raise "--parsanol DIR or --fetch-pin DIR is required" unless parsanol

    head = ParsanolGrammars.git_head(parsanol)
    raise "parsanol checkout HEAD #{head.inspect} != mapping pin #{pin.inspect}" unless head.nil? || head == pin

    wave = JSON.parse(File.read(options[:wave]))
    raise "unexpected wave kind: #{wave['kind'].inspect}" unless wave["kind"] == "semalume.tailoring-wave"

    semalume_bin = resolve_bin(options[:semalume_bin])
    runner = tailor_runner(semalume_bin)

    if options[:language]
      candidate = Array(wave["candidates"]).find { |c| c["language"] == options[:language] }
      raise "no wave candidate named #{options[:language].inspect}" unless candidate

      result = verify_candidate(candidate, root: root, parsanol: parsanol, mapping: mapping, runner: runner)
      puts JSON.pretty_generate(result)
      return result["status"] == "resolved" ? 0 : 1
    end

    candidates = run_pass(wave: wave, parsanol: parsanol, mapping: mapping, root: root, runner: runner)
    receipt = build_receipt(
      wave: wave, wave_sha256: sha256_file(options[:wave]), mapping: mapping,
      candidates: candidates, tool_version: semalume_version(semalume_bin)
    )
    counts = receipt["counts"]

    if options[:write]
      File.write(options[:receipt], JSON.pretty_generate(receipt) + "\n")
      puts "wrote #{options[:receipt]} (#{counts['candidates']} candidates: #{counts['resolved']} resolvable, " \
           "#{counts['blocked']} blocked; #{counts['by_blocker']})"
      return 0
    end

    if options[:check]
      current = File.file?(options[:receipt]) ? JSON.parse(File.read(options[:receipt])) : nil
      if current && gated_digest(current) == gated_digest(receipt)
        puts "tailoring wave verification: OK (#{counts['candidates']} candidates: " \
             "#{counts['resolved']} resolvable, #{counts['blocked']} blocked)"
        return 0
      end
      warn "tailoring wave verification drift: #{options[:receipt]} is not current"
      warn "  run ruby tools/tailoring_wave_verify.rb --parsanol DIR --write"
      return 1
    end

    puts JSON.pretty_generate(receipt)
    0
  rescue OptionParser::ParseError, RuntimeError => e
    warn "error: #{e.message}"
    1
  end
end

exit(TailoringWaveVerify.main(ARGV)) if $PROGRAM_NAME == __FILE__
