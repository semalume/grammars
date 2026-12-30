# frozen_string_literal: true

# Shared protocol conformance helpers for the LSP and SMP harnesses:
# stdio JSON-RPC clients (Content-Length and NDJSON transports), position
# encoding math (UTF-8/UTF-16/UTF-32, astral characters, CRLF), semantic token
# decoding, the language matrix manifest, deterministic fuzz generators and
# machine-readable receipt/case recording.

require "json"
require "open3"
require "optparse"
require "timeout"

require_relative "language_closure"

module ProtocolConformance
  GRAMMARS_ROOT = File.expand_path("../..", __dir__)
  WORKSPACE_ROOT = File.expand_path("../../..", __dir__)

  MATRIX_KINDS = %w[plain embedded delegate literate].freeze
  ENCODINGS = %w[utf-8 utf-16 utf-32].freeze

  ERROR_PARSE = -32700
  ERROR_INVALID_REQUEST = -32600
  ERROR_METHOD_NOT_FOUND = -32601
  ERROR_INVALID_PARAMS = -32602
  ERROR_INTERNAL = -32000
  ERROR_UNKNOWN_DOCUMENT = -32001
  ERROR_VERSION = -32002
  ERROR_CANCELLED = -32800

  class ProtocolError < StandardError; end
  class MatrixError < StandardError; end
  class MissingArtifacts < StandardError; end

  # Byte offsets <-> (line, character) under a negotiated position encoding,
  # mirroring the engine's LineIndex: lines split on `\n`, `\r` stays in the
  # previous line's text, positions inside a multi-unit character clamp to its
  # start, and out-of-range lines clamp to end of document.
  class PositionedText
    attr_reader :text

    def initialize(text)
      @text = text
      @bytes = text.b
      @line_starts = [0]
      @bytes.each_byte.with_index { |byte, index| @line_starts << index + 1 if byte == 10 }
    end

    def line_count
      @line_starts.length
    end

    def bytesize
      @bytes.bytesize
    end

    def units(string, encoding)
      case encoding
      when "utf-8" then string.bytesize
      when "utf-16" then string.encode("UTF-16LE").bytesize / 2
      when "utf-32" then string.length
      else
        raise ArgumentError, "unknown encoding: #{encoding.inspect}"
      end
    end

    def position(byte_offset, encoding)
      offset = clamp_boundary(byte_offset.clamp(0, @bytes.bytesize))
      line = line_of(offset)
      start = @line_starts[line]
      slice = @bytes.byteslice(start, offset - start).to_s.force_encoding("UTF-8")
      { "line" => line, "character" => units(slice, encoding) }
    end

    def line_of(offset)
      index = @line_starts.bsearch_index { |start| start > offset }
      index ? index - 1 : @line_starts.length - 1
    end

    def offset(line, character, encoding)
      return @bytes.bytesize if line.nil? || line.negative? || line >= @line_starts.length

      start = @line_starts[line]
      stop = @line_starts[line + 1] || @bytes.bytesize
      slice = @bytes.byteslice(start, stop - start).to_s.force_encoding("UTF-8")
      target = [character, 0].max
      cursor = start
      used = 0
      slice.each_char do |character_char|
        break if used >= target

        width = units(character_char, encoding)
        break if used + width > target

        cursor += character_char.bytesize
        used += width
      end
      cursor.clamp(start, stop)
    end

    # True when `offset` does not fall inside a UTF-8 multi-byte sequence.
    def char_boundary?(offset)
      return true if offset <= 0 || offset >= @bytes.bytesize

      (@bytes.getbyte(offset) & 0xC0) != 0x80
    end

    def clamp_boundary(offset)
      cursor = offset
      cursor -= 1 while cursor.positive? && !char_boundary?(cursor)
      cursor
    end

    # Decodes LSP/SMP semantic token data (5-tuples) into explicit spans and
    # returns the decoded tokens; raises when a span is out of bounds.
    def decode_semantic_tokens(data, encoding)
      raise ProtocolError, "semantic token data must be an array" unless data.is_a?(Array)
      raise ProtocolError, "semantic token data length #{data.length} is not a multiple of 5" unless (data.length % 5).zero?

      tokens = []
      data.each_slice(5) do |delta_line, delta_start, length, token_type, modifiers|
        [delta_line, delta_start, length, token_type, modifiers].each do |value|
          raise ProtocolError, "semantic token field #{value.inspect} is not an integer" unless value.is_a?(Integer) && value >= 0
        end
        line = (tokens.empty? ? 0 : tokens.last[:line]) + delta_line
        character = delta_line.zero? && !tokens.empty? ? tokens.last[:character] + delta_start : delta_start
        start = offset(line, character, encoding)
        finish = offset(line, character + length, encoding)
        raise ProtocolError, "semantic token span #{line}:#{character}+#{length} is out of document bounds" if finish < start || finish > bytesize
        raise ProtocolError, "semantic token span does not land on token text" if length.positive? && finish == start

        tokens << {
          line: line, character: character, length: length,
          token_type: token_type, modifiers: modifiers,
          start: start, end: finish
        }
      end
      tokens
    end
  end

  # LSP stdio client: Content-Length framing with pipelining support.
  class LspClient
    attr_reader :notifications, :pending_replies, :wait_thread

    def initialize(bin, grammar, classification, vocabulary, model, language: nil, timeout: 30)
      args = [bin, "lsp", "--grammar", grammar, "--classification", classification]
      args += ["--language", language] if language
      args += ["--vocabulary", vocabulary] if vocabulary
      args += ["--model", model] if model
      @stdin, @stdout, @stderr, @wait = Open3.popen3(*args)
      @notifications = []
      @pending_replies = []
      @next_id = 0
      @timeout = timeout
    end

    def send_raw_frame(body)
      body = body.b
      @stdin.write("Content-Length: #{body.bytesize}\r\n\r\n#{body}")
      @stdin.flush
    end

    def send_raw_text(text)
      @stdin.write(text.b)
      @stdin.flush
    end

    def send_message(message)
      send_raw_frame(JSON.generate(message))
    end

    def read_message
      length = nil
      loop do
        line = Timeout.timeout(@timeout) { @stdout.gets }
        raise ProtocolError, "server closed the connection" if line.nil?

        stripped = line.chomp
        break if stripped.empty?

        length = stripped.split(":", 2)[1].to_i if stripped.start_with?("Content-Length:")
      end
      raise ProtocolError, "server message is missing Content-Length" if length.nil?

      body = Timeout.timeout(@timeout) { @stdout.read(length) }
      raise ProtocolError, "server closed the connection mid-message" if body.nil? || body.bytesize < length

      JSON.parse(body)
    rescue JSON::ParserError => e
      raise ProtocolError, "invalid JSON from server: #{e.message}"
    end

    def notify(method, params)
      send_message({ jsonrpc: "2.0", method: method, params: params })
    end

    def send_request(method, params, id)
      @next_id = id if id.is_a?(Integer) && id > @next_id
      send_message({ jsonrpc: "2.0", id: id, method: method, params: params })
      id
    end

    def request(method, params, id: nil)
      if id.nil?
        @next_id += 1
        id = @next_id
      end
      send_request(method, params, id)
      read_until { |message| message["id"] == id }
    end

    def read_until
      loop do
        index = @pending_replies.index { |message| yield(message) }
        return @pending_replies.delete_at(index) if index

        message = read_message
        if message.key?("id") && !message.key?("method")
          return message if yield(message)

          @pending_replies << message
          next
        end
        @notifications << message
        return message if yield(message)
      end
    end

    def wait_notification(method)
      loop do
        existing = @notifications.find { |message| message["method"] == method }
        return @notifications.delete(existing) if existing

        message = read_message
        if message.key?("id") && !message.key?("method")
          @pending_replies << message
          next
        end
        @notifications << message
        if message["method"] == method
          @notifications.delete(message)
          return message
        end
      end
    end

    def wait_diagnostics(uri)
      loop do
        index = @notifications.index do |message|
          message["method"] == "textDocument/publishDiagnostics" && message.dig("params", "uri") == uri
        end
        if index
          message = @notifications.delete_at(index)
          return message.dig("params", "diagnostics") || []
        end
        message = read_message
        if message.key?("id") && !message.key?("method")
          @pending_replies << message
          next
        end
        @notifications << message
      end
    end

    def shutdown_and_close
      begin
        request("shutdown", nil)
        notify("exit", nil)
      rescue ProtocolError
        nil
      end
      close
    end

    def close
      @stdin.close unless @stdin.closed?
      @stdout.close unless @stdout.closed?
      @wait.value
    end
  end

  # SMP stdio client: newline-delimited JSON-RPC with pipelining support.
  class SmpClient
    attr_reader :notifications, :pending_replies, :wait_thread

    def initialize(bin, args, timeout: 30)
      @stdin, @stdout, @stderr, @wait = Open3.popen3(bin, "smp", *args)
      @notifications = []
      @pending_replies = []
      @next_id = 0
      @timeout = timeout
    end

    def send_raw_line(bytes)
      raw = bytes.b
      @stdin.write(raw)
      @stdin.write("\n")
      @stdin.flush
    end

    def send_message(message)
      @stdin.puts(JSON.generate(message))
      @stdin.flush
    end

    def read_line
      line = Timeout.timeout(@timeout) { @stdout.gets }
      raise ProtocolError, "server closed the connection" if line.nil?

      JSON.parse(line)
    rescue JSON::ParserError => e
      raise ProtocolError, "invalid JSON from server: #{e.message}"
    end

    def send_request(method, params, id)
      @next_id = id if id.is_a?(Integer) && id > @next_id
      send_message({ "jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params })
      id
    end

    def request(method, params, id: nil)
      if id.nil?
        @next_id += 1
        id = @next_id
      end
      send_request(method, params, id)
      read_until { |message| message["id"] == id }
    end

    def read_until
      loop do
        index = @pending_replies.index { |message| yield(message) }
        return @pending_replies.delete_at(index) if index

        message = read_line
        if message.key?("id") && !message.key?("method")
          return message if yield(message)

          @pending_replies << message
          next
        end
        @notifications << message
        return message if yield(message)
      end
    end

    def wait_notification(predicate)
      loop do
        index = @notifications.index { |message| predicate.call(message) }
        return @notifications.delete_at(index) if index

        message = read_line
        if message.key?("id") && !message.key?("method")
          @pending_replies << message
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

  # One language matrix entry from conformance/protocol-matrix.json.
  Entry = Struct.new(
    :id, :kind, :title, :embedded_languages, :sample, :malformed, :unicode,
    :unicode_target, :insert_before, :insert_text, :roles, :expect_recovery_diagnostics,
    keyword_init: true
  ) do
    def insert_at
      sample.b.index(insert_before.b) ||
        raise(MatrixError, "insert anchor #{insert_before.inspect} not found in sample for #{id}")
    end

    def inserted_sample
      insert_into(sample)
    end

    # Applies the matrix insert edit to an arbitrary document.
    def insert_into(document)
      bytes = document.b
      position = bytes.index(insert_before.b) ||
        raise(MatrixError, "insert anchor #{insert_before.inspect} not found in document for #{id}")
      (bytes[0, position] + insert_text.b + bytes[position..]).force_encoding("UTF-8")
    end

    # Byte offset of the first astral (non-BMP) character in the unicode sample.
    def astral_offset
      offset = unicode.b.index("😀".b)
      raise MatrixError, "unicode sample for #{id} must contain U+1F600" if offset.nil?

      offset
    end

    # The unicode sample with its astral character replaced by `é`: a valid
    # incremental edit whose range width depends on the position encoding.
    def unicode_astral_replaced
      offset = astral_offset
      (unicode.b[0, offset] + "é".b + unicode.b[(offset + 4)..]).force_encoding("UTF-8")
    end

    def unicode_target_offset
      unicode.b.index(unicode_target.b) ||
        raise(MatrixError, "unicode_target #{unicode_target.inspect} not found in unicode sample for #{id}")
    end
  end

  module Matrix
    module_function

    def load(path, languages: nil)
      raise MatrixError, "matrix manifest not found: #{path}" unless File.file?(path)

      data = JSON.parse(File.read(path))
      raise MatrixError, "matrix kind must be semalume.protocol-matrix" unless data["kind"] == "semalume.protocol-matrix"
      raise MatrixError, "matrix schema_version must be 1.0.0" unless data["schema_version"] == "1.0.0"
      raw = data["languages"]
      raise MatrixError, "matrix languages must be a non-empty array" unless raw.is_a?(Array) && !raw.empty?

      entries = raw.map { |item| build_entry(item) }
      dupes = entries.map(&:id).tally.select { |_, count| count > 1 }.keys
      raise MatrixError, "matrix has duplicate language ids: #{dupes.join(', ')}" unless dupes.empty?

      if languages
        selected = entries.select { |entry| languages.include?(entry.id) }
        missing = languages - selected.map(&:id)
        raise MatrixError, "requested languages not in matrix: #{missing.join(', ')}" unless missing.empty?

        entries = selected
      else
        MATRIX_KINDS.each do |kind|
          raise MatrixError, "matrix has no #{kind} language" unless entries.any? { |entry| entry.kind == kind }
        end
      end
      entries
    rescue JSON::ParserError => e
      raise MatrixError, "matrix manifest is not valid JSON: #{e.message}"
    end

    def build_entry(item)
      raise MatrixError, "matrix entry must be an object" unless item.is_a?(Hash)

      id = item["id"]
      raise MatrixError, "matrix entry id must be a non-empty string" unless id.is_a?(String) && !id.empty?

      kind = item["kind"]
      raise MatrixError, "#{id}: kind #{kind.inspect} must be one of #{MATRIX_KINDS.join(', ')}" unless MATRIX_KINDS.include?(kind)

      %w[sample malformed unicode unicode_target insert].each do |key|
        raise MatrixError, "#{id}: missing #{key}" if item[key].nil?
      end
      %w[sample malformed unicode unicode_target].each do |key|
        raise MatrixError, "#{id}: #{key} must be a non-empty string" unless item[key].is_a?(String) && !item[key].empty?
      end
      insert = item["insert"]
      raise MatrixError, "#{id}: insert.before and insert.text must be non-empty strings" unless insert.is_a?(Hash) && insert["before"].is_a?(String) && !insert["before"].empty? && insert["text"].is_a?(String) && !insert["text"].empty?

      sample = item["sample"]
      unicode = item["unicode"]
      raise MatrixError, "#{id}: sample must contain CRLF line endings" unless sample.include?("\r\n")
      raise MatrixError, "#{id}: unicode sample must contain CRLF line endings" unless unicode.include?("\r\n")
      raise MatrixError, "#{id}: unicode sample must contain an astral character" unless unicode.each_char.any? { |character| character.ord > 0xFFFF }
      raise MatrixError, "#{id}: unicode sample must contain U+1F600 (the astral edit target)" unless unicode.include?("😀")

      target = item["unicode_target"]
      target_offset = unicode.b.index(target.b)
      raise MatrixError, "#{id}: unicode_target #{target.inspect} does not occur in the unicode sample" if target_offset.nil?

      target_line_start = (unicode.b.rindex("\n", target_offset) || -1) + 1
      prefix = unicode.b[target_line_start...target_offset].force_encoding("UTF-8")
      raise MatrixError, "#{id}: unicode_target must follow an astral character on the same line" unless prefix.each_char.any? { |character| character.ord > 0xFFFF }

      raise MatrixError, "#{id}: insert.before anchor does not occur in sample" unless sample.b.include?(insert["before"].b)

      roles = item["roles"] || []
      raise MatrixError, "#{id}: roles must be a non-empty string array" unless roles.is_a?(Array) && !roles.empty? && roles.all? { |role| role.is_a?(String) && !role.empty? }

      embedded = item["embedded_languages"] || []
      raise MatrixError, "#{id}: embedded_languages must be a string array" unless embedded.is_a?(Array) && embedded.all? { |value| value.is_a?(String) && !value.empty? }
      raise MatrixError, "#{id}: #{kind} language must not declare embedded_languages" if kind != "embedded" && !embedded.empty?
      raise MatrixError, "#{id}: embedded language must declare embedded_languages" if kind == "embedded" && embedded.empty?

      language_dir = File.join(GRAMMARS_ROOT, "languages", id)
      raise MatrixError, "#{id}: language directory not found: #{language_dir}" unless File.file?(File.join(language_dir, "#{id}.smls"))

      Entry.new(
        id: id,
        kind: kind,
        title: item["title"] || id,
        embedded_languages: embedded,
        sample: sample,
        malformed: item["malformed"],
        unicode: unicode,
        unicode_target: target,
        insert_before: insert["before"],
        insert_text: insert["text"],
        roles: roles,
        expect_recovery_diagnostics: item["expect_recovery_diagnostics"] == true
      )
    end
  end

  # Accumulates checks with per-case grouping for receipts.
  class Recorder
    attr_reader :results, :cases

    def initialize
      @results = []
      @cases = []
      @context = {}
    end

    def record_case(name, language: nil, kind: nil, category: nil)
      start = @results.length
      @context = { "language" => language, "kind" => kind }.compact
      yield
      slice = @results[start..]
      @cases << {
        "name" => name,
        "category" => category,
        "language" => language,
        "kind" => kind,
        "checks" => slice.length,
        "passed" => slice.count { |result| result["passed"] },
        "failures" => slice.reject { |result| result["passed"] }.map { |result| result["name"] }
      }.compact
    ensure
      @context = {}
    end

    def expect(name, condition, detail: nil)
      passed = condition ? true : false
      entry = { "name" => name, "passed" => passed }.merge(@context)
      entry["detail"] = detail.to_s[0, 500] unless passed || detail.nil?
      @results << entry
      passed
    end

    def failures
      @results.reject { |result| result["passed"] }
    end

    def passed_count
      @results.length - failures.length
    end
  end

  module_function

  def now_iso8601
    Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ")
  end

  def parse_options(argv, protocol:)
    options = {
      bin: File.join(WORKSPACE_ROOT, "semalume-rs/target/release/semalume-rs"),
      build_dir: File.join(WORKSPACE_ROOT, "build/artifacts"),
      vocabulary: File.join(GRAMMARS_ROOT, "vocabulary/semalume-vocabulary.json"),
      matrix_path: File.join(GRAMMARS_ROOT, "conformance/protocol-matrix.json"),
      languages: nil,
      receipt: File.join(GRAMMARS_ROOT, "receipts/#{protocol}-conformance.json"),
      report: File.join(GRAMMARS_ROOT, "receipts/#{protocol}-conformance.txt"),
      check: false,
      closure: false,
      seed: 0x5EED,
      fuzz_rounds: 120
    }
    parser = OptionParser.new do |parser|
      parser.banner = "Usage: ruby tools/#{protocol}_conformance.rb [options]"
      parser.on("--bin PATH", "semalume-rs binary (default: #{options[:bin]})") { |value| options[:bin] = File.expand_path(value) }
      parser.on("--build-dir DIR", "compiled artifacts directory containing languages/, formatting/, themes/") { |value| options[:build_dir] = File.expand_path(value) }
      parser.on("--vocabulary PATH", "SEML vocabulary JSON") { |value| options[:vocabulary] = File.expand_path(value) }
      parser.on("--matrix PATH", "language matrix manifest") { |value| options[:matrix_path] = File.expand_path(value) }
      parser.on("--languages LIST", "comma-separated subset of matrix languages") { |value| options[:languages] = value.split(",").map(&:strip).reject(&:empty?) }
      parser.on("--receipt PATH", "receipt JSON output path") { |value| options[:receipt] = File.expand_path(value) }
      parser.on("--report PATH", "text report output path") { |value| options[:report] = File.expand_path(value) }
      parser.on("--seed N", Integer, "deterministic fuzz seed") { |value| options[:seed] = value }
      parser.on("--fuzz-rounds N", Integer, "fuzz request count") { |value| options[:fuzz_rounds] = value }
      parser.on("--check", "verify the committed receipt matches the current run without writing") { options[:check] = true }
      parser.on("--closure", "print the source closure of the matrix languages and exit") { options[:closure] = true }
    end
    parser.parse!(argv)
    options[:languages] = nil if options[:languages]&.empty?
    options
  end

  def artifact_paths(build_dir, language)
    {
      grammar: File.join(build_dir, "languages", language, "#{language}.parg.json"),
      classification: File.join(build_dir, "languages", language, "#{language}.smls.json"),
      model: File.join(build_dir, "formatting", "#{language}.smlf.json")
    }
  end

  def print_closure(matrix_path, languages)
    entries = Matrix.load(matrix_path, languages: languages)
    ids = LanguageClosure.source_closure(GRAMMARS_ROOT, entries.map(&:id))
    puts ids
  end

  def require_language_artifacts!(build_dir, ids, binary: true)
    missing = []
    ids.each do |id|
      paths = artifact_paths(build_dir, id)
      missing << paths[:grammar] unless File.file?(paths[:grammar])
      missing << paths[:classification] unless File.file?(paths[:classification])
    end
    return if missing.empty?

    raise MissingArtifacts,
          "missing compiled artifacts (build with semalume-ruby or pass --build-dir):\n  #{missing.join("\n  ")}\n" \
          "Required source closure: #{LanguageClosure.source_closure(GRAMMARS_ROOT, ids).join(' ')}"
  end

  def require_file!(path, what)
    raise MissingArtifacts, "missing #{what}: #{path}" unless File.file?(path)
  end

  def relative_path(path)
    prefix = "#{GRAMMARS_ROOT}/"
    path.start_with?(prefix) ? path.delete_prefix(prefix) : path
  end

  def encode_language_entry(entry, cases)
    {
      "id" => entry.id,
      "kind" => entry.kind,
      "title" => entry.title,
      "embedded_languages" => entry.embedded_languages,
      "cases" => cases
    }
  end

  def build_receipt(protocol:, tool:, extra:, recorder:, entries:, matrix_path:, coverage:)
    failures = recorder.failures
    baseline_case = recorder.cases.find { |entry| entry["category"] == "baseline" }
    baseline_checks = baseline_case ? baseline_case["checks"] : 0
    baseline_passed = baseline_case ? baseline_case["passed"] : 0
    matrix_cases = recorder.cases.reject { |entry| entry["category"] == "baseline" }
    matrix_checks = matrix_cases.sum { |entry| entry["checks"] }
    matrix_passed = matrix_cases.sum { |entry| entry["passed"] }
    receipt = {
      "kind" => "semalume.#{protocol}-conformance-receipt",
      "schema_version" => "1.1.0",
      "tool" => tool
    }
    receipt.merge!(extra)
    receipt.merge!(
      "checks" => recorder.results.length,
      "passed" => recorder.results.length - failures.length,
      "failures" => failures.map { |failure| failure["name"] },
      "baseline" => {
        "language" => "json",
        "checks" => baseline_checks,
        "passed" => baseline_passed
      },
      "matrix" => {
        "manifest" => relative_path(matrix_path),
        "languages" => entries.length,
        "kinds" => entries.group_by(&:kind).transform_values(&:length).sort.to_h,
        "checks" => matrix_checks,
        "passed" => matrix_passed
      },
      "languages" => entries.map do |entry|
        cases = recorder.cases.select { |item| item["language"] == entry.id }.map { |item| item["category"] || item["name"] }
        encode_language_entry(entry, cases.uniq)
      end,
      "coverage" => coverage,
      "cases" => recorder.cases,
      "results" => recorder.results
    )
    receipt
  end

  def receipt_view(receipt)
    {
      "kind" => receipt["kind"],
      "schema_version" => receipt["schema_version"],
      "tool" => receipt["tool"],
      "checks" => receipt["checks"],
      "passed" => receipt["passed"],
      "failures" => receipt["failures"],
      "baseline" => receipt["baseline"],
      "matrix" => receipt["matrix"],
      "languages" => receipt["languages"],
      "cases" => receipt["cases"],
      "results" => receipt["results"].map do |result|
        result.slice("name", "passed", "language", "kind")
      end
    }
  end

  def check_receipt(receipt, path)
    return "receipt file not found: #{path}" unless File.file?(path)

    existing = JSON.parse(File.read(path))
    expected = receipt_view(receipt)
    actual = receipt_view(existing)
    return nil if expected == actual

    diffs = []
    expected.each_key do |key|
      diffs << key unless expected[key] == actual[key]
    end
    "committed receipt differs in: #{diffs.empty? ? 'unknown fields' : diffs.join(', ')}"
  rescue JSON::ParserError => e
    "committed receipt is not valid JSON: #{e.message}"
  end

  def finalize(protocol:, label:, tool:, extra:, recorder:, entries:, matrix_path:, coverage:, options:)
    receipt = build_receipt(
      protocol: protocol, tool: tool, extra: extra, recorder: recorder,
      entries: entries, matrix_path: matrix_path, coverage: coverage
    )
    failures = recorder.failures
    if options[:check]
      if failures.empty?
        mismatch = check_receipt(receipt, options[:receipt])
        if mismatch
          warn "#{label} receipt check failed: #{mismatch}"
          exit 1
        end
        puts "#{label}: #{receipt['checks']} checks passed; receipt matches #{relative_path(options[:receipt])}"
        exit 0
      end
      warn "#{label} failures: #{failures.map { |failure| failure['name'] }.join(', ')}"
      exit 1
    end
    File.write(options[:receipt], JSON.pretty_generate(receipt) + "\n")
    summary = "#{label}: #{receipt['checks']} checks passed " \
              "(baseline #{receipt['baseline']['checks']}, matrix #{receipt['matrix']['languages']} languages/#{receipt['matrix']['checks']})"
    if failures.empty?
      File.write(options[:report], "#{summary}\n")
      puts summary
      exit 0
    else
      File.write(options[:report], "#{label} failures: #{failures.map { |failure| failure['name'] }.join(', ')}\n")
      warn "#{label} failures: #{failures.map { |failure| failure['name'] }.join(', ')}"
      exit 1
    end
  end

  # Deterministic fuzz request generator shared by the LSP/SMP harnesses.
  module Fuzz
    LSP_METHODS = %w[
      textDocument/hover textDocument/completion textDocument/semanticTokens/full
      textDocument/semanticTokens/range textDocument/semanticTokens/full/delta
      textDocument/documentSymbol textDocument/foldingRange textDocument/selectionRange
      textDocument/inlayHint textDocument/codeLens textDocument/codeAction
      textDocument/documentLink textDocument/formatting textDocument/rangeFormatting
      textDocument/rangesFormatting textDocument/onTypeFormatting textDocument/definition
      textDocument/references textDocument/prepareRename textDocument/rename
      textDocument/prepareCallHierarchy callHierarchy/incomingCalls callHierarchy/outgoingCalls
      textDocument/documentHighlight textDocument/diagnostic workspace/diagnostic
      textDocument/inlineCompletion workspace/symbol workspace/textDocumentContent
      semalume/experimental/augmentedSemanticTokens workspace/doesNotExist
    ].freeze

    SMP_METHODS = %w[
      smp/model smp/queries smp/tokens smp/semanticTokens smp/cst smp/diagnostics
      smp/hover smp/symbols smp/workspaceSymbols smp/definition smp/references
      smp/rename smp/format smp/diff smp/invalidate smp/doesNotExist
    ].freeze

    ALLOWED_LSP_CODES = [ERROR_INVALID_REQUEST, ERROR_METHOD_NOT_FOUND, ERROR_INVALID_PARAMS, ERROR_CANCELLED].freeze
    ALLOWED_SMP_CODES = [ERROR_INVALID_REQUEST, ERROR_METHOD_NOT_FOUND, ERROR_INVALID_PARAMS, ERROR_INTERNAL, ERROR_UNKNOWN_DOCUMENT, ERROR_VERSION].freeze

    module_function

    def position(rng)
      case rng.rand(6)
      when 0 then { "line" => -1, "character" => -1 }
      when 1 then { "line" => 0, "character" => 0 }
      when 2 then { "line" => 10_000, "character" => 10_000 }
      when 3 then { "line" => 0.5, "character" => "x" }
      when 4 then { "line" => 0 }
      else nil
      end
    end

    def range(rng)
      case rng.rand(5)
      when 0 then { "start" => position(rng), "end" => position(rng) }
      when 1 then { "start" => { "line" => 1, "character" => 4 }, "end" => { "line" => 0, "character" => 0 } }
      when 2 then { "start" => { "line" => 0, "character" => 0 }, "end" => { "line" => 99_999, "character" => 99_999 } }
      when 3 then { "start" => { "line" => 0, "character" => 0 } }
      else "junk"
      end
    end

    def lsp_params(rng, uris)
      uri = uris[rng.rand(uris.length)]
      case rng.rand(14)
      when 0 then nil
      when 1 then 42
      when 2 then "garbage"
      when 3 then { "textDocument" => { "uri" => uri }, "position" => position(rng) }
      when 4 then { "textDocument" => { "uri" => uri }, "range" => range(rng) }
      when 5 then { "textDocument" => { "uri" => uri }, "positions" => [position(rng), position(rng)] }
      when 6 then { "textDocument" => { "uri" => uri }, "previousResultId" => "stale-id" }
      when 7 then { "textDocument" => { "uri" => uri, "version" => 2 }, "contentChanges" => [{ "range" => range(rng), "text" => "x" }, { "text" => "ü😀\r\n" }] }
      when 8 then { "uri" => uri }
      when 9 then { "query" => "a", "item" => { "uri" => uri, "data" => { "offset" => 999 } } }
      when 10 then { "textDocument" => { "uri" => uri }, "newName" => "z", "ch" => "}", "options" => { "tabSize" => 2, "insertSpaces" => true } }
      when 11 then { "textDocument" => { "uri" => uri, "languageId" => "json", "version" => 1, "text" => "{\"😀\": [1, }" }, "context" => { "triggerKind" => 2 } }
      when 12 then { "textDocument" => { "uri" => 42 }, "position" => "x", "range" => [1, 2] }
      else { "junk" => [1, nil, "😀", { "nested" => true }] }
      end
    end

    def smp_params(rng, uris)
      uri = uris[rng.rand(uris.length)]
      case rng.rand(13)
      when 0 then nil
      when 1 then 42
      when 2 then "garbage"
      when 3 then { "uri" => uri, "text" => "{\"😀\": [1, }", "version" => 1 }
      when 4 then { "uri" => uri, "version" => 2, "changes" => [{ "start" => 0, "end" => 1, "text" => "x" }, { "start" => 99, "end" => 0, "text" => "y" }] }
      when 5 then { "uri" => uri, "offset" => 9_999 }
      when 6 then { "uri" => uri, "mode" => "delta", "previous" => [1, "x", nil] }
      when 7 then { "uri" => uri, "encoding" => "utf-7" }
      when 8 then { "uri" => uri, "query" => "a", "fromVersion" => 99 }
      when 9 then { "transaction" => true, "requests" => [{ "id" => "a", "method" => "smp/nonexistent", "params" => {} }] }
      when 10 then { "transaction" => false, "requests" => [{ "id" => 1, "method" => "smp/queries", "params" => {} }, { "id" => 2, "method" => "smp/tokens", "params" => { "uri" => uri } }] }
      when 11 then { "events" => ["change", 7, nil], "subscription" => "sub-1", "id" => 42 }
      else { "junk" => [1, nil, "😀", { "nested" => true }] }
      end
    end

    def lsp_requests(seed:, rounds:, uris:)
      rng = Random.new(seed)
      Array.new(rounds) do |index|
        method = LSP_METHODS[rng.rand(LSP_METHODS.length)]
        [index + 1000, method, lsp_params(rng, uris)]
      end
    end

    def smp_requests(seed:, rounds:, uris:)
      rng = Random.new(seed)
      Array.new(rounds) do |index|
        method = SMP_METHODS[rng.rand(SMP_METHODS.length)]
        [index + 1000, method, smp_params(rng, uris)]
      end
    end
  end
end
