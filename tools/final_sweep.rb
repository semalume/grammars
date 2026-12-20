#!/usr/bin/env ruby
# frozen_string_literal: true

# Final sweep: validates every language directory and (optionally) replays
# corpora across all four runtimes, writing a machine-readable receipt.

require "json"
require "open3"
require "optparse"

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
    semalume_ruby = File.join(root, "semalume-ruby")
    build_dir = File.join(root, "build/artifacts/languages")
    languages = Dir.children(languages_dir).sort.select do |entry|
      File.file?(File.join(languages_dir, entry, "manifest.json"))
    end

    receipt = {
      "kind" => "semalume.final-sweep-receipt",
      "schema_version" => "1.0.0",
      "languages" => {},
      "totals" => { "languages" => 0, "valid" => 0, "replay_ok" => 0, "replay_skipped" => 0, "failed" => 0 },
    }

    languages.each do |language|
      dir = File.join(languages_dir, language)
      ok, stdout, stderr = run("ruby", "-I", File.join(semalume_ruby, "lib"),
                               File.join(semalume_ruby, "exe", "semalume"),
                               "validate", dir, "--vocabulary", vocabulary,
                               "--build-dir", build_dir)
      entry = {
        "valid" => ok,
        "valid_message" => (stdout + stderr).strip.lines.last.to_s.strip,
      }
      receipt["totals"]["languages"] += 1
      receipt["totals"]["valid"] += 1 if ok

      if options[:replay]
        corpus = File.join(dir, "corpus", "corpus.json")
        if File.file?(corpus)
          rok, rout, rerr = run("ruby", File.join(root, "grammars/tools/replay_runtimes.rb"),
                                "--language", language, "--semalume-rs", semalume_rs)
          entry["replay_ok"] = rok
          entry["replay_message"] = (rout + rerr).strip.lines.last.to_s.strip
          receipt["totals"]["replay_ok"] += 1 if rok
        else
          entry["replay_ok"] = nil
          receipt["totals"]["replay_skipped"] += 1
        end
      end

      receipt["totals"]["failed"] += 1 unless ok
      receipt["languages"][language] = entry
      puts "#{language}: valid=#{ok}#{options[:replay] ? " replay=#{entry["replay_ok"]}" : ""}"
    end

    if options[:receipt]
      File.write(options[:receipt], JSON.pretty_generate(receipt) + "\n")
    end
    puts "totals: #{receipt["totals"].inspect}"
    exit(receipt["totals"]["failed"].zero? ? 0 : 1)
  end
end

FinalSweep.main(ARGV) if $PROGRAM_NAME == __FILE__
