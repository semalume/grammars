#!/usr/bin/env ruby
# frozen_string_literal: true

# Semalume Model Protocol (SMP) conformance suite over the stdio NDJSON
# transport: model graph queries, documents/incremental changes, CST queries,
# semantic tokens full/delta/range, diagnostics, hover/symbols, formatting,
# diffs, subscriptions/push events, transactional batches, invalidation,
# cancellation, and error handling.

require "json"
require "open3"

module SmpConformance
  class Client
    attr_reader :notifications

    def initialize(bin, args)
      @stdin, @stdout, @stderr, @wait = Open3.popen3(bin, "smp", *args)
      @notifications = []
      @next_id = 0
    end

    def request(method, params, id: nil)
      @next_id += 1 if id.nil?
      id ||= @next_id
      message = { "jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params }
      @stdin.puts(JSON.generate(message))
      @stdin.flush
      read_until { |response| response["id"] == id }
    end

    def read_line
      line = @stdout.gets
      raise "server closed the connection" if line.nil?

      JSON.parse(line)
    end

    def read_until
      loop do
        message = read_line
        if message.key?("id")
          return message if yield(message)

          next
        end
        @notifications << message
        return message if yield(message)
      end
    end

    def wait_notification(predicate)
      loop do
        index = @notifications.index { |message| predicate.call(message) }
        if index
          return @notifications.delete_at(index)
        end
        message = read_line
        if message.key?("id")
          next
        end
        if predicate.call(message)
          return message
        end
        @notifications << message
      end
    end

    def close
      @stdin.close unless @stdin.closed?
      @stdout.close unless @stdout.closed?
      @wait.value
    end
  end

  module_function

  def main
    root = File.expand_path("../..", __dir__)
    bin = File.join(root, "semalume-rs/target/release/semalume-rs")
    args = [
      "--grammar", File.join(root, "build/artifacts/languages/json/json.parg.json"),
      "--classification", File.join(root, "build/artifacts/languages/json/json.smls.json"),
      "--vocabulary", File.join(root, "grammars/vocabulary/semalume-vocabulary.json"),
      "--theme", File.join(root, "build/artifacts/themes/example-flavor.smlt.json"),
      "--model", File.join(root, "build/artifacts/formatting/json.smlf.json"),
    ]
    receipt_path = File.join(root, "grammars/receipts/smp-conformance.json")
    report_path = File.join(root, "grammars/receipts/smp-conformance.txt")
    results = []
    expect = lambda do |name, condition|
      results << { "name" => name, "passed" => condition ? true : false }
    end

    client = Client.new(bin, args)
    init = client.request("smp/initialize", {})["result"]
    expect.call("initialize protocol", init["protocol"] == "smp")
    expect.call("capabilities transactions/subscribe/diff", init.dig("capabilities", "transactions") == true && init.dig("capabilities", "subscribe") == true && init.dig("capabilities", "diff") == true)
    expect.call("capabilities position encodings", init.dig("capabilities", "positionEncodings") == %w[utf-8 utf-16 utf-32])

    model = client.request("smp/model", {})["result"]
    expect.call("model graph language", model["language"] == "json")
    expect.call("model graph dependencies", model["dependencies"].is_a?(Array) && model["dependencies"].any? { |dep| dep["query"] == "tokens" })
    expect.call("model graph theme (derived)", model.dig("theme", "id") == "example-flavor" && model["profile"].nil?)

    uri = "file:///sample.json"
    text = "{\n  \"k\": [1, 2],\n  \"m\": true\n}\n"
    opened = client.request("smp/open", { "uri" => uri, "text" => text, "version" => 1 })["result"]
    expect.call("open returns tokens", opened["mode"] == "full" && opened["tokens"].to_i.positive?)
    expect.call("open diagnostics empty", opened["diagnostics"] == [])

    tokens = client.request("smp/tokens", { "uri" => uri })["result"]
    data = tokens.dig("semantic", "data") || []
    expect.call("tokens semantic data 5-tuples", data.length.positive? && (data.length % 5).zero?)
    expect.call("tokens semantic resultId", tokens.dig("semantic", "resultId").to_s.include?(":utf-16"))
    ranged = client.request("smp/tokens", { "uri" => uri, "range" => { "start" => 0, "end" => 10 } })["result"]
    expect.call("tokens range filters", ranged["tokens"].length < tokens["tokens"].length)

    cst = client.request("smp/cst", { "uri" => uri })["result"]
    expect.call("cst complete and lossless", cst["complete"] == true && cst["reconstructs"] == true && cst["nodeCount"].to_i.positive?)
    expect.call("cst node kinds include grammar nodes", cst["nodeKinds"].include?("key_string"))
    key_offset = text.index("\"k\"") + 1
    node_at = client.request("smp/cst", { "uri" => uri, "query" => "nodeAt", "offset" => key_offset })["result"]
    expect.call("cst nodeAt resolves leaf", node_at["text"] == "\"k\"" && node_at.dig("node", "path").to_s.include?("key_string"))
    leaves = client.request("smp/cst", { "uri" => uri, "query" => "leaves" })["result"]
    expect.call("cst leaves cover input", leaves["leaves"].first["start"] == 0)

    hover = client.request("smp/hover", { "uri" => uri, "offset" => key_offset })["result"]
    expect.call("hover describes token role", hover["markdown"].to_s.include?("entity.name.label"))
    symbols = client.request("smp/symbols", { "uri" => uri })["result"]
    expect.call("symbols from entity tokens", symbols["symbols"].any? { |symbol| symbol["name"] == "\"k\"" })
    diagnostics = client.request("smp/diagnostics", { "uri" => uri })["result"]
    expect.call("diagnostics empty", diagnostics["diagnostics"] == [])

    before = client.request("smp/semanticTokens", { "uri" => uri, "mode" => "full" })["result"]
    insert_at = text.index("]")
    changed = client.request("smp/change", {
      "uri" => uri, "version" => 2,
      "changes" => [{ "start" => insert_at, "end" => insert_at, "text" => ", 3" }],
    })["result"]
    expect.call("change succeeds valid", changed["version"] == 2 && changed["diagnostics"] == [])
    expect.call("change semantic delta announced", changed.dig("semanticTokens", "resultId") != before["resultId"] && changed.dig("semanticTokens", "edits").is_a?(Array) && changed.dig("semanticTokens", "edits").any?)
    delta = client.request("smp/semanticTokens", { "uri" => uri, "mode" => "delta", "previous" => before["data"] })["result"]
    expect.call("semanticTokens delta mode", delta["edits"].is_a?(Array) && delta["edits"].any?)
    range_tokens = client.request("smp/semanticTokens", { "uri" => uri, "mode" => "range", "range" => { "start" => 0, "end" => 8 } })["result"]
    expect.call("semanticTokens range mode", range_tokens["data"].length.positive?)
    diff = client.request("smp/diff", { "uri" => uri, "fromVersion" => 1 })["result"]
    expect.call("diff from previous version", diff["textChanged"] == true && diff.dig("span", "start") == insert_at && diff["semanticTokenEdits"].is_a?(Array) && diff["semanticTokenEdits"].any?)
    cst_after = client.request("smp/cst", { "uri" => uri })["result"]
    expect.call("cst valid after incremental change", cst_after["reconstructs"] == true)

    ugly_uri = "file:///ugly.json"
    client.request("smp/open", { "uri" => ugly_uri, "text" => "{\"a\":[1,2]}", "version" => 1 })
    full_format = client.request("smp/format", { "uri" => ugly_uri, "mode" => "full" })["result"]
    expect.call("format full", full_format["formatted"] == "{\"a\": [1, 2]}\n" && full_format["edits"].any?)
    on_type = client.request("smp/format", { "uri" => ugly_uri, "mode" => "on-type", "offset" => 11, "typed" => "}" })["result"]
    expect.call("format on-type trigger", on_type["edits"].any?)
    on_type_none = client.request("smp/format", { "uri" => ugly_uri, "mode" => "on-type", "offset" => 11, "typed" => "x" })["result"]
    expect.call("format on-type non-trigger", on_type_none["edits"] == [])
    range_format = client.request("smp/format", { "uri" => ugly_uri, "mode" => "range", "start" => 5, "end" => 10 })["result"]
    expect.call("format range", range_format["edits"].any?)

    subscription = client.request("smp/subscribe", { "events" => ["change"] })["result"]
    expect.call("subscribe returns id", subscription["subscription"] == "sub-1")
    client.request("smp/change", { "uri" => ugly_uri, "version" => 2, "changes" => [{ "start" => 0, "end" => 0, "text" => " " }] })
    event = client.wait_notification(->(message) { message["method"] == "smp/event" })
    expect.call("push event delivered", event.dig("params", "subscription") == "sub-1" && event.dig("params", "data", "version") == 2)
    unsubscribe = client.request("smp/unsubscribe", { "subscription" => "sub-1" })["result"]
    expect.call("unsubscribe", unsubscribe["removed"] == true)

    hash_before = client.request("smp/cst", { "uri" => ugly_uri })["result"]["textHash"]
    batch = client.request("smp/batch", {
      "transaction" => true,
      "requests" => [
        { "id" => "a", "method" => "smp/change", "params" => { "uri" => ugly_uri, "version" => 3, "changes" => [{ "start" => 0, "end" => 1, "text" => "[]" }] } },
        { "id" => "b", "method" => "smp/doesNotExist", "params" => {} },
      ],
    })["result"]
    expect.call("transactional batch reports failure", batch["transaction"] == true && batch["committed"] == false && batch.dig("results", 1, "ok") == false)
    hash_after = client.request("smp/cst", { "uri" => ugly_uri })["result"]["textHash"]
    expect.call("transactional batch rolls back", hash_before == hash_after)

    queries_before = client.request("smp/queries", {})["result"]
    invalidated = client.request("smp/invalidate", { "reason" => "artifact update" })["result"]
    expect.call("invalidate bumps revision", invalidated["revision"] == queries_before["revision"] + 1 && invalidated["invalidated"] == true)
    queries_after = client.request("smp/queries", {})["result"]
    expect.call("invalidate clears memo", queries_after["entries"] == 0)

    cancelled = client.request("smp/cancel", { "id" => 42 })["result"]
    expect.call("cancel acknowledged", cancelled["cancelled"] == true)
    unknown = client.request("smp/nonexistent", {})
    expect.call("unknown method error", unknown.dig("error", "code") == -32601)
    cross_uri = "file:///other.json"
    client.request("smp/open", { "uri" => cross_uri, "text" => "{\n  \"k\": 7\n}\n", "version" => 1 })
    cross_refs = client.request("smp/references", { "uri" => uri, "offset" => key_offset, "includeDeclaration" => true })["result"]
    expect.call("workspace references across documents", (cross_refs["locations"] || []).any? { |loc| loc["uri"] == cross_uri })
    cross_rename = client.request("smp/rename", { "uri" => uri, "offset" => key_offset, "newName" => "omega" })["result"]
    rename_changes = cross_rename["changes"] || {}
    expect.call("workspace rename across documents", rename_changes.keys.sort == [uri, cross_uri].sort && rename_changes.values.all? { |edits| edits.all? { |e| e["newText"] == "omega" } })
    missing = client.request("smp/tokens", { "uri" => "file:///missing.json" })
    expect.call("unknown document error", missing.dig("error", "code") == -32001)

    shutdown = client.request("smp/shutdown", {})["result"]
    expect.call("shutdown", shutdown["shutdown"] == true)
    client.close

    failures = results.reject { |result| result["passed"] }
    receipt = {
      "kind" => "semalume.smp-conformance-receipt",
      "schema_version" => "1.0.0",
      "tool" => "grammars/tools/smp_conformance.rb",
      "protocol" => "smp",
      "protocol_version" => "1.0.0",
      "checks" => results.length,
      "passed" => results.length - failures.length,
      "failures" => failures.map { |failure| failure["name"] },
      "results" => results,
    }
    File.write(receipt_path, JSON.pretty_generate(receipt) + "\n")
    if failures.empty?
      File.write(report_path, "SMP conformance: #{results.length} checks passed\n")
      puts "SMP conformance: #{results.length} checks passed"
      exit 0
    else
      File.write(report_path, "SMP conformance failures: #{failures.map { |f| f['name'] }.join(', ')}\n")
      warn "SMP conformance failures: #{failures.map { |f| f['name'] }.join(', ')}"
      exit 1
    end
  end
end

SmpConformance.main
