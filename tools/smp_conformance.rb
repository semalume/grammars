#!/usr/bin/env ruby
# frozen_string_literal: true

# Semalume Model Protocol (SMP) conformance suite over the stdio NDJSON
# transport: model graph queries, documents/incremental changes, CST queries,
# semantic tokens full/delta/range, diagnostics, hover/symbols, formatting,
# diffs, subscriptions/push events, transactional batches, invalidation,
# cancellation, and error handling.
#
# The JSON baseline is followed by a language matrix (plain, embedded,
# delegate and literate languages from conformance/protocol-matrix.json):
# every language runs a protocol workload, an encoding/astral/CRLF workload
# per position encoding, and a deterministic protocol fuzz pass. Receipts
# list languages, cases and coverage.

require "json"
require "open3"
require "zlib"

require_relative "lib/protocol_conformance"

module SmpConformance
  TOOL = "grammars/tools/smp_conformance.rb"
  COVERAGE = %w[
    smp-1.0.0 embedded-routing delegate-routing literate-routing
    utf-8 utf-16 utf-32 astral-unicode crlf malformed-recovery
    incremental-edits multi-document-workspace cancellation stale-versions
    concurrent-requests malformed-params unknown-methods invalid-ranges
    json-rpc-errors transport-parse-errors protocol-fuzz transactions
    subscriptions invalidation
  ].freeze

  module_function

  def theme_path(options)
    File.join(options[:build_dir], "themes", "example-flavor.smlt.json")
  end

  def client_args(options, entry)
    paths = ProtocolConformance.artifact_paths(options[:build_dir], entry.id)
    args = [
      "--grammar", paths[:grammar],
      "--classification", paths[:classification],
      "--language", entry.id,
      "--vocabulary", options[:vocabulary],
      "--model", paths[:model],
    ]
    theme = theme_path(options)
    args += ["--theme", theme] if File.file?(theme)
    args
  end

  def valid_reply?(message, id, allowed_codes)
    return false unless message.is_a?(Hash)
    return false unless message["jsonrpc"] == "2.0" && message["id"] == id
    return false unless message.key?("result") ^ message.key?("error")

    if (error = message["error"])
      return false unless error.is_a?(Hash) && error["message"].is_a?(String)
      return false unless allowed_codes.include?(error["code"])

    end
    true
  end

  def result_of(client, method, params)
    response = client.request(method, params)
    raise ProtocolConformance::ProtocolError, "#{method} failed: #{response.inspect[0, 300]}" if response.key?("error")

    response["result"]
  end

  def error_code(client, method, params)
    response = client.request(method, params)
    response.dig("error", "code")
  end

  def reconstruct_tokens(tokens)
    (tokens || []).map { |token| token["text"].to_s }.join
  end

  # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
  def run_baseline(recorder, options)
    bin = options[:bin]
    json_entry = ProtocolConformance::Entry.new(
      id: "json", kind: "plain", embedded_languages: [], sample: "", malformed: "", unicode: "",
      unicode_target: "", insert_before: "", insert_text: "", roles: []
    )
    args = client_args(options, json_entry)
    expect = ->(name, condition, detail = nil) { recorder.expect(name, condition, detail: detail) }

    client = ProtocolConformance::SmpClient.new(bin, args)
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
  end
  # rubocop:enable Metrics/AbcSize, Metrics/MethodLength

  # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
  def run_matrix_language(recorder, options, entry)
    client = ProtocolConformance::SmpClient.new(options[:bin], client_args(options, entry))
    expect = ->(name, condition, detail = nil) { recorder.expect(name, condition, detail: detail) }
    base = "file:///matrix/#{entry.id}"
    encoding = "utf-16"

    init = client.request("smp/initialize", {})["result"]
    expect.call("initialize protocol", init["protocol"] == "smp")
    expect.call("initialize language matches matrix", init["language"] == entry.id)
    expect.call("capabilities position encodings", init.dig("capabilities", "positionEncodings") == %w[utf-8 utf-16 utf-32])
    expect.call("capabilities transactions/subscribe/diff", init.dig("capabilities", "transactions") == true && init.dig("capabilities", "subscribe") == true && init.dig("capabilities", "diff") == true)

    model = client.request("smp/model", {})["result"]
    expect.call("model graph language", model["language"] == entry.id && model.dig("artifact", "language") == entry.id)
    if entry.embedded_languages.any?
      expect.call("model graph reports embedded languages", model.dig("artifact", "embedded").to_i >= entry.embedded_languages.length)
    else
      expect.call("model graph reports no embedded languages", model.dig("artifact", "embedded").to_i.zero?)
    end

    uri = "#{base}/sample"
    opened = client.request("smp/open", { "uri" => uri, "text" => entry.sample, "version" => 1 })["result"]
    expect.call("open returns tokens", opened["mode"] == "full" && opened["tokens"].to_i.positive?)
    expect.call("valid sample diagnostics empty", opened["diagnostics"] == [])

    tokens = client.request("smp/tokens", { "uri" => uri })["result"]
    items = tokens["tokens"] || []
    semantic = tokens["semantic"] || {}
    data = semantic["data"] || []
    expect.call("tokens semantic data 5-tuples", (data.length % 5).zero? && !data.empty?)
    expect.call("tokens semantic resultId uses negotiated encoding", semantic["resultId"].to_s.include?(":#{encoding}"))
    expect.call("token stream is lossless", reconstruct_tokens(items) == entry.sample)
    text = ProtocolConformance::PositionedText.new(entry.sample)
    decoded = begin
      text.decode_semantic_tokens(data, encoding)
    rescue ProtocolConformance::ProtocolError => e
      expect.call("semantic token spans decode", false, e.message)
      []
    end
    expect.call("semantic token spans decode", decoded.length == data.length / 5)
    entry.roles.each do |role|
      expect.call("token roles include #{role}", items.any? { |token| token["role"] == role })
    end
    entry.embedded_languages.each do |language|
      expect.call("tokens tagged with embedded language #{language}", items.any? { |token| token["language"] == language })
    end

    cst = client.request("smp/cst", { "uri" => uri })["result"]
    expect.call("cst complete and lossless", cst["complete"] == true && cst["reconstructs"] == true && cst["nodeCount"].to_i.positive?)
    first = items.find { |token| token["text"].to_s.strip.length.positive? } || items.first || {}
    node_at = client.request("smp/cst", { "uri" => uri, "query" => "nodeAt", "offset" => first["offset"] })["result"]
    expect.call("cst nodeAt resolves token", node_at["text"] == first["text"] &&
                node_at.dig("node", "start") == first["offset"] && node_at.dig("node", "end") == first["offset"] + first["length"] &&
                node_at.dig("node", "kind").is_a?(String))
    leaves = client.request("smp/cst", { "uri" => uri, "query" => "leaves" })["result"]
    expect.call("cst leaves cover input", leaves.dig("leaves", 0, "start") == 0)
    hover = client.request("smp/hover", { "uri" => uri, "offset" => first["offset"] })["result"]
    expect.call("hover describes token role", hover["markdown"].to_s.include?(first["role"].to_s))
    symbols = client.request("smp/symbols", { "uri" => uri })["result"]
    expect.call("symbols from entity tokens", (symbols["symbols"] || []).any?)
    expect.call("diagnostics empty", client.request("smp/diagnostics", { "uri" => uri })["result"]["diagnostics"] == [])

    # Incremental change at the matrix insert anchor (byte offsets).
    insert_at = entry.insert_at
    before = client.request("smp/semanticTokens", { "uri" => uri, "mode" => "full" })["result"]
    changed = client.request("smp/change", {
      "uri" => uri, "version" => 2,
      "changes" => [{ "start" => insert_at, "end" => insert_at, "text" => entry.insert_text }],
    })["result"]
    expect.call("incremental edit stays valid", changed["version"] == 2 && changed["diagnostics"] == [])
    expect.call("incremental edit semantic delta announced", changed.dig("semanticTokens", "resultId") != before["resultId"] && changed.dig("semanticTokens", "edits").is_a?(Array) && changed.dig("semanticTokens", "edits").any?)
    delta = client.request("smp/semanticTokens", { "uri" => uri, "mode" => "delta", "previous" => before["data"] })["result"]
    expect.call("semanticTokens delta mode", (delta["edits"] || []).any?)
    range_tokens = client.request("smp/semanticTokens", { "uri" => uri, "mode" => "range", "range" => { "start" => 0, "end" => insert_at + 4 } })["result"]
    expect.call("semanticTokens range mode", ((range_tokens["data"] || []).length % 5).zero? && !(range_tokens["data"] || []).empty?)
    diff = client.request("smp/diff", { "uri" => uri, "fromVersion" => 1 })["result"]
    expect.call("diff from previous version", diff["textChanged"] == true && diff["fromHash"] != diff["toHash"] &&
                diff.dig("span", "start").is_a?(Integer) && diff.dig("span", "oldEnd") == diff.dig("span", "start") &&
                diff.dig("span", "newEnd").to_i > diff.dig("span", "start").to_i)
    after = client.request("smp/tokens", { "uri" => uri })["result"]
    expect.call("token stream applies insert anchor", reconstruct_tokens(after["tokens"]) == entry.inserted_sample)
    expect.call("cst valid after incremental change", client.request("smp/cst", { "uri" => uri })["result"]["reconstructs"] == true)

    # Malformed (recovery) document and repair.
    malformed_uri = "#{base}/malformed"
    malformed_opened = client.request("smp/open", { "uri" => malformed_uri, "text" => entry.malformed, "version" => 1 })["result"]
    if entry.expect_recovery_diagnostics
      expect.call("recovery diagnostics reported", malformed_opened["diagnostics"].to_a.any?)
    else
      expect.call("malformed document accepted", malformed_opened["diagnostics"].is_a?(Array))
    end
    malformed_tokens = client.request("smp/tokens", { "uri" => malformed_uri })["result"]
    expect.call("malformed token stream is lossless", reconstruct_tokens(malformed_tokens["tokens"]) == entry.malformed)
    expect.call("cst reconstructs malformed document", client.request("smp/cst", { "uri" => malformed_uri })["result"]["reconstructs"] == true)
    repaired = client.request("smp/change", {
      "uri" => malformed_uri, "version" => 2,
      "changes" => [{ "start" => 0, "end" => entry.malformed.bytesize, "text" => entry.sample }],
    })["result"]
    expect.call("repair after malformed document clears diagnostics", repaired["diagnostics"] == [])
    expect.call("cst reconstructs repaired document", client.request("smp/cst", { "uri" => malformed_uri })["result"]["reconstructs"] == true)

    # Multi-document workspace and lifecycle.
    second_uri = "#{base}/second"
    client.request("smp/open", { "uri" => second_uri, "text" => entry.sample, "version" => 1 })
    second_tokens = client.request("smp/tokens", { "uri" => second_uri })["result"]
    expect.call("multi-document workspace tracks each document", reconstruct_tokens(second_tokens["tokens"]) == entry.sample &&
                reconstruct_tokens(client.request("smp/tokens", { "uri" => uri })["result"]["tokens"]) == entry.inserted_sample)
    workspace_symbols = client.request("smp/workspaceSymbols", { "query" => "" })["result"]
    symbol_uris = (workspace_symbols["symbols"] || []).map { |symbol| symbol["uri"] }.uniq
    expect.call("workspace symbols aggregate open documents", symbol_uris.include?(uri) && symbol_uris.include?(second_uri))
    expect.call("close reports closed document", client.request("smp/close", { "uri" => uri })["result"]["closed"] == true)
    expect.call("closed document is unknown", client.request("smp/tokens", { "uri" => uri }).dig("error", "code") == -32001)
    expect.call("other documents survive close", reconstruct_tokens(client.request("smp/tokens", { "uri" => second_uri })["result"]["tokens"]) == entry.sample)

    # Stale versions are rejected; newer versions apply.
    stale_uri = "#{base}/stale"
    client.request("smp/open", { "uri" => stale_uri, "text" => entry.sample, "version" => 5 })
    stale_hash = client.request("smp/tokens", { "uri" => stale_uri })["result"]["textHash"]
    stale = client.request("smp/change", {
      "uri" => stale_uri, "version" => 3,
      "changes" => [{ "start" => insert_at, "end" => insert_at, "text" => entry.insert_text }],
    })
    expect.call("stale version change rejected", stale.dig("error", "code") == -32002 && stale.dig("error", "message").to_s.include?("stale version"))
    expect.call("stale version change leaves document intact", client.request("smp/tokens", { "uri" => stale_uri })["result"]["textHash"] == stale_hash)
    applied = client.request("smp/change", {
      "uri" => stale_uri, "version" => 6,
      "changes" => [{ "start" => insert_at, "end" => insert_at, "text" => entry.insert_text }],
    })["result"]
    expect.call("newer version change applies", applied["version"] == 6 &&
                reconstruct_tokens(client.request("smp/tokens", { "uri" => stale_uri })["result"]["tokens"]) == entry.inserted_sample)

    # Cancellation, concurrent (pipelined) requests and protocol errors.
    expect.call("cancel acknowledged", client.request("smp/cancel", { "id" => 42 })["result"]["cancelled"] == true)
    expect.call("cancel without id is a no-op", client.request("smp/cancel", {})["result"]["cancelled"] == false)
    client.send_request("smp/tokens", { "uri" => second_uri }, 710)
    client.send_request("smp/semanticTokens", { "uri" => second_uri, "mode" => "full" }, 711)
    pipelined_tokens = client.read_until { |message| message["id"] == 710 }
    pipelined_semantic = client.read_until { |message| message["id"] == 711 }
    expect.call("concurrent requests both answered", pipelined_tokens.dig("result", "uri") == second_uri &&
                ((pipelined_semantic.dig("result", "data") || []).length % 5).zero?)
    expect.call("unknown method error", error_code(client, "smp/nonexistent", {}) == -32601)
    expect.call("open without uri returns -32602", error_code(client, "smp/open", {}) == -32602)
    expect.call("change without changes returns -32602", error_code(client, "smp/change", { "uri" => second_uri, "version" => 2 }) == -32602)
    second_hash = client.request("smp/tokens", { "uri" => second_uri })["result"]["textHash"]
    expect.call("invalid change range rejected", error_code(client, "smp/change", {
      "uri" => second_uri, "version" => 2,
      "changes" => [{ "start" => 5, "end" => 1, "text" => "x" }],
    }) == -32000)
    expect.call("invalid edit leaves document intact", client.request("smp/tokens", { "uri" => second_uri })["result"]["textHash"] == second_hash)
    expect.call("unsupported encoding rejected", error_code(client, "smp/tokens", { "uri" => second_uri, "encoding" => "utf-7" }) == -32602)
    utf8_uri = "#{base}/utf8"
    client.request("smp/open", { "uri" => utf8_uri, "text" => "{\"é\": 1}\n", "version" => 1 })
    utf8_hash = client.request("smp/tokens", { "uri" => utf8_uri })["result"]["textHash"]
    expect.call("mid-character edit rejected", error_code(client, "smp/change", {
      "uri" => utf8_uri, "version" => 2,
      "changes" => [{ "start" => 2, "end" => 3, "text" => "x" }],
    }) == -32000 && client.request("smp/tokens", { "uri" => utf8_uri })["result"]["textHash"] == utf8_hash)
    batch = client.request("smp/batch", {
      "transaction" => true,
      "requests" => [
        { "id" => "a", "method" => "smp/change", "params" => { "uri" => second_uri, "version" => 2, "changes" => [{ "start" => 0, "end" => 1, "text" => "[]" }] } },
        { "id" => "b", "method" => "smp/doesNotExist", "params" => {} },
      ],
    })["result"]
    expect.call("transactional batch rolls back", batch["transaction"] == true && batch["committed"] == false && batch.dig("results", 1, "ok") == false &&
                client.request("smp/tokens", { "uri" => second_uri })["result"]["textHash"] == second_hash)
    queries_before = client.request("smp/queries", {})["result"]
    invalidated = client.request("smp/invalidate", { "reason" => "artifact update" })["result"]
    expect.call("invalidate bumps revision", invalidated["revision"] == queries_before["revision"] + 1 && invalidated["invalidated"] == true)
    expect.call("shutdown", client.request("smp/shutdown", {})["result"]["shutdown"] == true)
    client.close
  ensure
    client&.close unless client.nil? || client.wait_thread.nil? || !client.wait_thread.alive?
  end
  # rubocop:enable Metrics/AbcSize, Metrics/MethodLength

  # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
  def run_encoding_case(recorder, options, entry, encoding)
    client = ProtocolConformance::SmpClient.new(options[:bin], client_args(options, entry))
    expect = ->(name, condition, detail = nil) { recorder.expect(name, condition, detail: detail) }
    init = client.request("smp/initialize", {})["result"]
    expect.call("capabilities position encodings", init.dig("capabilities", "positionEncodings") == %w[utf-8 utf-16 utf-32])

    uri = "file:///encoding/#{encoding}/#{entry.id}"
    unicode = entry.unicode
    opened = client.request("smp/open", { "uri" => uri, "text" => unicode, "version" => 1 })["result"]
    expect.call("unicode CRLF document valid", opened["diagnostics"] == [])
    tokens = client.request("smp/tokens", { "uri" => uri, "encoding" => encoding })["result"]
    semantic = tokens["semantic"] || {}
    data = semantic["data"] || []
    expect.call("tokens semantic resultId uses #{encoding}", semantic["resultId"].to_s.include?(":#{encoding}"))
    expect.call("token stream is lossless under #{encoding}", reconstruct_tokens(tokens["tokens"]) == unicode)
    text = ProtocolConformance::PositionedText.new(unicode)
    decoded = begin
      text.decode_semantic_tokens(data, encoding)
    rescue ProtocolConformance::ProtocolError => e
      expect.call("semantic token spans decode under #{encoding}", false, e.message)
      []
    end
    expect.call("semantic token spans decode under #{encoding}", decoded.length == data.length / 5)
    target_offset = entry.unicode_target_offset
    hover = client.request("smp/hover", { "uri" => uri, "offset" => target_offset })["result"]
    expect.call("hover resolves target after astral char under #{encoding}", hover["markdown"].to_s.include?(entry.unicode_target))
    expect.call("astral target lies inside a semantic token under #{encoding}", decoded.any? { |token| token[:start] <= target_offset && target_offset < token[:end] })
    range_tokens = client.request("smp/semanticTokens", {
      "uri" => uri, "mode" => "range", "encoding" => encoding,
      "range" => { "start" => target_offset, "end" => unicode.bytesize },
    })["result"]
    expect.call("semanticTokens range covers astral target under #{encoding}", ((range_tokens["data"] || []).length % 5).zero? && !(range_tokens["data"] || []).empty?)

    astral_offset = entry.astral_offset
    changed = client.request("smp/change", {
      "uri" => uri, "version" => 2, "encoding" => encoding,
      "changes" => [{ "start" => astral_offset, "end" => astral_offset + "😀".bytesize, "text" => "é" }],
    })["result"]
    expect.call("astral range edit applies under #{encoding}", changed["diagnostics"] == [] &&
                reconstruct_tokens(client.request("smp/tokens", { "uri" => uri, "encoding" => encoding })["result"]["tokens"]) == entry.unicode_astral_replaced)

    sample_uri = "file:///encoding/#{encoding}/#{entry.id}/sample"
    client.request("smp/open", { "uri" => sample_uri, "text" => entry.sample, "version" => 1 })
    before = client.request("smp/semanticTokens", { "uri" => sample_uri, "mode" => "full", "encoding" => encoding })["result"]
    sample_changed = client.request("smp/change", {
      "uri" => sample_uri, "version" => 2, "encoding" => encoding,
      "changes" => [{ "start" => entry.insert_at, "end" => entry.insert_at, "text" => entry.insert_text }],
    })["result"]
    expect.call("CRLF incremental edit applies under #{encoding}", sample_changed["diagnostics"] == [] &&
                reconstruct_tokens(client.request("smp/tokens", { "uri" => sample_uri, "encoding" => encoding })["result"]["tokens"]) == entry.inserted_sample)
    expect.call("change semantic delta announced under #{encoding}", sample_changed.dig("semanticTokens", "resultId") != before["resultId"] &&
                (sample_changed.dig("semanticTokens", "edits") || []).any?)
    expect.call("shutdown", client.request("smp/shutdown", {})["result"]["shutdown"] == true)
    client.close
  ensure
    client&.close unless client.nil? || client.wait_thread.nil? || !client.wait_thread.alive?
  end
  # rubocop:enable Metrics/AbcSize, Metrics/MethodLength

  # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
  def run_fuzz_case(recorder, options, entry)
    client = ProtocolConformance::SmpClient.new(options[:bin], client_args(options, entry))
    expect = ->(name, condition, detail = nil) { recorder.expect(name, condition, detail: detail) }
    client.request("smp/initialize", {})

    documents = [entry.sample, entry.malformed, entry.unicode, "", "😀\r\n", "\u{FEFF}", "\u{2028}x\r\n", "\x00\r\n", "<", "{", "\\"]
    uris = documents.each_with_index.map do |document, position|
      uri = "file:///fuzz/#{entry.id}/#{position}"
      client.request("smp/open", { "uri" => uri, "text" => document, "version" => 1 })
      uri
    end
    uris << "file:///fuzz/#{entry.id}/missing"

    client.send_raw_line("{not json")
    parse_error = client.read_line
    expect.call("invalid JSON line answered with -32700", parse_error.dig("error", "code") == -32700 && parse_error["id"].nil?)
    client.send_raw_line([0xFF, 0xFE].pack("C*"))
    utf8_error = client.read_line
    expect.call("invalid UTF-8 line answered with -32700", utf8_error.dig("error", "code") == -32700 && utf8_error["id"].nil?)
    client.send_message([1, 2])
    array_reply = client.read_line
    expect.call("non-object message answered with -32600", array_reply.dig("error", "code") == -32600 && array_reply["id"].nil?)
    client.send_message({ "jsonrpc" => "2.0" })
    empty_reply = client.read_line
    expect.call("method-less message answered with -32600", empty_reply.dig("error", "code") == -32600 && empty_reply["id"].nil?)
    client.send_message({ "jsonrpc" => "2.0", "id" => 5 })
    missing_method = client.read_line
    expect.call("missing method with id answered with -32600", missing_method.dig("error", "code") == -32600 && missing_method["id"] == 5)

    requests = ProtocolConformance::Fuzz.smp_requests(
      seed: options[:seed] + Zlib.crc32(entry.id), rounds: options[:fuzz_rounds], uris: uris
    )
    violations = []
    requests.each do |id, method, params|
      client.send_request(method, params, id)
      reply = client.read_until { |message| message["id"] == id }
      violations << "#{method} ##{id}: malformed reply #{reply.inspect[0, 200]}" unless valid_reply?(reply, id, ProtocolConformance::Fuzz::ALLOWED_SMP_CODES)
      result = reply && reply["result"]
      if result.is_a?(Hash)
        semantic = result["semantic"]
        data = semantic.is_a?(Hash) ? semantic["data"] : result["data"]
        violations << "#{method} ##{id}: semantic token data length #{data.length}" if data.is_a?(Array) && !(data.length % 5).zero?
        tokens = result["tokens"]
        if tokens.is_a?(Array)
          offsets = tokens.map { |token| token["offset"] }
          violations << "#{method} ##{id}: token offsets not contiguous" unless offsets == offsets.sort
        end
      end
    end
    fuzz_ids = requests.map(&:first)
    duplicates = client.pending_replies.count { |message| fuzz_ids.include?(message["id"]) }
    expect.call("fuzz: every request answered exactly once", violations.empty? && duplicates.zero?, (violations + ["#{duplicates} duplicate replies"]).first)
    expect.call("fuzz: server remains responsive", client.request("smp/queries", {})["result"].is_a?(Hash))
    expect.call("shutdown", client.request("smp/shutdown", {})["result"]["shutdown"] == true)
    client.close
  ensure
    client&.close unless client.nil? || client.wait_thread.nil? || !client.wait_thread.alive?
  end
  # rubocop:enable Metrics/AbcSize, Metrics/MethodLength

  def main
    options = ProtocolConformance.parse_options(ARGV, protocol: "smp")
    if options[:closure]
      ProtocolConformance.print_closure(options[:matrix_path], options[:languages])
      exit 0
    end
    entries = ProtocolConformance::Matrix.load(options[:matrix_path], languages: options[:languages])
    ProtocolConformance.require_language_artifacts!(options[:build_dir], entries.map(&:id))
    ProtocolConformance.require_file!(options[:vocabulary], "vocabulary")
    ProtocolConformance.require_file!(theme_path(options), "theme artifact (build themes or pass --build-dir)")
    unless File.executable?(options[:bin])
      raise ProtocolConformance::MissingArtifacts,
            "semalume-rs binary not found or not executable: #{options[:bin]} (build with `cargo build --release` or pass --bin)"
    end
    recorder = ProtocolConformance::Recorder.new
    recorder.record_case("baseline/json", language: "json", kind: "plain", category: "baseline") do
      run_baseline(recorder, options)
    end
    entries.each do |entry|
      recorder.record_case("matrix/#{entry.kind}:#{entry.id}", language: entry.id, kind: entry.kind, category: "matrix") do
        run_matrix_language(recorder, options, entry)
      end
      ProtocolConformance::ENCODINGS.each do |encoding|
        recorder.record_case("encoding/#{encoding}:#{entry.id}", language: entry.id, kind: entry.kind, category: "encoding:#{encoding}") do
          run_encoding_case(recorder, options, entry, encoding)
        end
      end
      recorder.record_case("fuzz/#{entry.id}", language: entry.id, kind: entry.kind, category: "fuzz") do
        run_fuzz_case(recorder, options, entry)
      end
    end
    ProtocolConformance.finalize(
      protocol: "smp", label: "SMP conformance", tool: TOOL,
      extra: { "protocol" => "smp", "protocol_version" => "1.0.0" },
      recorder: recorder, entries: entries, matrix_path: options[:matrix_path],
      coverage: COVERAGE, options: options
    )
  rescue ProtocolConformance::MissingArtifacts, ProtocolConformance::MatrixError, ProtocolConformance::ProtocolError => e
    warn "SMP conformance error: #{e.message}"
    exit 1
  end
end

SmpConformance.main
