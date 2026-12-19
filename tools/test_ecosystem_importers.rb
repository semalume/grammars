#!/usr/bin/env ruby
# frozen_string_literal: true

# Tests for the ecosystem importer/mapper toolkit (TextMate scopes, Prism
# tokens, Lezer tags, tree-sitter highlight queries, ANTLR lexer scaffold):
# runs every converter on its fixture, checks the mapped roles against the
# expected taxonomy and the canonical vocabulary, and compiles the generated
# ANTLR PARG + semantics scaffold when semalume-ruby/parsanol are available.

require "json"
require "open3"
require "tmpdir"
require_relative "ecosystem/lib/ecosystem"

module TestEcosystemImporters
  ROOT = File.expand_path("..", __dir__)
  FIXTURES = File.join(ROOT, "fixtures", "ecosystem")
  TOOLS = File.join(ROOT, "tools", "ecosystem")

  module_function

  def run_tool(script, args)
    stdout, stderr, status = Open3.capture3("ruby", File.join(TOOLS, script), *args)
    raise "#{script} failed: #{stderr}\n#{stdout}" unless status.success?

    stdout
  end

  def expect(condition, message, failures)
    failures << message unless condition
  end

  def load_report(path)
    JSON.parse(File.read(path))
  end

  def try_semalume
    lib = File.expand_path("../semalume-ruby/lib", ROOT)
    $LOAD_PATH.unshift(lib) if File.directory?(lib)
    require "semalume"
    require "parsanol"
    true
  rescue LoadError
    false
  end

  def main
    roles = Ecosystem.vocabulary_roles
    failures = []

    Dir.mktmpdir("semalume-ecosystem") do |dir|
      tm_path = File.join(dir, "textmate.json")
      run_tool("textmate_scopes.rb", ["--input", File.join(FIXTURES, "textmate", "scopes.txt"), "--output", tm_path])
      tm = load_report(tm_path)
      tm_map = tm["entries"].to_h { |entry| [entry["selector"], entry["role"]] }
      expect(tm["mapped"] == 14 && tm["unmapped"] == 1, "textmate counts #{tm['mapped']}/#{tm['unmapped']}", failures)
      {
        "keyword.control.js" => "keyword.control",
        "keyword.operator.assignment.python" => "operator",
        "string.quoted.double.rb" => "string.quoted.double",
        "string.quoted.triple.py" => "string.documentation",
        "comment.line.double-slash.c++" => "comment.line",
        "comment.block.documentation" => "comment.documentation",
        "entity.name.function.support.php" => "entity.name.function",
        "entity.name.type.rs" => "entity.name.type",
        "entity.other.attribute-name.html" => "entity.name.attribute",
        "constant.numeric.float.js" => "number.float",
        "storage.type.java" => "keyword.type",
        "punctuation.definition.string.begin" => "string.delimiter",
        "invalid.illegal" => "invalid",
        "meta.function.js" => nil,
        "source.js keyword.control" => "keyword.control",
      }.each do |selector, expected|
        expect(tm_map[selector] == expected, "textmate #{selector}: expected #{expected.inspect}, got #{tm_map[selector].inspect}", failures)
      end

      prism_path = File.join(dir, "prism.json")
      run_tool("prism_lezer.rb", ["--ecosystem", "prism", "--input", File.join(FIXTURES, "prism", "tokens.txt"), "--output", prism_path])
      prism = load_report(prism_path)
      prism_map = prism["entries"].to_h { |entry| [entry["token"], entry["role"]] }
      expect(prism["mapped"] == 11 && prism["unmapped"].to_i.zero?, "prism counts", failures)
      {
        "comment" => "comment",
        "prolog" => "comment.preprocessor",
        "keyword" => "keyword",
        "string" => "string",
        "number" => "number",
        "boolean" => "keyword.constant",
        "function" => "entity.name.function",
        "class-name" => "entity.name.class",
        "attr-name" => "entity.name.attribute",
        "operator" => "operator",
        "maybe-class-name" => "entity.name.class",
      }.each do |token, expected|
        expect(prism_map[token] == expected, "prism #{token}: expected #{expected.inspect}, got #{prism_map[token].inspect}", failures)
      end

      lezer_path = File.join(dir, "lezer.json")
      run_tool("prism_lezer.rb", ["--ecosystem", "lezer", "--input", File.join(FIXTURES, "lezer", "tags.txt"), "--output", lezer_path])
      lezer = load_report(lezer_path)
      lezer_map = lezer["entries"].to_h { |entry| [entry["token"], entry["role"]] }
      expect(lezer["mapped"] == 16 && lezer["unmapped"].to_i.zero?, "lezer counts", failures)
      {
        "keyword" => "keyword",
        "string" => "string",
        "comment" => "comment",
        "number" => "number",
        "bool" => "keyword.constant",
        "operator" => "operator",
        "variableName" => "entity.name.variable",
        "propertyName" => "entity.name.property",
        "typeName" => "entity.name.type",
        "className" => "entity.name.class",
        "tagName" => "entity.name.tag",
        "attributeName" => "entity.name.attribute",
        "function(variableName)" => "entity.name.function",
        "definition(className)" => "entity.name.class",
        "standard(typeName)" => "entity.name.builtin",
        "self" => "entity.name.variable.instance",
      }.each do |token, expected|
        expect(lezer_map[token] == expected, "lezer #{token}: expected #{expected.inspect}, got #{lezer_map[token].inspect}", failures)
      end

      ts_path = File.join(dir, "treesitter.json")
      run_tool("treesitter_highlights.rb", ["--input", File.join(FIXTURES, "treesitter", "highlights.scm"), "--output", ts_path])
      ts = load_report(ts_path)
      ts_map = ts["captures"].transform_values { |value| value["role"] }
      expect(ts["mapped"] == 19 && ts["unmapped"] == 1, "treesitter counts #{ts['mapped']}/#{ts['unmapped']}", failures)
      expect(ts["unmapped_captures"] == ["@debug"], "treesitter unmapped_captures #{ts['unmapped_captures'].inspect}", failures)
      {
        "@comment" => "comment",
        "@spell" => "comment.documentation",
        "@string" => "string",
        "@string.escape" => "string.escape",
        "@number" => "number",
        "@number.float" => "number.float",
        "@constant.builtin" => "entity.name.builtin",
        "@variable" => "entity.name.variable",
        "@property" => "entity.name.property",
        "@function" => "entity.name.function",
        "@function.call" => "entity.name.function",
        "@function.method" => "entity.name.function",
        "@class" => "entity.name.class",
        "@variable.parameter" => "entity.name.variable",
        "@variable.builtin" => "entity.name.builtin.pseudo",
        "@punctuation.bracket" => "punctuation.delimiter",
        "@keyword.control" => "keyword.control",
        "@operator" => "operator",
      }.each do |capture, expected|
        expect(ts_map[capture] == expected, "treesitter #{capture}: expected #{expected.inspect}, got #{ts_map[capture].inspect}", failures)
      end
      expect(ts["nodes"].any? { |node| node["node"] == "function_declaration" && node["captures"] == ["@function"] }, "treesitter node association", failures)

      antlr_dir = File.join(dir, "antlr")
      run_tool("antlr_lexer.rb", ["--input", File.join(FIXTURES, "antlr", "SampleLexer.g4"), "--out-dir", antlr_dir])
      antlr = load_report(File.join(antlr_dir, "sample.antlr-report.json"))
      antlr_map = antlr["tokens"].to_h { |token| [token["token"], token] }
      expect(antlr["tokens"].length == 15 && antlr["unmapped"].zero?, "antlr token counts #{antlr['tokens'].length}/#{antlr['unmapped']}", failures)
      {
        "IF" => "keyword.control",
        "ELSE" => "keyword.control",
        "RETURN" => "keyword.control",
        "NUMBER" => "number",
        "STRING" => "string.quoted",
        "IDENTIFIER" => "entity.name.other",
        "PLUS" => "operator",
        "LPAREN" => "punctuation.delimiter",
        "RBRACE" => "punctuation.delimiter",
        "LINE_COMMENT" => "comment.line",
        "BLOCK_COMMENT" => "comment.block",
        "WS" => "whitespace",
      }.each do |token, expected|
        expect(antlr_map.dig(token, "role") == expected, "antlr #{token}: expected #{expected.inspect}, got #{antlr_map.dig(token, 'role').inspect}", failures)
      end
      expect(antlr_map["LINE_COMMENT"]["hidden"] == true, "antlr LINE_COMMENT hidden", failures)
      expect(antlr_map["BLOCK_COMMENT"]["hidden"] == true, "antlr BLOCK_COMMENT hidden", failures)
      expect(antlr_map["WS"]["hidden"] == true, "antlr WS hidden", failures)
      expect(antlr["warnings"].is_a?(Array) && antlr["deviations"].is_a?(Array), "antlr warnings/deviations", failures)

      parg_path = File.join(antlr_dir, "sample.parg")
      smls_path = File.join(antlr_dir, "sample.smls")
      expect(File.file?(parg_path), "antlr parg scaffold emitted", failures)
      expect(File.file?(smls_path), "antlr smls scaffold emitted", failures)
      expect(File.read(parg_path).include?("entry main: document"), "antlr parg entry", failures)
      expect(File.read(parg_path).include?("*( !( \"*/\" ) ANY )"), "antlr non-greedy bounded scan", failures)
      expect(File.read(smls_path).include?("rule t_if -> scope keyword.control"), "antlr smls keyword rule", failures)

      [tm, prism, lezer, ts, antlr].each do |report|
        entries =
          case report["ecosystem"]
          when "textmate" then report["entries"]
          when "prism", "lezer" then report["entries"]
          when "treesitter" then report["captures"].values
          else report["tokens"]
          end
        entries.each do |entry|
          role = entry["role"]
          next if role.nil?

          expect(roles.include?(role), "#{report['ecosystem']}: role #{role} is a vocabulary role", failures)
        end
      end

      if try_semalume
        begin
          parg = Semalume::PargSource.compile(parg_path)
          expect(!parg.checksum.to_s.empty?, "antlr scaffold PARG compiles", failures)
          compiler = Semalume::Compiler.new(smls_path, vocabulary_path: Ecosystem::DEFAULT_VOCABULARY)
          result = compiler.compile
          expect(result.ok, "antlr scaffold semantics compile (#{result.diagnostics.map(&:to_s).join('; ')})", failures)
        rescue StandardError => e
          expect(false, "antlr scaffold compile failed: #{e.class}: #{e.message}", failures)
        end
      end
    end

    if failures.empty?
      puts "Ecosystem importer tests: all checks passed"
      exit 0
    else
      warn "Ecosystem importer test failures:"
      failures.each { |failure| warn "  - #{failure}" }
      exit 1
    end
  end
end

TestEcosystemImporters.main if $PROGRAM_NAME == __FILE__
