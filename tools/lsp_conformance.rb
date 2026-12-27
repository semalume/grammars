#!/usr/bin/env ruby
# frozen_string_literal: true

# LSP 3.18 conformance suite for the shared Semalume language-service adapter:
# initialize/capabilities, incremental document sync, push+pull diagnostics,
# semantic tokens full/delta/range, navigation, completion/resolve, symbols,
# folding/selection/inlay hints, code actions/links/lenses, formatting
# (document/range/ranges/on-type), cancellation, invalid requests, LSP 3.19
# capability gating, and UTF-8/16/32 position negotiation.

require "json"
require "open3"

module LspConformance
  class Client
    attr_reader :notifications

    def initialize(bin, grammar, classification, vocabulary, model)
      @stdin, @stdout, @stderr, @wait = Open3.popen3(
        bin, "lsp", "--grammar", grammar, "--classification", classification,
        "--vocabulary", vocabulary, "--model", model
      )
      @notifications = []
      @next_id = 0
    end

    def send_message(message)
      body = JSON.generate(message)
      @stdin.write("Content-Length: #{body.bytesize}\r\n\r\n#{body}")
      @stdin.flush
    end

    def read_message
      length = nil
      while (line = @stdout.gets)
        stripped = line.chomp
        break if stripped.empty?

        length = stripped.split(":", 2)[1].to_i if stripped.start_with?("Content-Length:")
      end
      return nil if length.nil?

      JSON.parse(@stdout.read(length))
    end

    def notify(method, params)
      send_message({ jsonrpc: "2.0", method: method, params: params })
    end

    def request(method, params, id: nil)
      @next_id += 1 if id.nil?
      id ||= @next_id
      send_message({ jsonrpc: "2.0", id: id, method: method, params: params })
      read_until { |message| message["id"] == id }
    end

    def read_until
      loop do
        message = read_message
        raise "server closed the connection" if message.nil?

        if message.key?("id")
          return message if yield(message)

          next
        end
        @notifications << message
        return message if yield(message)
      end
    end

    def wait_notification(method)
      loop do
        existing = @notifications.find { |message| message["method"] == method }
        if existing
          @notifications.delete(existing)
          return existing
        end
        message = read_message
        raise "server closed the connection" if message.nil?

        if message.key?("id")
          next
        end
        @notifications << message
        if message["method"] == method
          @notifications.delete(message)
          return message
        end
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
    grammar = File.join(root, "build/artifacts/languages/json/json.parg.json")
    classification = File.join(root, "build/artifacts/languages/json/json.smls.json")
    vocabulary = File.join(root, "grammars/vocabulary/semalume-vocabulary.json")
    model = File.join(root, "build/artifacts/formatting/json.smlf.json")
    receipt_path = File.join(root, "grammars/receipts/lsp-conformance.json")
    report_path = File.join(root, "grammars/receipts/lsp-conformance.txt")

    results = []
    expect = lambda do |name, condition|
      results << { "name" => name, "passed" => condition ? true : false }
    end

    client = Client.new(bin, grammar, classification, vocabulary, model)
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
    client2 = Client.new(bin, grammar, classification, vocabulary, model)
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
    client3 = Client.new(bin, grammar, classification, vocabulary, model)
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

    failures = results.reject { |result| result["passed"] }
    receipt = {
      "kind" => "semalume.lsp-conformance-receipt",
      "schema_version" => "1.0.0",
      "tool" => "grammars/tools/lsp_conformance.rb",
      "lsp_target" => "3.18",
      "lsp319_gated" => true,
      "checks" => results.length,
      "passed" => results.length - failures.length,
      "failures" => failures.map { |failure| failure["name"] },
      "results" => results,
    }
    File.write(receipt_path, JSON.pretty_generate(receipt) + "\n")
    if failures.empty?
      File.write(report_path, "LSP conformance: #{results.length} checks passed\n")
      puts "LSP conformance: #{results.length} checks passed"
      exit 0
    else
      File.write(report_path, "LSP conformance failures: #{failures.map { |f| f['name'] }.join(', ')}\n")
      warn "LSP conformance failures: #{failures.map { |f| f['name'] }.join(', ')}"
      exit 1
    end
  end
end

LspConformance.main
