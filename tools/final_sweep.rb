#!/usr/bin/env ruby
# frozen_string_literal: true

# Final sweep: validates every language directory and (optionally) replays
# corpora across all four runtimes, writing a machine-readable receipt.

require "json"
require "open3"
require "optparse"
require "tempfile"

module FinalSweep
  module_function

  def run(*command)
    stdout, stderr, status = Open3.capture3(*command)
    [status.success?, stdout, stderr]
  end

  def main(argv)
    options = {
      root: File.expand_path("../..", __dir__),
      receipt: nil,
      replay: true,
    }
    OptionParser.new do |parser|
      parser.on("--root DIR") { |value| options[:root] = value }
      parser.on("--receipt PATH") { |value| options[:receipt] = value }
      parser.on("--skip-replay") { options[:replay] = false }
    end.parse!(argv)

    root = options[:root]
    languages_dir = File.join(root, "grammars/languages")
    vocabulary = File.join(root, "grammars/vocabulary/semalume-vocabulary.json")
    semalume_rs = File.join(root, "semalume-rs/target/release/semalume-rs")
    build_dir = File.join(root, "build/artifacts/languages")
    semalume_lib = File.join(root, "semalume-ruby/lib")
    $LOAD_PATH.unshift(semalume_lib) if File.directory?(semalume_lib)
    require "semalume"
    languages = Dir.children(languages_dir).sort.select do |entry|
      File.file?(File.join(languages_dir, entry, "manifest.json"))
    end

    receipt = {
      "kind" => "semalume.final-sweep-receipt",
      "schema_version" => "1.0.0",
      "languages" => {},
      "totals" => { "languages" => 0, "valid" => 0, "replay_ok" => 0, "replay_skipped" => 0, "failed" => 0 },
    }

    replay_languages = []
    languages.each do |language|
      dir = File.join(languages_dir, language)
      result = Semalume::LanguageValidator.new(dir, vocabulary_path: vocabulary, build_dir: build_dir).validate
      ok = result.ok
      entry = {
        "valid" => ok,
        "valid_message" => ok ? "language valid" : result.errors.map(&:to_s).join("; "),
      }
      receipt["totals"]["languages"] += 1
      receipt["totals"]["valid"] += 1 if ok

      if options[:replay]
        corpus = File.join(dir, "corpus", "corpus.json")
        if File.file?(corpus)
          replay_languages << language
        else
          entry["replay_ok"] = nil
          receipt["totals"]["replay_skipped"] += 1
        end
      end

      receipt["languages"][language] = entry
    end

    if options[:replay] && !replay_languages.empty?
      Tempfile.create(["semalume-replay-receipt", ".json"]) do |file|
        _rok, rout, rerr = run("ruby", File.join(root, "grammars/tools/replay_runtimes.rb"),
                               "--language", replay_languages.join(","),
                               "--semalume-rs", semalume_rs, "--receipt", file.path)
        replay_receipt = File.size?(file.path) ? JSON.parse(File.read(file.path)) : {}
        replay_languages.each do |language|
          entry = receipt["languages"][language]
          result = replay_receipt.dig("languages", language) || {}
          entry["replay_ok"] = result["ok"] == true
          entry["replay_message"] = if entry["replay_ok"]
                                      "all runtimes matched"
                                    else
                                      (rout + rerr).strip.lines.last.to_s.strip
                                    end
          receipt["totals"]["replay_ok"] += 1 if entry["replay_ok"]
        end
      end
    end

    receipt["totals"]["failed"] = receipt["languages"].count do |_language, entry|
      !entry["valid"] || entry["replay_ok"] == false
    end
    languages.each do |language|
      entry = receipt["languages"][language]
      puts "#{language}: valid=#{entry['valid']}#{options[:replay] ? " replay=#{entry['replay_ok']}" : ""}"
    end

    if options[:receipt]
      File.write(options[:receipt], JSON.pretty_generate(receipt) + "\n")
    end
    puts "totals: #{receipt["totals"].inspect}"
    exit(receipt["totals"]["failed"].zero? ? 0 : 1)
  end
end

FinalSweep.main(ARGV) if $PROGRAM_NAME == __FILE__
