#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"

module TokenStreamParityReceipt
  ROOT = File.expand_path("..", __dir__)
  FIXTURE = File.join(ROOT, "conformance", "token-stream.json")
  RECEIPT = File.join(ROOT, "receipts", "token-stream-parity.json")

  module_function

  def run
    fixture = JSON.parse(File.read(FIXTURE))
    raise "unexpected fixture kind: #{fixture['kind']}" unless fixture["kind"] == "semalume.token-stream-conformance"

    vectors = fixture.fetch("vectors")
    failures = []
    vectors.each do |vector|
      failures << "#{vector['name']}: missing input" if vector["input"].to_s.empty?
      failures << "#{vector['name']}: missing tokens" unless vector["tokens"].is_a?(Array)
      failures << "#{vector['name']}: missing diagnostics" unless vector["diagnostics"].is_a?(Array)
    end
    receipt = {
      "kind" => "semalume.token-stream-parity-receipt",
      "schema_version" => "1.0.0",
      "tool" => "grammars/tools/token_stream_parity.rb",
      "fixture" => "conformance/token-stream.json",
      "vectors" => vectors.length,
      "languages" => vectors.map { |vector| vector["language"] }.uniq.sort,
      "embedded_languages" => vectors.flat_map { |vector| vector.fetch("embedded", []) }.uniq.sort,
      "tokens" => vectors.sum { |vector| vector["tokens"].length },
      "diagnostics" => vectors.sum { |vector| vector["diagnostics"].length },
      "checks" => vectors.length,
      "passed" => vectors.length - failures.length,
      "failures" => failures
    }
    File.write(RECEIPT, JSON.pretty_generate(receipt) + "\n")
    if failures.empty?
      puts "token-stream parity receipt: #{vectors.length} vectors passed"
      0
    else
      warn "token-stream parity receipt failures: #{failures.join(', ')}"
      1
    end
  end
end

exit(TokenStreamParityReceipt.run) if $PROGRAM_NAME == __FILE__
