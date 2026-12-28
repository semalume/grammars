#!/usr/bin/env ruby
# frozen_string_literal: true

require "digest"
require "json"

module TokenStreamDigestParityReceipt
  ROOT = File.expand_path("..", __dir__)
  FIXTURE = File.join(ROOT, "conformance", "token-stream-digests.json")
  RECEIPT = File.join(ROOT, "receipts", "token-stream-digest-parity.json")

  module_function

  def run
    check = ARGV.include?("--check")
    fixture = JSON.parse(File.read(FIXTURE))
    raise "unexpected fixture kind: #{fixture['kind']}" unless fixture["kind"] == "semalume.token-stream-digest-conformance"
    raise "unexpected schema version: #{fixture['schema_version']}" unless fixture["schema_version"] == "1.0.0"

    shard_count = fixture.fetch("shard_count")
    languages = fixture.fetch("languages")
    vectors = fixture.fetch("vectors")
    failures = []
    names = {}
    vectors.each do |vector|
      name = vector["name"].to_s
      failures << "#{name}: duplicate vector name" if names[name]
      names[name] = true
      failures << "#{name}: missing input" if vector["input"].to_s.empty?
      failures << "#{name}: unknown language #{vector['language']}" unless languages.include?(vector["language"])
      failures << "#{name}: invalid shard #{vector['shard']}" unless vector["shard"].is_a?(Integer) && vector["shard"] >= 0 && vector["shard"] < shard_count
      failures << "#{name}: invalid kind" unless %w[valid malformed].include?(vector["kind"])
      expected = Digest::SHA256.hexdigest(vector["input"].to_s)
      failures << "#{name}: input sha256 mismatch" unless vector["input_sha256"] == expected
      failures << "#{name}: invalid stream sha256" unless vector["stream_sha256"].to_s.match?(/\A[0-9a-f]{64}\z/)
    end
    failures << "expected at least 700 registry languages, got #{languages.length}" if languages.length < 700
    failures << "expected at least 1300 vectors, got #{vectors.length}" if vectors.length < 1300
    shard_counts = Array.new(shard_count, 0)
    vectors.each { |vector| shard_counts[vector["shard"]] += 1 }
    failures << "every shard must be non-empty" unless shard_counts.all?(&:positive?)

    valid = vectors.count { |vector| vector["kind"] == "valid" }
    malformed = vectors.count { |vector| vector["kind"] == "malformed" }
    receipt = {
      "kind" => "semalume.token-stream-digest-parity-receipt",
      "schema_version" => "1.0.0",
      "tool" => "grammars/tools/token_stream_digest_parity.rb",
      "fixture" => "conformance/token-stream-digests.json",
      "languages" => languages.length,
      "vectors" => vectors.length,
      "valid_vectors" => valid,
      "malformed_vectors" => malformed,
      "shard_count" => shard_count,
      "shard_vectors" => shard_counts,
      "skipped" => Array(fixture["skipped"]).length,
      "checks" => vectors.length,
      "passed" => vectors.length - failures.length,
      "failures" => failures
    }
    text = JSON.pretty_generate(receipt) + "\n"
    if check
      unless File.file?(RECEIPT) && File.read(RECEIPT) == text
        warn "token-stream digest parity receipt is stale; run ruby tools/token_stream_digest_parity.rb"
        return 1
      end
    else
      File.write(RECEIPT, text)
    end
    if failures.empty?
      puts "token-stream digest parity receipt: #{vectors.length} vectors across #{languages.length} languages, #{shard_count} shards"
      0
    else
      warn "token-stream digest parity failures: #{failures.first(20).join(', ')}"
      1
    end
  end
end

exit(TokenStreamDigestParityReceipt.run) if $PROGRAM_NAME == __FILE__
