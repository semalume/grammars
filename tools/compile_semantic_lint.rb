#!/usr/bin/env ruby
# frozen_string_literal: true

# Compiler for Semalume semantic-lint DSL sources (`*.smll`).
#
#   ruby tools/compile_semantic_lint.rb --source languages/express/express.smll \
#     --output ../build/artifacts/languages/express/express.smll.json
#
# The source DSL is a declarative rule profile:
#
#   semalume_semantic_lint "1.0" language <id> {
#     title "..."
#     description "..."
#     rule <code> {
#       severity error|warning|info
#       kind duplicate-declaration|unresolved-reference|cycle|label-pattern|duplicate-label|extended-type|relation-reference
#       title "..." / message "..." / description "..."
#       normalize exact|lowercase|uppercase|unquoted
#       pattern "..." / relation "..." / allow "..." ...
#       declarations|references|nodes|edges|labels|selectors|scope {
#         selector capture <name> path "<glob>" exclude_path "<glob>" ...
#       }
#     }
#     catalogue {
#       entry <code> { status implemented|planned severity ... title "..." expressir_id "..." notes "..." }
#     }
#   }
#
# Compiled packages are build outputs (kind "semalume.semantic-lint",
# schema_version "1.0.0") carrying a canonical-JSON checksum, matching the
# `.smls.json` / `.smlt.json` artifact convention.

require "digest"
require "json"
require "optparse"
require_relative "lib/canonical_json"

module SemanticLintCompiler
  class Error < StandardError
    attr_reader :line

    def initialize(message, line: nil)
      @line = line
      super(line ? "line #{line}: #{message}" : message)
    end
  end

  Node = Struct.new(:key, :args, :children, :line, keyword_init: true)

  SELECTOR_KEYS = %w[capture path role kind exclude_path].freeze
  SELECTOR_COLLECTIONS = %w[declarations references nodes edges labels selectors scope].freeze
  SCALAR_KEYS = %w[severity title message description kind normalize pattern relation allow].freeze
  SEVERITIES = %w[error warning info].freeze
  NORMALIZATIONS = %w[exact lowercase uppercase unquoted].freeze
  KINDS = %w[
    duplicate-declaration unresolved-reference cycle label-pattern
    duplicate-label extended-type relation-reference
  ].freeze
  REQUIRED_COLLECTIONS = {
    "duplicate-declaration" => %w[declarations],
    "unresolved-reference" => %w[declarations references],
    "cycle" => %w[nodes edges],
    "label-pattern" => %w[selectors],
    "duplicate-label" => %w[labels],
    "extended-type" => %w[declarations selectors],
    "relation-reference" => %w[declarations selectors],
  }.freeze

  module_function

  # ------------------------------------------------------------------
  # Line-oriented block DSL parser (same shape as Semalume::ModelDSL)
  # ------------------------------------------------------------------

  def tokenize_line(line, line_no)
    tokens = []
    i = 0
    n = line.length
    while i < n
      ch = line[i]
      case ch
      when " ", "\t", "\r", "\n"
        i += 1
      when "#"
        break
      when "{", "}"
        tokens << [:brace, ch]
        i += 1
      when '"'
        i += 1
        buffer = +""
        closed = false
        while i < n
          c = line[i]
          if c == "\\"
            raise Error.new("unterminated escape", line: line_no) if i + 1 >= n

            nxt = line[i + 1]
            case nxt
            when '"' then buffer << '"'
            when "\\" then buffer << "\\"
            when "n" then buffer << "\n"
            when "t" then buffer << "\t"
            when "r" then buffer << "\r"
            else raise Error.new("unknown escape \\#{nxt}", line: line_no)
            end
            i += 2
          elsif c == '"'
            i += 1
            closed = true
            break
          else
            buffer << c
            i += 1
          end
        end
        raise Error.new("unterminated string", line: line_no) unless closed

        tokens << [:string, buffer]
      else
        start = i
        while i < n && ![" ", "\t", "\r", "\n", "{", "}", "#", '"'].include?(line[i])
          i += 1
        end
        tokens << [:word, line[start...i]]
      end
    end
    tokens
  end

  def parse(text)
    roots = []
    stack = []
    text.each_line.with_index(1) do |raw, line_no|
      tokens = tokenize_line(raw, line_no)
      next if tokens.empty?

      if tokens.length == 1 && tokens[0] == [:brace, "}"]
        raise Error.new("unexpected '}'", line: line_no) if stack.empty?

        stack.pop
        next
      end
      if tokens.last == [:brace, "}"]
        raise Error.new("inline closing brace is not allowed; put '}' on its own line", line: line_no)
      end

      opens = tokens.last == [:brace, "{"]
      content = opens ? tokens[0..-2] : tokens
      raise Error.new("empty statement", line: line_no) if content.empty?

      key_token = content[0]
      unless key_token[0] == :word
        raise Error.new("statement must start with a keyword", line: line_no)
      end

      args = content[1..].map do |token|
        raise Error.new("unexpected brace", line: line_no) if token[0] == :brace

        token[1]
      end
      node = Node.new(key: key_token[1], args: args, children: [], line: line_no)
      if stack.empty?
        raise Error.new("unexpected statement outside root block", line: line_no) unless roots.empty? && opens

        roots << node
      else
        stack.last.children << node
      end
      stack.push(node) if opens
    end
    raise Error.new("unclosed block", line: text.lines.count) unless stack.empty?
    raise Error.new("empty document", line: 1) if roots.empty?

    roots.first
  end

  def expect_args(node, min, max = min)
    count = node.args.length
    return if count >= min && count <= max

    expected = min == max ? min.to_s : "#{min}..#{max}"
    raise Error.new("#{node.key}: expected #{expected} argument(s), got #{count}", line: node.line)
  end

  def expect_no_children(node)
    return if node.children.empty?

    raise Error.new("#{node.key}: unexpected block", line: node.line)
  end

  def expect_words(node)
    node.args.each_with_index do |arg, index|
      raise Error.new("#{node.key}: argument #{index + 1} must be a value", line: node.line) if arg.nil? || arg.to_s.empty?
    end
  end

  # ------------------------------------------------------------------
  # Selectors and rules
  # ------------------------------------------------------------------

  def selector_key_name(key, node, index)
    return key if key == "exclude_path" || SELECTOR_KEYS.include?(key)

    raise Error.new("#{node.key}: unknown selector key #{key.inspect} at pair #{index + 1}", line: node.line)
  end

  def compile_selector(node)
    unless node.key == "selector"
      raise Error.new("expected selector statement, got #{node.key.inspect}", line: node.line)
    end
    raise Error.new("selector: inline block is not allowed", line: node.line) unless node.children.empty?
    if node.args.empty? || node.args.length.odd?
      raise Error.new("selector: expected key/value pairs", line: node.line)
    end

    out = {}
    node.args.each_slice(2).with_index do |(raw_key, value), index|
      key = selector_key_name(raw_key, node, index)
      if value.nil? || value.to_s.empty?
        raise Error.new("selector: missing value for #{key.inspect}", line: node.line)
      end

      if key == "exclude_path"
        (out["exclude_paths"] ||= []) << value
        next
      end
      existing = out[key]
      if existing.nil?
        out[key] = value
      elsif existing.is_a?(Array)
        existing << value
      else
        out[key] = [existing, value]
      end
    end
    unless out.key?("capture") || out.key?("path") || out.key?("role") || out.key?("kind")
      raise Error.new("selector needs at least one of capture/path/role/kind", line: node.line)
    end

    out
  end

  def compile_rule(node)
    unless node.key == "rule"
      raise Error.new("expected rule statement, got #{node.key.inspect}", line: node.line)
    end
    expect_args(node, 1, 1)
    code = node.args[0]
    unless code.match?(/\A[A-Za-z][A-Za-z0-9_.-]*\z/)
      raise Error.new("invalid rule code #{code.inspect}", line: node.line)
    end

    rule = { "code" => code }
    node.children.each do |child|
      if SELECTOR_COLLECTIONS.include?(child.key)
        next if child.args.empty? && child.children.empty?

        unless child.args.empty?
          raise Error.new("#{child.key}: expected a block of selector statements", line: child.line)
        end
        selectors = child.children.map { |statement| compile_selector(statement) }
        if selectors.empty?
          raise Error.new("#{child.key}: empty selector block", line: child.line)
        end
        rule[child.key] = selectors
      elsif SCALAR_KEYS.include?(child.key)
        expect_no_children(child)
        if child.key == "allow"
          expect_args(child, 1, Float::INFINITY)
          expect_words(child)
          rule["allow"] = child.args
        else
          expect_args(child, 1, 1)
          expect_words(child)
          rule[child.key] = child.args[0]
        end
      else
        raise Error.new("unknown rule statement #{child.key.inspect}", line: child.line)
      end
    end

    severity = rule["severity"]
    unless severity && SEVERITIES.include?(severity)
      raise Error.new("rule #{code}: severity must be one of #{SEVERITIES.join(', ')}", line: node.line)
    end
    kind = rule["kind"]
    unless kind && KINDS.include?(kind)
      raise Error.new("rule #{code}: kind must be one of #{KINDS.join(', ')}", line: node.line)
    end
    normalize = rule["normalize"]
    if normalize && !NORMALIZATIONS.include?(normalize)
      raise Error.new("rule #{code}: normalize must be one of #{NORMALIZATIONS.join(', ')}", line: node.line)
    end
    if kind == "label-pattern" && (rule["pattern"].nil? || rule["pattern"].empty?)
      raise Error.new("rule #{code}: label-pattern requires pattern", line: node.line)
    end
    REQUIRED_COLLECTIONS.fetch(kind, []).each do |collection|
      if rule[collection].nil? || rule[collection].empty?
        raise Error.new("rule #{code}: #{kind} requires #{collection}", line: node.line)
      end
    end
    rule
  end

  def compile_catalogue_entry(node)
    unless node.key == "entry"
      raise Error.new("expected catalogue entry, got #{node.key.inspect}", line: node.line)
    end
    expect_args(node, 1, 1)
    code = node.args[0]
    entry = { "code" => code }
    node.children.each do |child|
      expect_no_children(child)
      expect_args(child, 1, 1)
      expect_words(child)
      case child.key
      when "status"
        unless %w[implemented planned].include?(child.args[0])
          raise Error.new("catalogue #{code}: status must be implemented or planned", line: child.line)
        end
        entry["status"] = child.args[0]
      when "severity"
        unless SEVERITIES.include?(child.args[0])
          raise Error.new("catalogue #{code}: severity must be one of #{SEVERITIES.join(', ')}", line: child.line)
        end
        entry["severity"] = child.args[0]
      when "title", "expressir_id", "notes"
        entry[child.key] = child.args[0]
      else
        raise Error.new("unknown catalogue statement #{child.key.inspect}", line: child.line)
      end
    end
    unless %w[implemented planned].include?(entry["status"])
      raise Error.new("catalogue #{code}: status is required", line: node.line)
    end
    entry
  end

  def compile(text, source_path: nil)
    root = parse(text)
    unless root.key == "semalume_semantic_lint"
      raise Error.new("semantic-lint source must start with semalume_semantic_lint \"1.0\" language <id> {", line: root.line)
    end
    unless root.args.length == 3 && root.args[0] == "1.0" && root.args[1] == "language"
      raise Error.new("expected semalume_semantic_lint \"1.0\" language <id> {", line: root.line)
    end
    language = root.args[2]
    unless language.match?(/\A[a-z][a-z0-9_]*\z/)
      raise Error.new("invalid language id #{language.inspect}", line: root.line)
    end

    payload = {
      "kind" => "semalume.semantic-lint",
      "schema_version" => "1.0.0",
      "language" => language,
      "compiler" => { "name" => "semalume-compile-semantic-lint", "version" => "1.0.0" },
    }
    rules = []
    catalogue = []
    seen_codes = {}

    root.children.each do |child|
      case child.key
      when "title", "description", "language_version"
        expect_no_children(child)
        expect_args(child, 1, 1)
        expect_words(child)
        payload[child.key] = child.args[0]
      when "rule"
        rule = compile_rule(child)
        if seen_codes.key?(rule["code"])
          raise Error.new("duplicate rule code #{rule['code'].inspect}", line: child.line)
        end
        seen_codes[rule["code"]] = true
        rules << rule
      when "catalogue"
        unless child.args.empty?
          raise Error.new("catalogue: expected a block of entry statements", line: child.line)
        end
        child.children.each do |entry|
          entry_values = compile_catalogue_entry(entry)
          if catalogue.any? { |existing| existing["code"] == entry_values["code"] }
            raise Error.new("duplicate catalogue entry #{entry_values['code'].inspect}", line: entry.line)
          end
          catalogue << entry_values
        end
      else
        raise Error.new("unknown semantic-lint statement #{child.key.inspect}", line: child.line)
      end
    end
    raise Error.new("semantic-lint source declares no rules", line: root.line) if rules.empty?

    payload["rules"] = rules
    payload["catalogue"] = catalogue unless catalogue.empty?
    if source_path
      payload["source"] = {
        "file" => File.basename(source_path),
        "hash" => "sha256:#{Digest::SHA256.hexdigest(text)}",
      }
    end
    payload.merge("checksum" => Semalume::CanonicalJSON.checksum(payload))
  end

  def compile_file(path)
    text = File.read(path)
    compile(text, source_path: path)
  rescue Errno::ENOENT
    raise "source not found: #{path}"
  end

  def main(argv)
    options = {}
    OptionParser.new do |parser|
      parser.on("--source FILE") { |value| options[:source] = value }
      parser.on("--output FILE") { |value| options[:output] = value }
      parser.on("--check") { options[:check] = true }
    end.parse!(argv)
    raise "--source is required" unless options[:source]

    artifact = compile_file(options[:source])
    rendered = Semalume::CanonicalJSON.pretty(artifact)
    if options[:check]
      raise "--check requires --output" unless options[:output]

      existing = File.read(options[:output])
      if existing == rendered
        puts "valid: #{options[:output]}"
      else
        warn "error: #{options[:output]} is stale; recompile #{options[:source]}"
        exit 1
      end
      return
    end
    if options[:output]
      File.write(options[:output], rendered)
      puts "wrote #{options[:output]} (#{artifact["rules"].length} rules, #{artifact["checksum"]})"
    else
      print rendered
    end
  end
end

SemanticLintCompiler.main(ARGV) if $PROGRAM_NAME == __FILE__
