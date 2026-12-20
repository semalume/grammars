#!/usr/bin/env ruby
# frozen_string_literal: true

# Synchronizes the Semalume grammar registry with parsanol/grammars (the
# canonical grammar source):
#
#   ruby tools/parsanol_sync.rb --parsanol ../parsanol/grammars --write-mapping
#   ruby tools/parsanol_sync.rb --parsanol ../parsanol/grammars --write-manifests
#   ruby tools/parsanol_sync.rb --parsanol ../parsanol/grammars --materialize
#   ruby tools/parsanol_sync.rb --parsanol ../parsanol/grammars --check
#   ruby tools/parsanol_sync.rb --fetch-pin /tmp/parsanol-grammars --materialize --check
#
# --fetch-pin DIR checks out the commit pinned in mapping/parsanol-grammars.json
# from GitHub (shallow fetch) and uses it as the parsanol/grammars root; CI
# workflows use it to materialize grammar sources without a sibling checkout.
#
# --materialize writes the pinned grammar sources into
# languages/<id>/<id>.parg (gitignored build-time copies; the repository
# tracks no .parg grammar sources).

require "fileutils"
require "json"
require "optparse"
require_relative "lib/parsanol_grammars"

options = {
  root: File.expand_path("..", __dir__),
  parsanol: ENV["PARSANOL_GRAMMARS"] ||
    File.expand_path("../../parsanol/grammars", __dir__),
  fetch_pin: nil,
  write_mapping: false,
  write_manifests: false,
  materialize: false,
  check: false,
}

OptionParser.new do |parser|
  parser.on("--root DIR", "Semalume grammars root") { |v| options[:root] = File.expand_path(v) }
  parser.on("--parsanol DIR", "parsanol/grammars checkout") { |v| options[:parsanol] = File.expand_path(v) }
  parser.on("--fetch-pin DIR", "Fetch the pinned parsanol/grammars commit into DIR") { |v| options[:fetch_pin] = File.expand_path(v) }
  parser.on("--write-mapping", "Rebuild mapping/parsanol-grammars.json") { options[:write_mapping] = true }
  parser.on("--write-manifests", "Write grammar_source into every language manifest") { options[:write_manifests] = true }
  parser.on("--materialize", "Materialize grammar sources from parsanol/grammars") { options[:materialize] = true }
  parser.on("--check", "Verify mapping, manifests, materialized files and pin") { options[:check] = true }
end.parse!(ARGV)

root = options[:root]
parsanol = options[:parsanol]
if options[:fetch_pin]
  pin = ParsanolGrammars.load_mapping(root).dig("source", "commit")
  abort "mapping has no source commit pin" if pin.nil? || pin.empty?
  parsanol = ParsanolGrammars.ensure_pinned_checkout(options[:fetch_pin], pin)
elsif !File.directory?(parsanol)
  abort "parsanol/grammars checkout not found at #{parsanol} (use --parsanol, --fetch-pin or PARSANOL_GRAMMARS)"
end

did_something = false

if options[:write_mapping]
  mapping = ParsanolGrammars.build_mapping(root, parsanol)
  path = File.join(root, ParsanolGrammars::MAPPING_PATH)
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, JSON.pretty_generate(mapping) + "\n")
  puts "mapping: #{mapping.dig('source', 'lite_grammars')} languages, " \
       "#{mapping['languages'].count { |_, e| e['deep'] }} deep primaries, " \
       "#{mapping.dig('source', 'units')} parsanol units"
  did_something = true
end

mapping = ParsanolGrammars.load_mapping(root)

if options[:write_manifests]
  changed = ParsanolGrammars.update_manifests(root, mapping)
  puts "manifests: #{changed.length} updated"
  did_something = true
end

if options[:materialize]
  written = ParsanolGrammars.materialize(root, parsanol, mapping)
  puts "materialized: #{written.length} grammar files"
  did_something = true
end

if options[:check]
  errors = ParsanolGrammars.check(root, parsanol, mapping)
  if errors.empty?
    puts "parsanol sync check: OK (#{mapping.dig('source', 'commit')})"
  else
    warn "parsanol sync check: #{errors.length} error(s)"
    errors.each { |e| warn "  - #{e}" }
    exit 1
  end
  did_something = true
end

unless did_something
  puts "nothing to do (use --write-mapping, --write-manifests, --materialize or --check)"
end
