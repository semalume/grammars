#!/usr/bin/env ruby
# frozen_string_literal: true

require "digest"
require "json"

root = File.expand_path("..", __dir__)
fixture = JSON.parse(File.read(File.join(root, "conformance", "token-stream.json")))
vectors = fixture.fetch("vectors")

errors = []
errors << "expected kind semalume.token-stream-conformance" unless fixture["kind"] == "semalume.token-stream-conformance"
errors << "expected at least 48 vectors, got #{vectors.length}" unless vectors.length >= 48
languages = vectors.map { |vector| vector["language"] }.uniq
errors << "expected at least 16 languages, got #{languages.length}" unless languages.length >= 16
malformed = vectors.count { |vector| vector.dig("source", "kind") == "malformed" }
errors << "expected at least 24 malformed vectors, got #{malformed}" unless malformed >= 24
corpus = vectors.count { |vector| vector.dig("source", "kind") == "corpus" }
errors << "expected at least 32 corpus vectors, got #{corpus}" unless corpus >= 32
errors << "duplicate vector names" unless vectors.map { |vector| vector["name"] }.uniq.length == vectors.length

vectors.each do |vector|
  source = vector["source"]
  next unless source

  actual = "sha256:#{Digest::SHA256.hexdigest(vector['input'].to_s)}"
  errors << "#{vector['name']}: source input_sha256 mismatch" unless source["input_sha256"] == actual
  errors << "#{vector['name']}: missing corpus path" if source["kind"] == "corpus" && source["path"].to_s.empty?
  if source["kind"] == "malformed" && !source["seed"].is_a?(Integer)
    errors << "#{vector['name']}: malformed seed missing"
  end
end

if errors.empty?
  puts "token-stream corpus fixture ok: #{vectors.length} vectors (#{corpus} corpus, #{malformed} malformed), #{languages.length} languages"
  0
else
  warn errors.join("\n")
  1
end
