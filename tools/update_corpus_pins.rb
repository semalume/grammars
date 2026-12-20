#!/usr/bin/env ruby
# frozen_string_literal: true

# Refreshes each language's corpus artifact checksum pins
# (artifacts.grammar_checksum / artifacts.semantics_checksum) from the
# compiled build index (build/artifacts/languages/index.json) after a
# grammar-source re-pin and rebuild.

require "json"
require "optparse"

options = {
  root: File.expand_path("..", __dir__),
  build_dir: nil,
  language: nil,
  check: false,
}
OptionParser.new do |parser|
  parser.on("--root DIR") { |value| options[:root] = File.expand_path(value) }
  parser.on("--build-dir DIR") { |value| options[:build_dir] = File.expand_path(value) }
  parser.on("--language ID") { |value| options[:language] = value }
  parser.on("--check", "Report stale pins without writing") { options[:check] = true }
end.parse!(ARGV)

root = options[:root]
build_dir = options[:build_dir] ||
  File.expand_path("../build/artifacts/languages", root)
index_path = File.join(build_dir, "index.json")
abort "build index not found: #{index_path}" unless File.file?(index_path)
index = JSON.parse(File.read(index_path)).fetch("languages")

languages = Dir.children(File.join(root, "languages")).sort.select do |id|
  File.file?(File.join(root, "languages", id, "corpus", "corpus.json"))
end
languages &= [options[:language]] if options[:language]

changed = []
missing = []
languages.each do |id|
  checksums = index[id]
  unless checksums
    missing << id
    next
  end
  corpus_path = File.join(root, "languages", id, "corpus", "corpus.json")
  corpus = JSON.parse(File.read(corpus_path))
  artifacts = corpus["artifacts"] ||= {}
  expected_grammar = checksums["grammar_checksum"]
  expected_semantics = checksums["semantics_checksum"]
  if artifacts["grammar_checksum"] == expected_grammar &&
     artifacts["semantics_checksum"] == expected_semantics
    next
  end

  artifacts["grammar_checksum"] = expected_grammar
  artifacts["semantics_checksum"] = expected_semantics
  changed << id
  next if options[:check]

  File.write(corpus_path, JSON.pretty_generate(corpus) + "\n")
end
puts "corpus pins: #{changed.length} #{options[:check] ? "stale" : "updated"}"
puts "missing from build index: #{missing.join(', ')}" unless missing.empty?
exit(options[:check] && !changed.empty? ? 1 : 0)
