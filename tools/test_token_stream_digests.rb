#!/usr/bin/env ruby
# frozen_string_literal: true

require "digest"
require "json"

root = File.expand_path("..", __dir__)
fixture = JSON.parse(File.read(File.join(root, "conformance", "token-stream-digests.json")))
errors = []
errors << "unexpected kind" unless fixture["kind"] == "semalume.token-stream-digest-conformance"
errors << "unexpected schema" unless fixture["schema_version"] == "1.0.0"
errors << "expected at least 700 languages" if fixture["languages"].length < 700
errors << "expected at least 1300 vectors" if fixture["vectors"].length < 1300
errors << "expected shard_count 8" unless fixture["shard_count"] == 8
errors << "duplicate vector names" unless fixture["vectors"].map { |vector| vector["name"] }.uniq.length == fixture["vectors"].length

shards = Array.new(fixture["shard_count"], 0)
fixture["vectors"].each do |vector|
  shards[vector["shard"]] += 1
  expected = Digest::SHA256.hexdigest(vector["input"].to_s)
  errors << "#{vector['name']}: input sha256 mismatch" unless vector["input_sha256"] == expected
  errors << "#{vector['name']}: invalid stream digest" unless vector["stream_sha256"].to_s.match?(/\A[0-9a-f]{64}\z/)
end
errors << "every shard must be non-empty" unless shards.all?(&:positive?)

if errors.empty?
  puts "token-stream digest fixture ok: #{fixture['vectors'].length} vectors, #{fixture['languages'].length} languages, shards #{shards.join('/')}"
  0
else
  warn errors.join("\n")
  1
end
