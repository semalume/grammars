#!/usr/bin/env ruby
# frozen_string_literal: true

# Builds a language corpus.json from a cases file by running the compiled
# packages through the Semalume reference engine (semalume-rs) and embedding
# the canonical token streams and diagnostics. Goldens are produced from the
# published engine so they can be reviewed as reviewable artifacts.

require "json"
require "open3"
require "optparse"
require "tempfile"

module BuildCorpus
  module_function

  def artifact_checksum(path)
    JSON.parse(File.read(path)).fetch("checksum")
  rescue JSON::ParserError, KeyError => e
    raise "cannot read checksum from #{path}: #{e.message}"
  end

  def tokenize(bin, grammar, classification, input, entry)
    Tempfile.create(["semalume-input", ".txt"]) do |file|
      file.binmode
      file.write(input)
      file.flush
      args = [bin, "tokenize", "--grammar", grammar, "--classification", classification,
              "--input", file.path]
      args += ["--entry", entry] if entry
      stdout, stderr, status = Open3.capture3(*args)
      raise "semalume-rs tokenize failed (#{status.exitstatus}): #{stderr}" unless status.success?

      JSON.parse(stdout)
    end
  end

  def main(argv)
    options = { entry: nil, cases: nil, output: nil }
    OptionParser.new do |parser|
      parser.on("--language LANG") { |value| options[:language] = value }
      parser.on("--grammar PATH") { |value| options[:grammar] = value }
      parser.on("--classification PATH") { |value| options[:classification] = value }
      parser.on("--semalume-bin PATH") { |value| options[:semalume_bin] = value }
      parser.on("--cases PATH") { |value| options[:cases] = value }
      parser.on("--entry ENTRY") { |value| options[:entry] = value }
      parser.on("--output PATH") { |value| options[:output] = value }
    end.parse!(argv)

    %i[language grammar classification semalume_bin cases].each do |key|
      raise "missing --#{key.to_s.tr("_", "-")}" unless options[key]
    end

    cases = JSON.parse(File.read(options[:cases]))
    output_cases = cases.map do |test_case|
      stream = tokenize(options[:semalume_bin], options[:grammar], options[:classification],
                        test_case.fetch("input"), test_case["entry"] || options[:entry])
      cursor = 0
      stream.fetch("tokens").each do |token|
        raise "non-contiguous token stream for #{test_case["name"]}" unless token["offset"] == cursor

        cursor += token["length"]
      end
      raise "tokens do not reconstruct input for #{test_case["name"]}" unless cursor == test_case["input"].bytesize

      record = {
        "name" => test_case.fetch("name"),
        "input" => test_case.fetch("input"),
        "tags" => Array(test_case["tags"]),
        "tokens" => stream.fetch("tokens"),
      }
      record["entry"] = test_case["entry"] if test_case["entry"]
      record["diagnostics"] = stream["diagnostics"] if stream["diagnostics"] && !stream["diagnostics"].empty?
      record
    end

    corpus = {
      "kind" => "semalume.corpus",
      "schema_version" => "1.0.0",
      "language" => options[:language],
      "artifacts" => {
        "grammar_checksum" => artifact_checksum(options[:grammar]),
        "semantics_checksum" => artifact_checksum(options[:classification]),
      },
      "cases" => output_cases,
    }
    output = options[:output] || File.join(File.dirname(options[:classification]), "corpus", "corpus.json")
    require "fileutils"
    FileUtils.mkdir_p(File.dirname(output))
    File.write(output, JSON.pretty_generate(corpus) + "\n")
    puts "wrote #{output} (#{output_cases.size} cases)"
  end
end

BuildCorpus.main(ARGV) if $PROGRAM_NAME == __FILE__
