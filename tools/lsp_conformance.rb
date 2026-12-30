#!/usr/bin/env ruby
# frozen_string_literal: true

# LSP 3.18 conformance suite for the shared Semalume language-service adapter:
# initialize/capabilities, incremental document sync, push+pull diagnostics,
# semantic tokens full/delta/range, navigation, completion/resolve, symbols,
# folding/selection/inlay hints, code actions/links/lenses, formatting
# (document/range/ranges/on-type), cancellation, invalid requests, LSP 3.19
# capability gating, and UTF-8/16/32 position negotiation.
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

module LspConformance
  TOOL = "grammars/tools/lsp_conformance.rb"
  COVERAGE = %w[
    lsp-3.18-baseline lsp-3.19-gated embedded-routing delegate-routing
    literate-routing utf-8 utf-16 utf-32 astral-unicode crlf
    malformed-recovery incremental-edits multi-document-workspace cancellation
    stale-versions concurrent-requests malformed-params unknown-methods
    invalid-ranges json-rpc-errors transport-parse-errors protocol-fuzz
  ].freeze

  module_function

  def first_token(tokens, text)
    tokens.find { |token| token[:length].positive? && !text.text.byteslice(token[:start], token[:end] - token[:start]).to_s.strip.empty? }
  end

  def hover_roles(client, uri, text, tokens, encoding)
    tokens.filter_map do |token|
      response = client.request("textDocument/hover", {
        textDocument: { uri: uri },
        position: text.position(token[:start], encoding),
      })
      markdown = response.dig("result", "contents", "value").to_s
      { role: markdown[/Semalume role: \*\*([^*]+)\*\*/, 1], language: markdown[/Embedded language: `([^`]+)`/, 1] }
    end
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

  # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
  def run_baseline(recorder, options)
    bin = options[:bin]
    paths = ProtocolConformance.artifact_paths(options[:build_dir], "json")
    grammar = paths[:grammar]
    classification = paths[:classification]
    vocabulary = options[:vocabulary]
    model = paths[:model]
    expect = ->(name, condition, detail = nil) { recorder.expect(name, condition, detail: detail) }

    client = ProtocolConformance::LspClient.new(bin, grammar, classification, vocabulary, model)
    init = client.request("initialize", {
      processId: nil, rootUri: nil,
      capabilities: {
        general: { positionEncodings: ["utf-16"] },
        textDocument: {
          semanticTokens: { requests: { full: { delta: true }, range: true } },
        },
      },
    }, id: 1)
    caps = init.dig("result", "capabilities") || {}
    expect.call("initialize returns serverInfo", init.dig("result", "serverInfo", "name") == "semalume-rs")
    expect.call("positionEncoding negotiated utf-16", caps["positionEncoding"] == "utf-16")
    expect.call("document sync incremental", caps.dig("textDocumentSync", "change") == 2)
    expect.call("semantic tokens legend tokenTypes", caps.dig("semanticTokensProvider", "legend", "tokenTypes").is_a?(Array))
    expect.call("semantic tokens legend tokenModifiers", caps.dig("semanticTokensProvider", "legend", "tokenModifiers").is_a?(Array))
    expect.call("semantic tokens full delta", caps.dig("semanticTokensProvider", "full", "delta") == true)
    expect.call("semantic tokens range", caps.dig("semanticTokensProvider", "range") == true)
    expect.call("diagnostic provider pull", caps.dig("diagnosticProvider", "interFileDependencies") == false)
    expect.call("workspace diagnostics", caps.dig("diagnosticProvider", "workspaceDiagnostics") == true)
    expect.call("hover provider", caps["hoverProvider"] == true)
    expect.call("completion provider resolve", caps.dig("completionProvider", "resolveProvider") == true)
    expect.call("definition provider", caps["definitionProvider"] == true)
    expect.call("declaration provider", caps["declarationProvider"] == true)
    expect.call("references provider", caps["referencesProvider"] == true)
    expect.call("call hierarchy provider", caps["callHierarchyProvider"] == true)
    expect.call("rename provider prepare", caps.dig("renameProvider", "prepareProvider") == true)
    expect.call("document highlight provider", caps["documentHighlightProvider"] == true)
    expect.call("document symbol provider", caps["documentSymbolProvider"] == true)
    expect.call("workspace symbol provider", caps["workspaceSymbolProvider"] == true)
    expect.call("folding range provider", caps["foldingRangeProvider"] == true)
    expect.call("selection range provider", caps["selectionRangeProvider"] == true)
    expect.call("inlay hint provider", caps["inlayHintProvider"].is_a?(Hash) || caps["inlayHintProvider"] == true)
    expect.call("code action provider", caps["codeActionProvider"].is_a?(Hash))
    expect.call("document link provider", caps["documentLinkProvider"].is_a?(Hash))
    expect.call("code lens provider", caps["codeLensProvider"].is_a?(Hash))
    expect.call("formatting provider", caps["documentFormattingProvider"] == true)
    expect.call("range formatting provider", caps["documentRangeFormattingProvider"] == true)
    expect.call("on type formatting provider", caps.dig("documentOnTypeFormattingProvider", "firstTriggerCharacter") == "\n")
    expect.call("lsp319 gate off by default", caps["experimental"].nil?)
    expect.call("workspace textDocumentContent capability", caps.dig("workspace", "textDocumentContent", "schemes").is_a?(Array))
    expect.call("code action kinds include refactor rewrite", (caps.dig("codeActionProvider", "codeActionKinds") || []).include?("refactor.rewrite.semalume"))
    expect.call("code action kind documentation gated off", caps.dig("codeActionProvider", "documentation").nil?)
    client.notify("initialized", {})

    uri = "file:///sample.json"
    text = "{\"a\": [1, true], \"b\": \"x\"}\n"
    client.notify("textDocument/didOpen", {
      textDocument: { uri: uri, languageId: "json", version: 1, text: text }
    })
    publish = client.wait_notification("textDocument/publishDiagnostics")
    expect.call("diagnostics notification empty for valid document", publish.dig("params", "diagnostics") == [])

    content = client.request("workspace/textDocumentContent", { uri: uri }, id: 35)
    expect.call("workspace/textDocumentContent returns open document text", content.dig("result", "text") == text)
    missing_content = client.request("workspace/textDocumentContent", { uri: "file:///unknown-doc.json" }, id: 36)
    expect.call("workspace/textDocumentContent rejects unknown uri", missing_content.dig("error", "code") == -32602)

    inline = client.request("textDocument/inlineCompletion", {
      textDocument: { uri: uri },
      position: { line: 0, character: 12 },
      context: { triggerKind: 2 },
    }, id: 37)
    inline_item = (inline.dig("result", "items") || []).first || {}
    expect.call("inlineCompletion model-aware picks keyword candidate", inline_item["insertText"] == "true" && inline_item.dig("range", "start", "character") == 10)
    inline_selected = client.request("textDocument/inlineCompletion", {
      textDocument: { uri: uri },
      position: { line: 0, character: 12 },
      context: {
        triggerKind: 1,
        selectedCompletionInfo: {
          range: { start: { line: 0, character: 10 }, end: { line: 0, character: 12 } },
          text: "tr",
        },
      },
    }, id: 38)
    selected_item = (inline_selected.dig("result", "items") || []).first || {}
    expect.call("inlineCompletion respects selectedCompletionInfo range", selected_item["insertText"] == "true" && selected_item.dig("range", "start", "character") == 10 && selected_item.dig("range", "end", "character") == 12)

    full = client.request("textDocument/semanticTokens/full", { textDocument: { uri: uri } }, id: 2)
    data = full.dig("result", "data") || []
    result_id = full.dig("result", "resultId")
    expect.call("semantic tokens data length", data.length.positive? && (data.length % 5).zero?)
    expect.call("semantic tokens resultId", result_id.is_a?(String) && !result_id.empty?)

    range = client.request("textDocument/semanticTokens/range", {
      textDocument: { uri: uri },
      range: { start: { line: 0, character: 0 }, end: { line: 0, character: 5 } },
    }, id: 3)
    expect.call("semantic tokens range data", (range.dig("result", "data") || []).length.positive?)

    hover = client.request("textDocument/hover", {
      textDocument: { uri: uri }, position: { line: 0, character: 2 },
    }, id: 4)
    expect.call("hover returns role", hover.dig("result", "contents", "value").to_s.include?("entity.name.label"))

    completion = client.request("textDocument/completion", {
      textDocument: { uri: uri }, position: { line: 0, character: 2 },
    }, id: 5)
    items = completion.dig("result", "items") || []
    expect.call("completion returns vocabulary roles", items.any? { |item| item.dig("data", "kind") == "role" })
    expect.call("completion returns document words", items.any? { |item| item.dig("data", "kind") == "word" })
    role_item = items.find { |item| item.dig("data", "kind") == "role" }
    resolved = client.request("completionItem/resolve", role_item, id: 6)
    expect.call("completionItem/resolve adds documentation", resolved.dig("result", "documentation", "value").to_s.include?("Semalume role"))

    definition = client.request("textDocument/definition", {
      textDocument: { uri: uri }, position: { line: 0, character: 2 },
    }, id: 7)
    expect.call("definition returns locations", definition.dig("result").is_a?(Array) && definition.dig("result").any?)
    declaration = client.request("textDocument/declaration", {
      textDocument: { uri: uri }, position: { line: 0, character: 2 },
    }, id: 8)
    expect.call("declaration returns locations", declaration.dig("result").is_a?(Array) || declaration.dig("result").nil?)

    references = client.request("textDocument/references", {
      textDocument: { uri: uri }, position: { line: 0, character: 2 },
      context: { includeDeclaration: true },
    }, id: 9)
    expect.call("references returns locations", references.dig("result").is_a?(Array) && references.dig("result").any?)

    prepare = client.request("textDocument/prepareRename", {
      textDocument: { uri: uri }, position: { line: 0, character: 2 },
    }, id: 10)
    expect.call("prepareRename returns range+placeholder", prepare.dig("result", "placeholder").to_s.include?("a"))
    rename = client.request("textDocument/rename", {
      textDocument: { uri: uri }, position: { line: 0, character: 2 }, newName: "\"z\"",
    }, id: 11)
    rename_edits = rename.dig("result", "changes", uri) || []
    expect.call("rename returns workspace edits", rename_edits.any? { |edit| edit["newText"] == "\"z\"" })

    highlights = client.request("textDocument/documentHighlight", {
      textDocument: { uri: uri }, position: { line: 0, character: 2 },
    }, id: 12)
    expect.call("documentHighlight returns ranges", (highlights.dig("result") || []).any?)

    symbols = client.request("textDocument/documentSymbol", { textDocument: { uri: uri } }, id: 13)
    expect.call("documentSymbol returns symbols", (symbols.dig("result") || []).any?)
    workspace_symbols = client.request("workspace/symbol", { query: "a" }, id: 14)
    expect.call("workspace/symbol returns symbols", (workspace_symbols.dig("result") || []).any?)

    multi_uri = "file:///multi.json"
    multi_text = "{\n  \"items\": [\n    1,\n    2\n  ]\n}\n"
    client.notify("textDocument/didOpen", {
      textDocument: { uri: multi_uri, languageId: "json", version: 1, text: multi_text }
    })
    client.wait_notification("textDocument/publishDiagnostics")

    xref_uri = "file:///xref.json"
    client.notify("textDocument/didOpen", {
      textDocument: { uri: xref_uri, languageId: "json", version: 1, text: "{\"a\": 5}\n" }
    })
    client.wait_notification("textDocument/publishDiagnostics")
    xref_refs = client.request("textDocument/references", {
      textDocument: { uri: uri }, position: { line: 0, character: 2 },
      context: { includeDeclaration: true },
    }, id: 40)
    expect.call("references include cross-document occurrences", (xref_refs.dig("result") || []).any? { |loc| loc["uri"] == xref_uri })
    xref_rename = client.request("textDocument/rename", {
      textDocument: { uri: uri }, position: { line: 0, character: 2 }, newName: "alpha",
    }, id: 41)
    xref_changes = xref_rename.dig("result", "changes") || {}
    expect.call("rename includes cross-document edits", xref_changes.key?(xref_uri) && xref_changes.key?(uri) && xref_changes.values.all? { |edits| edits.all? { |edit| edit["newText"] == "alpha" } })
    call_prepare = client.request("textDocument/prepareCallHierarchy", {
      textDocument: { uri: uri }, position: { line: 0, character: 2 },
    }, id: 42)
    call_item = (call_prepare.dig("result") || []).first
    expect.call("prepareCallHierarchy returns item", call_item.is_a?(Hash) && call_item["uri"] == uri && call_item["name"].to_s.include?("a") && call_item.dig("data", "offset").is_a?(Integer))
    incoming = client.request("callHierarchy/incomingCalls", { item: call_item }, id: 43)
    expect.call("callHierarchy incoming calls", (incoming.dig("result") || []).any? { |entry| entry.dig("from", "uri") == xref_uri })
    outgoing = client.request("callHierarchy/outgoingCalls", { item: call_item }, id: 44)
    expect.call("callHierarchy outgoing calls returns array", outgoing.dig("result").is_a?(Array))

    folding = client.request("textDocument/foldingRange", { textDocument: { uri: multi_uri } }, id: 15)
    expect.call("folding ranges", (folding.dig("result") || []).any? { |r| r["startLine"] == 0 && r["endLine"] && r["endLine"] >= 5 })

    selection = client.request("textDocument/selectionRange", {
      textDocument: { uri: multi_uri }, positions: [{ line: 2, character: 4 }],
    }, id: 16)
    first_selection = (selection.dig("result") || []).first || {}
    expect.call("selectionRange nested", first_selection["range"].is_a?(Hash) && first_selection["parent"].is_a?(Hash))

    hints = client.request("textDocument/inlayHint", {
      textDocument: { uri: multi_uri }, range: { start: { line: 0, character: 0 }, end: { line: 5, character: 0 } },
    }, id: 17)
    expect.call("inlay hints", (hints.dig("result") || []).any?)
    hint_resolved = hints.dig("result").first
    expect.call("inlayHint/resolve", client.request("inlayHint/resolve", hint_resolved, id: 18).dig("result", "label") == hint_resolved["label"])

    lenses = client.request("textDocument/codeLens", { textDocument: { uri: multi_uri } }, id: 19)
    expect.call("code lenses", (lenses.dig("result") || []).any?)
    lens_resolved = client.request("codeLens/resolve", lenses.dig("result").first, id: 20)
    expect.call("codeLens/resolve returns command", lens_resolved.dig("result", "command", "command") == "semalume.showRole")

    link_uri = "file:///links.json"
    client.notify("textDocument/didOpen", {
      textDocument: { uri: link_uri, languageId: "json", version: 1, text: "{\"u\": \"https://example.com/x\"}\n" }
    })
    client.wait_notification("textDocument/publishDiagnostics")
    links = client.request("textDocument/documentLink", { textDocument: { uri: link_uri } }, id: 21)
    expect.call("document links", (links.dig("result") || []).any? { |link| link["target"] == "https://example.com/x" })

    ugly_uri = "file:///ugly.json"
    ugly_text = "{\"a\":[1,2]}"
    client.notify("textDocument/didOpen", {
      textDocument: { uri: ugly_uri, languageId: "json", version: 1, text: ugly_text }
    })
    client.wait_notification("textDocument/publishDiagnostics")

    actions = client.request("textDocument/codeAction", {
      textDocument: { uri: ugly_uri },
      range: { start: { line: 0, character: 0 }, end: { line: 0, character: ugly_text.length } },
      context: { diagnostics: [] },
    }, id: 22)
    action = (actions.dig("result") || []).find { |item| item["kind"] == "source.fixAll.semalume" }
    expect.call("code action source.fixAll", !action.nil?)
    expect.call("codeAction/resolve", client.request("codeAction/resolve", action, id: 23).dig("result", "title") == action["title"])
    wrap_plain_response = client.request("textDocument/codeAction", {
      textDocument: { uri: ugly_uri },
      range: { start: { line: 0, character: 5 }, end: { line: 0, character: 10 } },
      context: { diagnostics: [] },
    }, id: 39)
    plain_wrap = (wrap_plain_response.dig("result") || []).find do |item|
      item["kind"] == "refactor.rewrite.semalume" && item.dig("edit", "changes", ugly_uri, 0, "newText") == "{[1,2]}"
    end
    expect.call("refactor wrap action plain changes when snippet unsupported", !plain_wrap.nil? && plain_wrap.dig("edit", "documentChanges").nil?)

    formatted = client.request("textDocument/formatting", {
      textDocument: { uri: ugly_uri }, options: { tabSize: 2, insertSpaces: true },
    }, id: 24)
    expect.call("formatting returns edits", (formatted.dig("result") || []).any?)

    range_format = client.request("textDocument/rangeFormatting", {
      textDocument: { uri: ugly_uri },
      range: { start: { line: 0, character: 0 }, end: { line: 0, character: ugly_text.length } },
      options: { tabSize: 2, insertSpaces: true },
    }, id: 25)
    expect.call("rangeFormatting returns edits", (range_format.dig("result") || []).any?)

    ranges_format = client.request("textDocument/rangesFormatting", {
      textDocument: { uri: ugly_uri },
      ranges: [{ start: { line: 0, character: 0 }, end: { line: 0, character: ugly_text.length } }],
      options: { tabSize: 2, insertSpaces: true },
    }, id: 26)
    expect.call("rangesFormatting returns edits", (ranges_format.dig("result") || []).any?)

    on_type = client.request("textDocument/onTypeFormatting", {
      textDocument: { uri: ugly_uri },
      position: { line: 0, character: ugly_text.length }, ch: "}",
      options: { tabSize: 2, insertSpaces: true },
    }, id: 27)
    expect.call("onTypeFormatting returns edits", (on_type.dig("result") || []).any?)
    on_type_none = client.request("textDocument/onTypeFormatting", {
      textDocument: { uri: ugly_uri },
      position: { line: 0, character: ugly_text.length }, ch: "x",
      options: { tabSize: 2, insertSpaces: true },
    }, id: 28)
    expect.call("onTypeFormatting ignores non-trigger", on_type_none.dig("result") == [])

    # Incremental didChange: insert "0, " before "true" on line 0.
    client.notify("textDocument/didChange", {
      textDocument: { uri: uri, version: 2 },
      contentChanges: [{
        range: { start: { line: 0, character: 10 }, end: { line: 0, character: 10 } },
        text: "0, ",
      }],
    })
    changed_publish = client.wait_notification("textDocument/publishDiagnostics")
    expect.call("incremental change stays valid", changed_publish.dig("params", "diagnostics") == [])

    delta = client.request("textDocument/semanticTokens/full/delta", {
      textDocument: { uri: uri }, previousResultId: result_id,
    }, id: 29)
    expect.call("semantic tokens delta edits", delta.dig("result", "edits").is_a?(Array) && delta.dig("result", "edits").any?)
    expect.call("semantic tokens delta new resultId", delta.dig("result", "resultId") != result_id)
    full_after = client.request("textDocument/semanticTokens/full", { textDocument: { uri: uri } }, id: 30)
    expect.call("semantic tokens full after change", (full_after.dig("result", "data") || []).length != data.length)

    client.notify("textDocument/didChange", {
      textDocument: { uri: uri, version: 3 },
      contentChanges: [{ text: "{\"a\": [1, 2, }" }],
    })
    malformed = client.wait_notification("textDocument/publishDiagnostics")
    expect.call("recovery diagnostics reported", malformed.dig("params", "diagnostics").to_a.any?)
    pull = client.request("textDocument/diagnostic", { textDocument: { uri: uri } }, id: 31)
    expect.call("pull diagnostics full", pull.dig("result", "kind") == "full" && (pull.dig("result", "items") || []).any?)
    workspace_diag = client.request("workspace/diagnostic", {}, id: 32)
    expect.call("workspace diagnostics include invalid doc", (workspace_diag.dig("result", "items") || []).any?)

    client.notify("$/cancelRequest", { id: 500 })
    cancelled = client.request("textDocument/hover", {
      textDocument: { uri: uri }, position: { line: 0, character: 0 },
    }, id: 500)
    expect.call("$/cancelRequest returns RequestCancelled", cancelled.dig("error", "code") == -32800)

    unknown = client.request("workspace/nonexistent", {}, id: 501)
    expect.call("unknown method returns -32601", unknown.dig("error", "code") == -32601)

    shutdown = client.request("shutdown", nil, id: 502)
    expect.call("shutdown ok", shutdown.key?("result"))
    client.notify("exit", nil)
    client.close

    # Second connection: utf-32 negotiation + LSP 3.19 capability gating.
    client2 = ProtocolConformance::LspClient.new(bin, grammar, classification, vocabulary, model)
    init2 = client2.request("initialize", {
      processId: nil, rootUri: nil,
      capabilities: {
        general: { positionEncodings: ["utf-32"] },
        experimental: { semalume: { lsp319: true } },
      },
    }, id: 1)
    caps2 = init2.dig("result", "capabilities") || {}
    expect.call("utf-32 positionEncoding negotiated", caps2["positionEncoding"] == "utf-32")
    expect.call("lsp319 gate advertised when requested", caps2.dig("experimental", "semalume", "lsp319", "semanticTokensLanguageMetadata") == true)
    client2.notify("initialized", {})
    astral_uri = "file:///astral.json"
    client2.notify("textDocument/didOpen", {
      textDocument: { uri: astral_uri, languageId: "json", version: 1, text: "{\"😀\": 1}" }
    })
    client2.wait_notification("textDocument/publishDiagnostics")
    astral = client2.request("textDocument/semanticTokens/full", { textDocument: { uri: astral_uri } }, id: 2)
    astral_data = astral.dig("result", "data") || []
    # Second token is the key `"😀"` (quote + emoji + quote = 3 UTF-32 units).
    expect.call("utf-32 token length counts astral char as 1", astral_data[7] == 3)
    augmented = client2.request("semalume/experimental/augmentedSemanticTokens", {
      textDocument: { uri: astral_uri },
    }, id: 3)
    expect.call("lsp319 augmented semantic tokens", (augmented.dig("result", "tokens") || []).any? { |token| token.key?("language") })
    client2.request("shutdown", nil, id: 4)
    client2.notify("exit", nil)
    client2.close

    # Third connection: LSP 3.18 snippet edits in workspace edits, code action
    # kind documentation, completion itemDefaults editRange/applyKind + snippets.
    client3 = ProtocolConformance::LspClient.new(bin, grammar, classification, vocabulary, model)
    init3 = client3.request("initialize", {
      processId: nil, rootUri: nil,
      capabilities: {
        general: { positionEncodings: ["utf-16"] },
        textDocument: {
          completion: {
            completionItem: { snippetSupport: true },
            completionList: {
              itemDefaults: ["commitCharacters", "editRange", "insertTextFormat", "data"],
              applyKindSupport: true,
            },
          },
          codeAction: { documentationSupport: true },
        },
        workspace: { workspaceEdit: { documentChanges: true, snippetEditSupport: true } },
      },
    }, id: 1)
    caps3 = init3.dig("result", "capabilities") || {}
    docs3 = caps3.dig("codeActionProvider", "documentation") || []
    expect.call("code action kind documentation advertised when supported", docs3.any? { |entry| entry["kind"] == "source.fixAll.semalume" && entry.dig("command", "command") == "semalume.documentation" } && docs3.any? { |entry| entry["kind"] == "refactor.rewrite.semalume" })
    expect.call("lsp319 remains gated for 3.18-only client", caps3["experimental"].nil?)
    client3.notify("initialized", {})
    uri3 = "file:///snippet.json"
    client3.notify("textDocument/didOpen", {
      textDocument: { uri: uri3, languageId: "json", version: 1, text: "{\"a\":[1,2]}" }
    })
    client3.wait_notification("textDocument/publishDiagnostics")
    completion3 = client3.request("textDocument/completion", {
      textDocument: { uri: uri3 }, position: { line: 0, character: 11 },
    }, id: 2)
    result3 = completion3.dig("result") || {}
    expect.call("completion itemDefaults editRange honoured", result3.dig("itemDefaults", "editRange").is_a?(Hash))
    expect.call("completion applyKind replace/merge", result3.dig("applyKind", "commitCharacters") == 1 && result3.dig("applyKind", "data") == 2)
    expect.call("completion snippet pair items", (result3["items"] || []).any? { |item| item["insertTextFormat"] == 2 && item["kind"] == 15 && item["insertText"].to_s.include?("${1}") })
    action3 = client3.request("textDocument/codeAction", {
      textDocument: { uri: uri3 },
      range: { start: { line: 0, character: 5 }, end: { line: 0, character: 10 } },
      context: { diagnostics: [] },
    }, id: 3)
    snippet_action = (action3.dig("result") || []).find do |item|
      item["kind"] == "refactor.rewrite.semalume" &&
        item.dig("edit", "documentChanges", 0, "edits", 0, "snippet", "kind") == "snippet"
    end
    expect.call("snippet workspace edit uses SnippetTextEdit", !snippet_action.nil? && snippet_action.dig("edit", "documentChanges", 0, "textDocument", "version").is_a?(Integer) && snippet_action.dig("edit", "documentChanges", 0, "edits", 0, "snippet", "value").to_s.include?("${1:[1,2]}"))
    client3.request("shutdown", nil, id: 4)
    client3.notify("exit", nil)
    client3.close
  end
  # rubocop:enable Metrics/AbcSize, Metrics/MethodLength

  # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
  def run_matrix_language(recorder, options, entry)
    paths = ProtocolConformance.artifact_paths(options[:build_dir], entry.id)
    client = ProtocolConformance::LspClient.new(
      options[:bin], paths[:grammar], paths[:classification], options[:vocabulary], paths[:model],
      language: entry.id
    )
    expect = ->(name, condition, detail = nil) { recorder.expect(name, condition, detail: detail) }
    encoding = "utf-16"
    base = "file:///matrix/#{entry.id}"
    init = client.request("initialize", {
      processId: nil, rootUri: nil,
      capabilities: { general: { positionEncodings: [encoding] } },
    }, id: 1)
    caps = init.dig("result", "capabilities") || {}
    expect.call("initialize returns serverInfo", init.dig("result", "serverInfo", "name") == "semalume-rs")
    expect.call("positionEncoding negotiated", caps["positionEncoding"] == encoding)
    expect.call("incremental document sync advertised", caps.dig("textDocumentSync", "change") == 2)
    expect.call("lsp319 gate off by default", caps["experimental"].nil?)
    client.notify("initialized", {})

    sample_uri = "#{base}/sample"
    sample = entry.sample
    client.notify("textDocument/didOpen", {
      textDocument: { uri: sample_uri, languageId: entry.id, version: 1, text: sample }
    })
    expect.call("valid sample has no diagnostics", client.wait_diagnostics(sample_uri) == [])
    full = client.request("textDocument/semanticTokens/full", { textDocument: { uri: sample_uri } }, id: 2)
    data = full.dig("result", "data") || []
    result_id = full.dig("result", "resultId")
    expect.call("semantic tokens full", data.length.positive? && (data.length % 5).zero?)
    text = ProtocolConformance::PositionedText.new(sample)
    tokens = begin
      text.decode_semantic_tokens(data, encoding)
    rescue ProtocolConformance::ProtocolError => e
      expect.call("semantic token spans decode", false, e.message)
      []
    end
    expect.call("semantic token spans decode", tokens.length == data.length / 5)
    first = first_token(tokens, text) || { start: 0, end: 0 }
    expect.call("hover resolves token role", !first.nil? && !client.request("textDocument/hover", {
      textDocument: { uri: sample_uri }, position: text.position(first[:start], encoding),
    }, id: 3).dig("result").nil?)
    roles = hover_roles(client, sample_uri, text, tokens, encoding)
    entry.roles.each do |role|
      expect.call("token roles include #{role}", roles.any? { |item| item[:role] == role })
    end
    entry.embedded_languages.each do |language|
      expect.call("hover reports embedded language #{language}", roles.any? { |item| item[:language] == language })
    end

    expect.call("document symbols from sample", (client.request("textDocument/documentSymbol", { textDocument: { uri: sample_uri } }, id: 4).dig("result") || []).any?)
    expect.call("folding ranges array", client.request("textDocument/foldingRange", { textDocument: { uri: sample_uri } }, id: 5).dig("result").is_a?(Array))
    selection = client.request("textDocument/selectionRange", {
      textDocument: { uri: sample_uri }, positions: [text.position(first[:start], encoding)],
    }, id: 6)
    expect.call("selection range nested", selection.dig("result", 0, "range").is_a?(Hash) && selection.dig("result", 0, "parent").is_a?(Hash))
    expect.call("inlay hints array", client.request("textDocument/inlayHint", {
      textDocument: { uri: sample_uri }, range: { start: { line: 0, character: 0 }, end: { line: 99, character: 0 } },
    }, id: 7).dig("result").is_a?(Array))
    expect.call("code lenses array", client.request("textDocument/codeLens", { textDocument: { uri: sample_uri } }, id: 8).dig("result").is_a?(Array))

    # Incremental edit expressed in negotiated (utf-16) position units.
    insert_position = text.position(entry.insert_at, encoding)
    client.notify("textDocument/didChange", {
      textDocument: { uri: sample_uri, version: 2 },
      contentChanges: [{ range: { start: insert_position, end: insert_position }, text: entry.insert_text }],
    })
    expect.call("incremental edit stays valid", client.wait_diagnostics(sample_uri) == [])
    content = client.request("workspace/textDocumentContent", { uri: sample_uri }, id: 9)
    expect.call("incremental edit applies at position", content.dig("result", "text") == entry.inserted_sample)
    delta = client.request("textDocument/semanticTokens/full/delta", {
      textDocument: { uri: sample_uri }, previousResultId: result_id,
    }, id: 10)
    expect.call("semantic tokens delta after edit", delta.dig("result", "edits").is_a?(Array) && delta.dig("result", "edits").any? && delta.dig("result", "resultId") != result_id)
    full_after = client.request("textDocument/semanticTokens/full", { textDocument: { uri: sample_uri } }, id: 11)
    expect.call("semantic tokens full after edit", (full_after.dig("result", "data") || []).length != data.length)

    # Malformed (recovery) document and repair.
    malformed_uri = "#{base}/malformed"
    client.notify("textDocument/didOpen", {
      textDocument: { uri: malformed_uri, languageId: entry.id, version: 1, text: entry.malformed }
    })
    malformed_diagnostics = client.wait_diagnostics(malformed_uri)
    if entry.expect_recovery_diagnostics
      expect.call("recovery diagnostics reported", malformed_diagnostics.to_a.any?)
    else
      expect.call("malformed document accepted", malformed_diagnostics.is_a?(Array))
    end
    malformed_full = client.request("textDocument/semanticTokens/full", { textDocument: { uri: malformed_uri } }, id: 12)
    expect.call("malformed document tokenizes", ((malformed_full.dig("result", "data") || []).length % 5).zero? && !malformed_full.key?("error"))
    expect.call("hover on malformed document answers", !client.request("textDocument/hover", {
      textDocument: { uri: malformed_uri }, position: { line: 0, character: 0 },
    }, id: 13).key?("error"))
    pull = client.request("textDocument/diagnostic", { textDocument: { uri: malformed_uri } }, id: 14)
    expect.call("pull diagnostics for malformed document", pull.dig("result", "kind") == "full" && (pull.dig("result", "items") || []).length == malformed_diagnostics.length)
    client.notify("textDocument/didChange", {
      textDocument: { uri: malformed_uri, version: 2 }, contentChanges: [{ text: sample }]
    })
    expect.call("repair after malformed document clears diagnostics", client.wait_diagnostics(malformed_uri) == [])

    # Multi-document workspace.
    second_uri = "#{base}/second"
    client.notify("textDocument/didOpen", {
      textDocument: { uri: second_uri, languageId: entry.id, version: 1, text: sample }
    })
    expect.call("second document opens cleanly", client.wait_diagnostics(second_uri) == [])
    expect.call("multi-document workspace tracks each document",
                client.request("workspace/textDocumentContent", { uri: sample_uri }, id: 15).dig("result", "text") == entry.inserted_sample &&
                client.request("workspace/textDocumentContent", { uri: second_uri }, id: 16).dig("result", "text") == sample)
    workspace_symbols = client.request("workspace/symbol", { query: "" }, id: 17)
    symbol_uris = (workspace_symbols.dig("result") || []).map { |symbol| symbol.dig("location", "uri") }.uniq
    expect.call("workspace symbols aggregate open documents", symbol_uris.include?(sample_uri) && symbol_uris.include?(second_uri))
    workspace_diag = client.request("workspace/diagnostic", {}, id: 18)
    expect.call("workspace diagnostics aggregate open documents", (workspace_diag.dig("result", "items") || []).all? { |item| item["items"].is_a?(Array) })

    # Stale versions are ignored; newer versions apply.
    stale_uri = "#{base}/stale"
    client.notify("textDocument/didOpen", {
      textDocument: { uri: stale_uri, languageId: entry.id, version: 5, text: sample }
    })
    client.wait_diagnostics(stale_uri)
    client.notify("textDocument/didChange", {
      textDocument: { uri: stale_uri, version: 3 },
      contentChanges: [{ range: { start: insert_position, end: insert_position }, text: entry.insert_text }],
    })
    expect.call("stale version change ignored", client.wait_diagnostics(stale_uri) == [] &&
                client.request("workspace/textDocumentContent", { uri: stale_uri }, id: 19).dig("result", "text") == sample)
    client.notify("textDocument/didChange", {
      textDocument: { uri: stale_uri, version: 6 },
      contentChanges: [{ range: { start: insert_position, end: insert_position }, text: entry.insert_text }],
    })
    expect.call("newer version change applies", client.wait_diagnostics(stale_uri) == [] &&
                client.request("workspace/textDocumentContent", { uri: stale_uri }, id: 20).dig("result", "text") == entry.inserted_sample)

    # Cancellation and concurrent (pipelined) requests.
    client.notify("$/cancelRequest", { id: 700 })
    cancelled = client.request("textDocument/hover", { textDocument: { uri: second_uri }, position: text.position(first[:start], encoding) }, id: 700)
    expect.call("$/cancelRequest returns RequestCancelled", cancelled.dig("error", "code") == -32800)
    client.send_request("textDocument/hover", { textDocument: { uri: second_uri }, position: text.position(first[:start], encoding) }, 710)
    client.send_request("textDocument/semanticTokens/full", { textDocument: { uri: second_uri } }, 711)
    pipelined_hover = client.read_until { |message| message["id"] == 710 }
    pipelined_tokens = client.read_until { |message| message["id"] == 711 }
    expect.call("concurrent requests both answered", !pipelined_hover.dig("result").nil? && ((pipelined_tokens.dig("result", "data") || []).length % 5).zero?)

    # Protocol robustness: unknown methods, malformed params, invalid ranges.
    expect.call("unknown method returns -32601", client.request("workspace/nonexistent", {}, id: 720).dig("error", "code") == -32601)
    client.send_message({ jsonrpc: "2.0", id: 721 })
    expect.call("missing method returns -32600", client.read_until { |message| message["id"] == 721 }.dig("error", "code") == -32600)
    expect.call("malformed params answered without crash", !client.request("textDocument/hover", 42, id: 722).key?("error"))
    expect.call("missing document returns -32602", client.request("textDocument/semanticTokens/full", {}, id: 723).dig("error", "code") == -32602)
    inverted = client.request("textDocument/semanticTokens/range", {
      textDocument: { uri: second_uri }, range: { start: { line: 1, character: 4 }, end: { line: 0, character: 0 } },
    }, id: 724)
    expect.call("inverted range clamps to empty", ((inverted.dig("result", "data") || []).length % 5).zero? && !inverted.key?("error"))
    expect.call("out-of-range positions clamp", client.request("textDocument/selectionRange", {
      textDocument: { uri: second_uri }, positions: [{ line: 99_999, character: 99_999 }, { line: -1, character: -1 }],
    }, id: 725).dig("result", 0, "range").is_a?(Hash) &&
                client.request("textDocument/rangeFormatting", {
                  textDocument: { uri: second_uri }, range: { start: { line: 5, character: 5 }, end: { line: 0, character: 0 } },
                  options: { tabSize: 2, insertSpaces: true },
                }, id: 726).dig("result").is_a?(Array))
    client.notify("textDocument/didChange", {
      textDocument: { uri: second_uri, version: 2 },
      contentChanges: [
        { range: { start: { line: 0, character: 5 }, end: { line: 0, character: 1 } }, "text" => "y" },
        { "text" => 42 },
        "not-an-object",
      ],
    })
    client.wait_diagnostics(second_uri)
    expect.call("malformed content changes leave document intact", client.request("workspace/textDocumentContent", { uri: second_uri }, id: 727).dig("result", "text") == sample)

    expect.call("shutdown ok", client.request("shutdown", nil, id: 730).key?("result"))
    client.notify("exit", nil)
    client.close
  ensure
    client&.close unless client.nil? || client.wait_thread.nil? || !client.wait_thread.alive?
  end
  # rubocop:enable Metrics/AbcSize, Metrics/MethodLength

  # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
  def run_encoding_case(recorder, options, entry, encoding)
    paths = ProtocolConformance.artifact_paths(options[:build_dir], entry.id)
    client = ProtocolConformance::LspClient.new(
      options[:bin], paths[:grammar], paths[:classification], options[:vocabulary], paths[:model],
      language: entry.id
    )
    expect = ->(name, condition, detail = nil) { recorder.expect(name, condition, detail: detail) }
    init = client.request("initialize", {
      processId: nil, rootUri: nil,
      capabilities: {
        general: { positionEncodings: [encoding] },
        experimental: { semalume: { lsp319: true } },
      },
    }, id: 1)
    caps = init.dig("result", "capabilities") || {}
    expect.call("positionEncoding negotiated #{encoding}", caps["positionEncoding"] == encoding)
    expect.call("lsp319 gate advertised when requested", caps.dig("experimental", "semalume", "lsp319", "semanticTokensLanguageMetadata") == true)
    client.notify("initialized", {})

    uri = "file:///encoding/#{encoding}/#{entry.id}"
    unicode = entry.unicode
    client.notify("textDocument/didOpen", {
      textDocument: { uri: uri, languageId: entry.id, version: 1, text: unicode }
    })
    expect.call("unicode CRLF document valid", client.wait_diagnostics(uri) == [])
    full = client.request("textDocument/semanticTokens/full", { textDocument: { uri: uri } }, id: 2)
    data = full.dig("result", "data") || []
    expect.call("semantic tokens full", data.length.positive? && (data.length % 5).zero?)
    text = ProtocolConformance::PositionedText.new(unicode)
    tokens = begin
      text.decode_semantic_tokens(data, encoding)
    rescue ProtocolConformance::ProtocolError => e
      expect.call("semantic token spans decode under #{encoding}", false, e.message)
      []
    end
    expect.call("semantic token spans decode under #{encoding}", tokens.length == data.length / 5)
    target_offset = entry.unicode_target_offset
    target_position = text.position(target_offset, encoding)
    hover = client.request("textDocument/hover", { textDocument: { uri: uri }, position: target_position }, id: 3)
    expect.call("hover resolves target after astral char under #{encoding}", hover.dig("result", "contents", "value").to_s.include?(entry.unicode_target))
    expect.call("astral target lies inside a semantic token under #{encoding}", tokens.any? { |token| token[:start] <= target_offset && target_offset < token[:end] })
    augmented = client.request("semalume/experimental/augmentedSemanticTokens", { textDocument: { uri: uri } }, id: 4)
    expect.call("lsp319 augmented semantic tokens under #{encoding}", (augmented.dig("result", "tokens") || []).any? { |token| token.key?("language") })

    # Replace the astral character through an encoding-dependent range
    # (4 UTF-8 / 2 UTF-16 / 1 UTF-32 units wide).
    astral_offset = entry.astral_offset
    client.notify("textDocument/didChange", {
      textDocument: { uri: uri, version: 2 },
      contentChanges: [{
        range: {
          start: text.position(astral_offset, encoding),
          end: text.position(astral_offset + "😀".bytesize, encoding),
        },
        text: "é",
      }],
    })
    expect.call("astral range edit applies under #{encoding}", client.wait_diagnostics(uri) == [] &&
                client.request("workspace/textDocumentContent", { uri: uri }, id: 5).dig("result", "text") == entry.unicode_astral_replaced)

    # Multi-line CRLF document: the matrix insert edit expressed in the
    # negotiated position units.
    sample_uri = "file:///encoding/#{encoding}/#{entry.id}/sample"
    client.notify("textDocument/didOpen", {
      textDocument: { uri: sample_uri, languageId: entry.id, version: 1, text: entry.sample }
    })
    expect.call("CRLF sample valid under #{encoding}", client.wait_diagnostics(sample_uri) == [])
    if entry.embedded_languages.any?
      sample_augmented = client.request("semalume/experimental/augmentedSemanticTokens", { textDocument: { uri: sample_uri } }, id: 6)
      entry.embedded_languages.each do |language|
        expect.call("augmented tokens carry embedded language #{language} under #{encoding}",
                    (sample_augmented.dig("result", "tokens") || []).any? { |token| token["language"] == language })
      end
    end
    sample_text = ProtocolConformance::PositionedText.new(entry.sample)
    insert_position = sample_text.position(entry.insert_at, encoding)
    client.notify("textDocument/didChange", {
      textDocument: { uri: sample_uri, version: 2 },
      contentChanges: [{ range: { start: insert_position, end: insert_position }, text: entry.insert_text }],
    })
    expect.call("CRLF incremental edit applies under #{encoding}", client.wait_diagnostics(sample_uri) == [] &&
                client.request("workspace/textDocumentContent", { uri: sample_uri }, id: 7).dig("result", "text") == entry.inserted_sample)
    expect.call("shutdown ok", client.request("shutdown", nil, id: 8).key?("result"))
    client.notify("exit", nil)
    client.close
  ensure
    client&.close unless client.nil? || client.wait_thread.nil? || !client.wait_thread.alive?
  end
  # rubocop:enable Metrics/AbcSize, Metrics/MethodLength

  # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
  def run_fuzz_case(recorder, options, entry, index)
    paths = ProtocolConformance.artifact_paths(options[:build_dir], entry.id)
    client = ProtocolConformance::LspClient.new(
      options[:bin], paths[:grammar], paths[:classification], options[:vocabulary], paths[:model],
      language: entry.id
    )
    expect = ->(name, condition, detail = nil) { recorder.expect(name, condition, detail: detail) }
    client.request("initialize", { processId: nil, rootUri: nil, capabilities: { general: { positionEncodings: ["utf-16"] } } }, id: 1)
    client.notify("initialized", {})

    documents = [entry.sample, entry.malformed, entry.unicode, "", "😀\r\n", "\u{FEFF}", "\u{2028}x\r\n", "\x00\r\n", "<", "{", "\\"]
    uris = documents.each_with_index.map do |document, position|
      uri = "file:///fuzz/#{entry.id}/#{position}"
      client.notify("textDocument/didOpen", {
        textDocument: { uri: uri, languageId: entry.id, version: 1, text: document }
      })
      client.wait_diagnostics(uri)
      uri
    end
    uris << "file:///fuzz/#{entry.id}/missing"

    # Transport-level parse errors: answered with -32700 and the connection survives.
    client.send_raw_frame("{not json")
    parse_error = client.read_message
    expect.call("invalid JSON frame answered with -32700", parse_error.dig("error", "code") == -32700 && parse_error["id"].nil?)
    client.send_raw_frame([0xFF, 0xFE].pack("C*"))
    utf8_error = client.read_message
    expect.call("invalid UTF-8 frame answered with -32700", utf8_error.dig("error", "code") == -32700 && utf8_error["id"].nil?)
    client.send_raw_text("Content-Type: application/vscode-jsonrpc; charset=utf-8\r\n\r\n")
    header_error = client.read_message
    expect.call("frame without Content-Length answered with -32700", header_error.dig("error", "code") == -32700 && header_error["id"].nil?)
    client.send_message([1, 2])
    array_reply = client.read_message
    expect.call("non-object message answered with -32600", array_reply.dig("error", "code") == -32600 && array_reply["id"].nil?)
    client.send_message({ "jsonrpc" => "2.0" })
    empty_reply = client.read_message
    expect.call("method-less message answered with -32600", empty_reply.dig("error", "code") == -32600 && empty_reply["id"].nil?)

    requests = ProtocolConformance::Fuzz.lsp_requests(
      seed: options[:seed] + Zlib.crc32(entry.id), rounds: options[:fuzz_rounds], uris: uris
    )
    violations = []
    requests.each do |id, method, params|
      client.send_request(method, params, id)
      reply = client.read_until { |message| message["id"] == id }
      violations << "#{method} ##{id}: malformed reply #{reply.inspect[0, 200]}" unless valid_reply?(reply, id, ProtocolConformance::Fuzz::ALLOWED_LSP_CODES)
      result = reply.is_a?(Hash) ? reply["result"] : nil
      data = result.is_a?(Hash) ? result["data"] : nil
      violations << "#{method} ##{id}: semantic token data length #{data.length}" if data.is_a?(Array) && !(data.length % 5).zero?
    end
    fuzz_ids = requests.map(&:first)
    duplicates = client.pending_replies.count { |message| fuzz_ids.include?(message["id"]) }
    expect.call("fuzz: every request answered exactly once", violations.empty? && duplicates.zero?, (violations + ["#{duplicates} duplicate replies"]).first)
    expect.call("fuzz: server remains responsive", !client.request("textDocument/hover", {
      textDocument: { uri: uris.first }, position: { line: 0, character: 0 },
    }, id: 900_000).key?("error"))
    client.request("shutdown", nil, id: 900_001)
    client.notify("exit", nil)
    client.close
  ensure
    client&.close unless client.nil? || client.wait_thread.nil? || !client.wait_thread.alive?
  end
  # rubocop:enable Metrics/AbcSize, Metrics/MethodLength

  def main
    options = ProtocolConformance.parse_options(ARGV, protocol: "lsp")
    if options[:closure]
      ProtocolConformance.print_closure(options[:matrix_path], options[:languages])
      exit 0
    end
    entries = ProtocolConformance::Matrix.load(options[:matrix_path], languages: options[:languages])
    ProtocolConformance.require_language_artifacts!(options[:build_dir], entries.map(&:id))
    ProtocolConformance.require_file!(options[:vocabulary], "vocabulary")
    unless File.executable?(options[:bin])
      raise ProtocolConformance::MissingArtifacts,
            "semalume-rs binary not found or not executable: #{options[:bin]} (build with `cargo build --release` or pass --bin)"
    end
    recorder = ProtocolConformance::Recorder.new
    recorder.record_case("baseline/json", language: "json", kind: "plain", category: "baseline") do
      run_baseline(recorder, options)
    end
    entries.each_with_index do |entry, index|
      recorder.record_case("matrix/#{entry.kind}:#{entry.id}", language: entry.id, kind: entry.kind, category: "matrix") do
        run_matrix_language(recorder, options, entry)
      end
      ProtocolConformance::ENCODINGS.each do |encoding|
        recorder.record_case("encoding/#{encoding}:#{entry.id}", language: entry.id, kind: entry.kind, category: "encoding:#{encoding}") do
          run_encoding_case(recorder, options, entry, encoding)
        end
      end
      recorder.record_case("fuzz/#{entry.id}", language: entry.id, kind: entry.kind, category: "fuzz") do
        run_fuzz_case(recorder, options, entry, index)
      end
    end
    ProtocolConformance.finalize(
      protocol: "lsp", label: "LSP conformance", tool: TOOL,
      extra: { "lsp_target" => "3.18", "lsp319_gated" => true },
      recorder: recorder, entries: entries, matrix_path: options[:matrix_path],
      coverage: COVERAGE, options: options
    )
  rescue ProtocolConformance::MissingArtifacts, ProtocolConformance::MatrixError, ProtocolConformance::ProtocolError => e
    warn "LSP conformance error: #{e.message}"
    exit 1
  end
end

LspConformance.main
