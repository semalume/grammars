#!/usr/bin/env ruby
# frozen_string_literal: true

require "digest"
require "json"

module TokenStreamParityReceipt
  ROOT = File.expand_path("..", __dir__)
  FIXTURE = File.join(ROOT, "conformance", "token-stream.json")
  RECEIPT = File.join(ROOT, "receipts", "token-stream-parity.json")

  module_function

  def run
    check = ARGV.include?("--check")
    fixture = JSON.parse(File.read(FIXTURE))
    raise "unexpected fixture kind: #{fixture['kind']}" unless fixture["kind"] == "semalume.token-stream-conformance"

    vectors = fixture.fetch("vectors")
    failures = []
    names = {}
    vectors.each do |vector|
      name = vector["name"].to_s
      failures << "#{name}: duplicate vector name" if names[name]
      names[name] = true
      failures << "#{name}: missing input" if vector["input"].to_s.empty?
      failures << "#{name}: missing tokens" unless vector["tokens"].is_a?(Array)
      failures << "#{name}: missing diagnostics" unless vector["diagnostics"].is_a?(Array)
      source = vector["source"]
      next unless source

      kind = source["kind"]
      unless %w[corpus malformed].include?(kind)
        failures << "#{name}: unknown source kind #{kind.inspect}"
        next
      end
      expected = source["input_sha256"]
      actual = "sha256:#{Digest::SHA256.hexdigest(vector['input'].to_s)}"
      failures << "#{name}: input sha256 mismatch" unless expected == actual
      if kind == "corpus"
        failures << "#{name}: missing corpus path" if source["path"].to_s.empty?
        failures << "#{name}: missing corpus case" if source["case"].to_s.empty?
      else
        failures << "#{name}: missing malformed base" if source["base"].to_s.empty?
        failures << "#{name}: missing malformed mutation" if source["mutation"].to_s.empty?
        failures << "#{name}: missing malformed seed" unless source["seed"].is_a?(Integer)
      end
    end
    malformed = vectors.count { |vector| vector.dig("source", "kind") == "malformed" }
    corpus = vectors.count { |vector| vector.dig("source", "kind") == "corpus" }
    receipt = {
      "kind" => "semalume.token-stream-parity-receipt",
      "schema_version" => "1.1.0",
      "tool" => "grammars/tools/token_stream_parity.rb",
      "fixture" => "conformance/token-stream.json",
      "vectors" => vectors.length,
      "corpus_vectors" => corpus,
      "malformed_vectors" => malformed,
      "languages" => vectors.map { |vector| vector["language"] }.uniq.sort,
      "embedded_languages" => vectors.flat_map { |vector| vector.fetch("embedded", []) }.uniq.sort,
      "tokens" => vectors.sum { |vector| vector["tokens"].length },
      "diagnostics" => vectors.sum { |vector| vector["diagnostics"].length },
      "checks" => vectors.length,
      "passed" => vectors.length - failures.length,
      "failures" => failures
    }
    text = JSON.pretty_generate(receipt) + "\n"
    if check
      unless File.file?(RECEIPT) && File.read(RECEIPT) == text
        warn "token-stream parity receipt is stale; run ruby tools/token_stream_parity.rb"
        return 1
      end
      if failures.empty?
        puts "token-stream parity receipt: #{vectors.length} vectors passed (#{corpus} corpus, #{malformed} malformed)"
        0
      else
        warn "token-stream parity receipt failures: #{failures.join(', ')}"
        1
      end
    else
      File.write(RECEIPT, text)
      if failures.empty?
        puts "token-stream parity receipt: #{vectors.length} vectors passed (#{corpus} corpus, #{malformed} malformed)"
        0
      else
        warn "token-stream parity receipt failures: #{failures.join(', ')}"
        1
      end
    end
  end
end

exit(TokenStreamParityReceipt.run) if $PROGRAM_NAME == __FILE__
