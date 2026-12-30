#!/usr/bin/env ruby
# frozen_string_literal: true

# Self-test for the shared protocol conformance helpers: the language matrix
# manifest, the embedded/delegate/literate source closure, position encoding
# math (UTF-8/UTF-16/UTF-32, astral characters, CRLF), semantic token
# decoding, deterministic fuzz generation and receipt recording. Needs no
# compiled artifacts or semalume-rs binary, so it runs in the fast CI job.

require "tmpdir"

require_relative "lib/protocol_conformance"

FAILURES = []

def test(name)
  yield
  puts "ok - #{name}"
rescue StandardError => error
  puts "FAIL - #{name}: #{error.class}: #{error.message}"
  FAILURES << name
end

def check(condition, message)
  raise message unless condition
end

def expect_error(error_class, fragment)
  yield
  raise "expected #{error_class} mentioning #{fragment.inspect}"
rescue error_class => error
  check(error.message.include?(fragment), "error message #{error.message.inspect} must mention #{fragment.inspect}")
end

MATRIX_PATH = File.join(ProtocolConformance::GRAMMARS_ROOT, "conformance/protocol-matrix.json")

test "matrix manifest covers every language kind" do
  entries = ProtocolConformance::Matrix.load(MATRIX_PATH)
  kinds = entries.map(&:kind).uniq.sort
  check(kinds == ProtocolConformance::MATRIX_KINDS.sort, "matrix kinds #{kinds.inspect} must cover #{ProtocolConformance::MATRIX_KINDS.inspect}")
  check(entries.map(&:id).uniq.length == entries.length, "language ids must be unique")
  embedded = entries.select { |entry| entry.kind == "embedded" }
  check(embedded.all? { |entry| !entry.embedded_languages.empty? }, "embedded languages must declare embedded_languages")
  check(entries.none? { |entry| entry.kind != "embedded" && !entry.embedded_languages.empty? }, "only embedded languages declare embedded_languages")
  entries.each do |entry|
    check(entry.sample.include?("\r\n") && entry.unicode.include?("\r\n"), "#{entry.id}: samples must use CRLF")
    check(entry.inserted_sample.include?(entry.insert_text), "#{entry.id}: inserted sample must contain the insert text")
    replaced = entry.unicode_astral_replaced
    check(replaced.include?("é") && replaced.count("😀") == entry.unicode.count("😀") - 1, "#{entry.id}: astral replacement must swap the first U+1F600 for U+00E9")
    check(replaced.bytesize == entry.unicode.bytesize - 2, "#{entry.id}: astral replacement must shrink by two bytes")
    target_line_start = (entry.unicode.b.rindex("\n", entry.unicode_target_offset - 1) || -1) + 1
    target_prefix = entry.unicode[target_line_start...entry.unicode_target_offset]
    check(target_prefix.each_char.any? { |character| character.ord > 0xFFFF }, "#{entry.id}: unicode target must follow an astral character on the same line")
  end
end

test "matrix language filter selects a subset" do
  entries = ProtocolConformance::Matrix.load(MATRIX_PATH, languages: %w[markdown html_mako])
  check(entries.map(&:id).sort == %w[html_mako markdown], "filtered matrix ids")
  expect_error(ProtocolConformance::MatrixError, "not in matrix") do
    ProtocolConformance::Matrix.load(MATRIX_PATH, languages: %w[nope])
  end
end

test "matrix validation fails closed" do
  data = JSON.parse(File.read(MATRIX_PATH))
  Dir.mktmpdir do |dir|
    path = File.join(dir, "matrix.json")
    write = lambda do |languages|
      File.write(path, JSON.generate(data.merge("languages" => languages)))
    end
    base = data["languages"].find { |item| item["id"] == "json" }

    duplicate = [base, base]
    write.call(duplicate)
    expect_error(ProtocolConformance::MatrixError, "duplicate language ids") { ProtocolConformance::Matrix.load(path) }

    write.call([base.merge("kind" => "mystery")])
    expect_error(ProtocolConformance::MatrixError, "must be one of") { ProtocolConformance::Matrix.load(path) }

    write.call([base.merge("embedded_languages" => ["x"])])
    expect_error(ProtocolConformance::MatrixError, "must not declare embedded_languages") { ProtocolConformance::Matrix.load(path) }

    write.call([base.merge("unicode_target" => "😀")])
    expect_error(ProtocolConformance::MatrixError, "unicode_target must follow an astral character") { ProtocolConformance::Matrix.load(path) }

    write.call([base.merge("insert" => { "before" => "missing-anchor", "text" => "x" })])
    expect_error(ProtocolConformance::MatrixError, "insert.before anchor does not occur") { ProtocolConformance::Matrix.load(path) }

    write.call([base.merge("unicode" => "no astral character\r\n")])
    expect_error(ProtocolConformance::MatrixError, "must contain an astral character") { ProtocolConformance::Matrix.load(path) }

    write.call([base.merge("id" => "ghost_language")])
    expect_error(ProtocolConformance::MatrixError, "language directory not found") { ProtocolConformance::Matrix.load(path) }

    write.call([base, data["languages"].find { |item| item["id"] == "markdown" }])
    expect_error(ProtocolConformance::MatrixError, "has no delegate language") { ProtocolConformance::Matrix.load(path) }
  end
end

test "matrix source closure includes delegate and literate dependencies" do
  entries = ProtocolConformance::Matrix.load(MATRIX_PATH)
  closure = LanguageClosure.source_closure(ProtocolConformance::GRAMMARS_ROOT, entries.map(&:id))
  check(closure.sort == closure, "closure must be sorted")
  %w[json markdown html php jinja html_mako css_php html_handlebars literate_agda literate_cryptol].each do |id|
    check(closure.include?(id), "closure must include matrix language #{id}")
  end
  # Delegate and literate compositions must bring their sub-language grammars.
  %w[mako html_pygments php_pygments css_pygments handlebars_pygments].each do |id|
    check(closure.include?(id), "closure must include delegate dependency #{id}")
  end
  %w[agda tex_pygments cryptol].each do |id|
    check(closure.include?(id), "closure must include literate dependency #{id}")
  end
  closure.each do |id|
    check(File.file?(File.join(ProtocolConformance::GRAMMARS_ROOT, "languages", id, "#{id}.smls")), "closure language #{id} must have a semantics source")
  end
end

test "conformance tools print the same matrix closure" do
  tools = %w[lsp_conformance.rb smp_conformance.rb].map do |tool|
    output, status = Open3.capture2("ruby", File.join(ProtocolConformance::GRAMMARS_ROOT, "tools", tool), "--closure")
    check(status.success?, "#{tool} --closure must succeed")
    output.split("\n")
  end
  check(tools[0] == tools[1], "both harnesses must print the same closure")
  check(tools[0].include?("tex_pygments"), "closure output must include literate dependencies")
end

test "position encodings mirror the engine line index" do
  text = ProtocolConformance::PositionedText.new("a😀b\n")
  # 'a' at byte 0, emoji at 1..5, 'b' at 5 (see src/position.rs unit tests).
  check(text.position(5, "utf-8") == { "line" => 0, "character" => 5 }, "utf-8 counts bytes")
  check(text.position(5, "utf-16") == { "line" => 0, "character" => 3 }, "utf-16 counts surrogate pairs as 2")
  check(text.position(5, "utf-32") == { "line" => 0, "character" => 2 }, "utf-32 counts code points")
  check(text.offset(0, 5, "utf-8") == 5, "utf-8 offset")
  check(text.offset(0, 3, "utf-16") == 5, "utf-16 offset")
  check(text.offset(0, 2, "utf-32") == 5, "utf-32 offset")
  check(text.offset(0, 2, "utf-16") == 1, "position inside a surrogate pair clamps to its start")
  check(text.offset(0, 2, "utf-8") == 1, "position inside a multi-byte character clamps to its start")
  check(text.offset(1, 0, "utf-16") == 7, "start of the second line")
  check(text.offset(1, 99, "utf-16") == 7, "character beyond the line clamps to the line end")
  check(text.offset(99, 0, "utf-16") == 7, "line beyond the document clamps to the document end")
  check(text.offset(-1, 0, "utf-16") == 7, "negative line clamps to the document end")
  check(text.position(99, "utf-16") == { "line" => 1, "character" => 0 }, "offset beyond the document clamps")
  check(text.position(3, "utf-32") == { "line" => 0, "character" => 1 }, "offset inside the emoji clamps to its start")
end

test "CRLF keeps the carriage return on the previous line" do
  text = ProtocolConformance::PositionedText.new("x\r\ny\r\n")
  check(text.line_count == 3, "CRLF text has three lines (the last one empty)")
  check(text.position(1, "utf-32") == { "line" => 0, "character" => 1 }, "carriage return counts as a character on line 0")
  check(text.position(3, "utf-32") == { "line" => 1, "character" => 0 }, "the byte after CRLF starts line 1")
  check(text.offset(0, 99, "utf-8") == 3, "line 0 spans up to the next line start")
  check(text.offset(2, 0, "utf-8") == 6, "the last (empty) line starts at end of document")
end

test "semantic token data decodes to in-bounds spans" do
  text = ProtocolConformance::PositionedText.new("{\"😀\": \"é\"}\r\n")
  emoji_offset = 2
  # Line 0, character 2 (after `{"`), length 2 UTF-16 units: the emoji.
  tokens = text.decode_semantic_tokens([0, 2, 2, 0, 0], "utf-16")
  check(tokens.length == 1, "one token decoded")
  check(tokens[0][:start] == emoji_offset && tokens[0][:end] == emoji_offset + 4, "utf-16 span resolves to the emoji bytes")
  utf32 = text.decode_semantic_tokens([0, 2, 1, 0, 0], "utf-32")
  check(utf32[0][:start] == emoji_offset && utf32[0][:end] == emoji_offset + 4, "utf-32 span resolves to the emoji bytes")
  utf8 = text.decode_semantic_tokens([0, 2, 4, 0, 0], "utf-8")
  check(utf8[0][:start] == emoji_offset && utf8[0][:end] == emoji_offset + 4, "utf-8 span resolves to the emoji bytes")
  lines = ProtocolConformance::PositionedText.new("ab\r\ncd")
  second_line = lines.decode_semantic_tokens([0, 0, 1, 0, 0, 1, 0, 1, 0, 0], "utf-16")
  check(second_line[1][:start] == 4 && second_line[1][:end] == 5, "delta line 1 resolves to the second line of CRLF text")
  expect_error(ProtocolConformance::ProtocolError, "not a multiple of 5") { text.decode_semantic_tokens([0, 0, 1], "utf-16") }
  expect_error(ProtocolConformance::ProtocolError, "semantic token span") do
    ProtocolConformance::PositionedText.new("ab").decode_semantic_tokens([0, 99, 1, 0, 0], "utf-16")
  end
  expect_error(ProtocolConformance::ProtocolError, "not an integer") { text.decode_semantic_tokens([0, "x", 1, 0, 0], "utf-16") }
end

test "fuzz generators are deterministic and varied" do
  uris = ["file:///a", "file:///missing"]
  first = ProtocolConformance::Fuzz.lsp_requests(seed: 7, rounds: 200, uris: uris)
  second = ProtocolConformance::Fuzz.lsp_requests(seed: 7, rounds: 200, uris: uris)
  other = ProtocolConformance::Fuzz.lsp_requests(seed: 8, rounds: 200, uris: uris)
  check(first == second, "same seed must produce the same requests")
  check(first != other, "different seeds must produce different requests")
  check(first.map { |id, _, _| id }.uniq.length == first.length, "request ids must be unique")
  check(first.map { |_, method, _| method }.uniq.length > 10, "fuzz must exercise many methods")
  check(first.map { |_, _, params| params }.uniq.length > 20, "fuzz must exercise varied malformed params")
  smp = ProtocolConformance::Fuzz.smp_requests(seed: 9, rounds: 200, uris: uris)
  check(smp == ProtocolConformance::Fuzz.smp_requests(seed: 9, rounds: 200, uris: uris), "smp fuzz is deterministic")
  check(smp.all? { |_, method, _| method.start_with?("smp/") }, "smp fuzz uses smp methods")
end

test "recorder groups cases and truncates failure detail" do
  recorder = ProtocolConformance::Recorder.new
  recorder.record_case("baseline/json", language: "json", kind: "plain", category: "baseline") do
    recorder.expect("ok", true)
    recorder.expect("bad", false, detail: "x" * 1000)
  end
  recorder.record_case("matrix/embedded:markdown", language: "markdown", kind: "embedded", category: "matrix") do
    recorder.expect("nested ok", 1 == 1)
  end
  check(recorder.results.length == 3, "three checks recorded")
  check(recorder.results[0] == { "name" => "ok", "passed" => true, "language" => "json", "kind" => "plain" }, "checks carry their case context")
  check(recorder.results[1]["detail"].length == 500, "failure detail is truncated")
  check(recorder.cases[0]["checks"] == 2 && recorder.cases[0]["passed"] == 1 && recorder.cases[0]["failures"] == ["bad"], "case summary")
  check(recorder.failures.length == 1 && recorder.passed_count == 2, "failure accounting")
  check(recorder.results[2]["language"] == "markdown" && recorder.results[2]["kind"] == "embedded", "context resets between cases")
end

test "receipts list languages, cases and coverage and detect drift" do
  entries = ProtocolConformance::Matrix.load(MATRIX_PATH, languages: %w[json markdown])
  recorder = ProtocolConformance::Recorder.new
  recorder.record_case("baseline/json", language: "json", kind: "plain", category: "baseline") do
    recorder.expect("baseline ok", true)
  end
  entries.each do |entry|
    recorder.record_case("matrix/#{entry.id}", language: entry.id, kind: entry.kind, category: "matrix") do
      recorder.expect("#{entry.id} ok", true)
    end
  end
  receipt = ProtocolConformance.build_receipt(
    protocol: "lsp", tool: "grammars/tools/lsp_conformance.rb",
    extra: { "lsp_target" => "3.18", "lsp319_gated" => true },
    recorder: recorder, entries: entries, matrix_path: MATRIX_PATH, coverage: %w[utf-8 crlf]
  )
  check(receipt["kind"] == "semalume.lsp-conformance-receipt", "receipt kind")
  check(receipt["checks"] == 3 && receipt["passed"] == 3 && receipt["failures"] == [], "receipt totals")
  check(receipt["baseline"] == { "language" => "json", "checks" => 1, "passed" => 1 }, "baseline totals")
  check(receipt["matrix"]["languages"] == 2 && receipt["matrix"]["checks"] == 2, "matrix totals")
  check(receipt["matrix"]["kinds"] == { "embedded" => 1, "plain" => 1 }, "matrix kinds")
  check(receipt["languages"].map { |item| item["id"] } == %w[json markdown], "receipt languages")
  check(receipt["languages"][0]["cases"] == %w[baseline matrix], "json runs the baseline and the matrix")
  check(receipt["coverage"] == %w[utf-8 crlf], "receipt coverage")
  check(receipt["cases"].length == 3, "receipt cases")
  Dir.mktmpdir do |dir|
    path = File.join(dir, "receipt.json")
    File.write(path, JSON.generate(receipt))
    check(ProtocolConformance.check_receipt(receipt, path).nil?, "identical receipt must pass --check")
    stale = JSON.parse(File.read(path))
    stale["results"][1]["passed"] = false
    File.write(path, JSON.generate(stale))
    mismatch = ProtocolConformance.check_receipt(receipt, path)
    check(!mismatch.nil? && mismatch.include?("results"), "drifted receipt must fail --check: #{mismatch.inspect}")
    missing = ProtocolConformance.check_receipt(receipt, File.join(dir, "missing.json"))
    check(!missing.nil? && missing.include?("not found"), "missing receipt must fail --check")
  end
end

test "options default to the workspace layout and accept overrides" do
  defaults = ProtocolConformance.parse_options([], protocol: "lsp")
  check(defaults[:receipt].end_with?("receipts/lsp-conformance.json"), "default lsp receipt")
  check(defaults[:report].end_with?("receipts/lsp-conformance.txt"), "default lsp report")
  check(defaults[:bin].end_with?("semalume-rs/target/release/semalume-rs"), "default binary")
  check(defaults[:build_dir].end_with?("build/artifacts"), "default build dir")
  check(defaults[:matrix_path].end_with?("conformance/protocol-matrix.json"), "default matrix")
  check(defaults[:vocabulary].end_with?("vocabulary/semalume-vocabulary.json"), "default vocabulary")
  check(defaults[:check] == false && defaults[:closure] == false, "default flags")
  smp = ProtocolConformance.parse_options(["--languages", "markdown, html_mako", "--check", "--fuzz-rounds", "5"], protocol: "smp")
  check(smp[:languages] == %w[markdown html_mako], "language filter")
  check(smp[:check] == true && smp[:fuzz_rounds] == 5, "flag overrides")
  check(smp[:receipt].end_with?("receipts/smp-conformance.json"), "default smp receipt")
  paths = ProtocolConformance.artifact_paths("/artifacts", "json")
  check(paths == {
    grammar: "/artifacts/languages/json/json.parg.json",
    classification: "/artifacts/languages/json/json.smls.json",
    model: "/artifacts/formatting/json.smlf.json"
  }, "artifact paths")
end

if FAILURES.empty?
  puts "protocol conformance self-test: all passed"
else
  warn "protocol conformance self-test failures: #{FAILURES.join(', ')}"
  exit 1
end
