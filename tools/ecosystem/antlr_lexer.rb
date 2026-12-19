#!/usr/bin/env ruby
# frozen_string_literal: true

# Scaffolds a Semalume language (PARG grammar + SMLS semantics + report) from
# a simple ANTLR4 lexer grammar (.g4): token and fragment rules are translated
# to PARG atoms (literals, character sets/ranges, ~negation, . any, groups,
# alternation, ?, *, +, non-greedy `.*? <literal>` bounded scans, fragment
# references) and each token rule is assigned a semantic role through
# mapping/ecosystem/antlr-token-roles.tsv (regex match on the token name,
# defaulting to `other` and recorded under unmapped_tokens).
#
# Documented deviations: ANTLR lexers use longest-match (maximal munch) while
# PARG ordered choice is first-match; semantic actions/predicates are skipped
# with a warning; mode stacks and custom channels are reported but not
# simulated.

require "json"
require "optparse"
require_relative "lib/ecosystem"

module AntlrLexer
  module_function

  def parse_args(argv)
    options = {
      mapping: File.join(Ecosystem::MAPPING_DIR, "antlr-token-roles.tsv"),
      vocabulary: Ecosystem::DEFAULT_VOCABULARY,
      input: nil,
      out_dir: nil,
      id: nil,
    }
    OptionParser.new do |parser|
      parser.on("--input PATH") { |value| options[:input] = value }
      parser.on("--out-dir DIR") { |value| options[:out_dir] = value }
      parser.on("--id ID") { |value| options[:id] = value }
      parser.on("--mapping PATH") { |value| options[:mapping] = value }
      parser.on("--vocabulary PATH") { |value| options[:vocabulary] = value }
    end.parse!(argv)
    options
  end

  def snake(value)
    value.gsub(/([a-z0-9])([A-Z])/, '\1_\2').downcase.gsub(/[^a-z0-9_]/, "_").gsub(/\A_+/, "")
  end

  def strip_comments(text)
    out = +""
    index = 0
    while index < text.length
      char = text[index]
      if char == "'"
        stop = skip_string(text, index)
        out << text[index...stop]
        index = stop
      elsif char == "["
        stop = skip_set(text, index)
        out << text[index...stop]
        index = stop
      elsif char == "/" && text[index + 1] == "/"
        stop = text.index("\n", index) || text.length
        out << text[index...stop]
        index = stop
      elsif char == "/" && text[index + 1] == "*"
        stop = text.index("*/", index + 2)
        index = stop ? stop + 2 : text.length
      else
        out << char
        index += 1
      end
    end
    out
  end

  def skip_string(text, index)
    cursor = index + 1
    while cursor < text.length
      if text[cursor] == "\\"
        cursor += 2
      elsif text[cursor] == "'"
        return cursor + 1
      else
        cursor += 1
      end
    end
    text.length
  end

  def skip_set(text, index)
    cursor = index + 1
    while cursor < text.length
      if text[cursor] == "\\"
        cursor += 2
      elsif text[cursor] == "]"
        return cursor + 1
      else
        cursor += 1
      end
    end
    text.length
  end

  def parse_rules(text)
    cleaned = strip_comments(text)
    rules = []
    position = 0
    pattern = /(?:^|\n)[ \t]*(fragment[ \t]+)?([A-Za-z_][A-Za-z0-9_]*)[ \t]*:/
    while (match = pattern.match(cleaned, position))
      fragment = !match[1].nil?
      name = match[2]
      index = match.end(0)
      depth = 0
      body_start = index
      while index < cleaned.length
        char = cleaned[index]
        if char == "'"
          index = skip_string(cleaned, index)
          next
        elsif char == "["
          index = skip_set(cleaned, index)
          next
        elsif char == "{"
          depth += 1
        elsif char == "}"
          depth -= 1
        elsif char == ";" && depth.zero?
          break
        end
        index += 1
      end
      body_text = cleaned[body_start...index]
      position = index + 1
      body, command_text = split_commands(body_text)
      commands = parse_commands(command_text)
      rules << { name: name, fragment: fragment, body: body.to_s, commands: commands }
    end
    rules
  end

  def split_commands(text)
    index = 0
    depth = 0
    while index < text.length
      char = text[index]
      if char == "'"
        index = skip_string(text, index)
        next
      elsif char == "["
        index = skip_set(text, index)
        next
      elsif char == "(" || char == "{"
        depth += 1
      elsif char == ")" || char == "}"
        depth -= 1
      elsif char == "-" && text[index + 1] == ">" && depth.zero?
        return [text[0...index], text[(index + 2)..].to_s]
      end
      index += 1
    end
    [text, ""]
  end

  def parse_commands(text)
    commands = { skip: false, hidden: false, names: [] }
    return commands if text.nil? || text.strip.empty?

    flat = []
    index = 0
    while index < text.length
      if (match = /\A([A-Za-z_][A-Za-z0-9_]*)(\(([^)]*)\))?/.match(text[index..]))
        name = match[1]
        argument = match[3]
        flat << [name, argument]
        index += match[0].length
      else
        index += 1
      end
    end
    flat.each do |name, argument|
      case name
      when "skip"
        commands[:skip] = true
        commands[:names] << "skip"
      when "channel"
        commands[:hidden] = true
        commands[:names] << "channel(#{argument})"
      when "type", "mode", "pushMode", "popMode", "more"
        commands[:names] << "#{name}(#{argument})"
      end
    end
    commands
  end

  def tokenize_body(text, warnings)
    tokens = []
    index = 0
    while index < text.length
      char = text[index]
      if char =~ /\s/
        index += 1
        next
      end
      if char == "'"
        stop = skip_string(text, index)
        raw = text[(index + 1)...(stop - 1)].to_s
        tokens << { type: :string, value: unescape_antlr(raw) }
        index = stop
      elsif char == "["
        stop = skip_set(text, index)
        raw = text[(index + 1)...(stop - 1)].to_s
        tokens << { type: :set, value: raw }
        index = stop
      elsif char == "{"
        depth = 1
        cursor = index + 1
        while cursor < text.length && depth.positive?
          depth += 1 if text[cursor] == "{"
          depth -= 1 if text[cursor] == "}"
          cursor += 1
        end
        warnings << "skipped semantic action"
        index = cursor
      elsif char =~ /[A-Za-z_]/
        cursor = index + 1
        cursor += 1 while cursor < text.length && text[cursor] =~ /[A-Za-z0-9_]/
        tokens << { type: :ident, value: text[index...cursor] }
        index = cursor
      elsif "()|?*+~.".include?(char)
        tokens << { type: :symbol, value: char }
        index += 1
      else
        warnings << "skipped unsupported character #{char.inspect}"
        index += 1
      end
    end
    tokens
  end

  def unescape_antlr(text)
    out = +""
    index = 0
    while index < text.length
      char = text[index]
      if char == "\\"
        nxt = text[index + 1]
        out << case nxt
               when "n" then "\n"
               when "r" then "\r"
               when "t" then "\t"
               when "f" then "\f"
               when "b" then "\b"
               when "\\" then "\\"
               when "'" then "'"
               when '"' then '"'
               when "u"
                 hex = text[index + 2, 4]
                 if hex && hex.match?(/\A[0-9a-fA-F]{4}\z/)
                   index += 4
                   [hex.to_i(16)].pack("U")
                 else
                   "u"
                 end
               else
                 nxt.to_s
               end
        index += 2
      else
        out << char
        index += 1
      end
    end
    out
  end

  def set_atoms(raw)
    items = []
    index = 0
    while index < raw.length
      char = raw[index]
      if char == "\\"
        nxt = raw[index + 1]
        code = case nxt
               when "n" then 10
               when "r" then 13
               when "t" then 9
               when "f" then 12
               when "b" then 8
               when "\\" then 92
               when "'" then 39
               when '"' then 34
               when "]" then 93
               when "-" then 45
               when "u"
                 hex = raw[index + 2, 4]
                 if hex && hex.match?(/\A[0-9a-fA-F]{4}\z/)
                   index += 4
                   hex.to_i(16)
                 else
                   117
                 end
               else
                 nxt.to_s.ord
               end
        items << code
        index += 2
      elsif char == "-"
        items << :dash
        index += 1
      else
        items << char.ord
        index += 1
      end
    end
    atoms = []
    index = 0
    while index < items.length
      if index + 2 < items.length && items[index].is_a?(Integer) && items[index + 1] == :dash &&
         items[index + 2].is_a?(Integer)
        low, high = [items[index], items[index + 2]].sort
        atoms << format("%%x%02X-%02X", low, high)
        index += 3
      elsif items[index].is_a?(Integer)
        atoms << format("%%x%02X", items[index])
        index += 1
      else
        index += 1
      end
    end
    atoms
  end

  class BodyParser
    def initialize(tokens, warnings)
      @tokens = tokens
      @position = 0
      @warnings = warnings
    end

    def parse
      node = parse_alt
      raise "unexpected trailing tokens in lexer rule" unless @position >= @tokens.length

      node
    end

    private

    def peek
      @tokens[@position]
    end

    def take
      token = @tokens[@position]
      @position += 1
      token
    end

    def parse_alt
      alternatives = [parse_seq]
      while peek && peek[:type] == :symbol && peek[:value] == "|"
        take
        alternatives << parse_seq
      end
      { kind: :alt, alternatives: alternatives }
    end

    def parse_seq
      items = []
      while peek
        token = peek
        break if token[:type] == :symbol && ["|", ")"].include?(token[:value])

        items << parse_quant
      end
      { kind: :seq, items: items }
    end

    def parse_quant
      atom = parse_atom
      quantifier = nil
      non_greedy = false
      if peek && peek[:type] == :symbol && ["?", "*", "+"].include?(peek[:value])
        quantifier = take[:value]
        if peek && peek[:type] == :symbol && peek[:value] == "?"
          non_greedy = true
          take
        end
      end
      { kind: :quant, atom: atom, quantifier: quantifier, non_greedy: non_greedy }
    end

    def parse_atom
      token = take
      raise "unexpected end of lexer rule body" if token.nil?

      case token[:type]
      when :string
        { kind: :string, value: token[:value] }
      when :set
        { kind: :set, atoms: AntlrLexer.set_atoms(token[:value]) }
      when :ident
        { kind: :ref, name: token[:value] }
      when :symbol
        case token[:value]
        when "."
          { kind: :any }
        when "("
          inner = parse_alt
          close = take
          raise "expected ) in lexer rule" unless close && close[:type] == :symbol && close[:value] == ")"

          { kind: :group, inner: inner }
        when "~"
          { kind: :not, inner: parse_atom }
        else
          raise "unexpected symbol #{token[:value].inspect} in lexer rule"
        end
      end
    end
  end

  def parg_string(value)
    escaped = value.each_char.map do |char|
      case char
      when "\\" then "\\\\"
      when '"' then '\\"'
      when "\n" then "\\n"
      when "\r" then "\\r"
      when "\t" then "\\t"
      else char
      end
    end.join
    "\"#{escaped}\""
  end

  def emit_node(node, warnings)
    case node[:kind]
    when :string
      parg_string(node[:value])
    when :set
      atoms = node[:atoms]
      raise "empty character set" if atoms.empty?

      atoms.length == 1 ? atoms.first : "( #{atoms.join(' / ')} )"
    when :any
      "ANY"
    when :ref
      "r_#{node[:name].downcase}"
    when :group
      emit_alt(node[:inner], warnings)
    when :not
      "( !( #{emit_node(node[:inner], warnings)} ) ANY )"
    when :seq
      emit_seq(node[:items], warnings)
    when :alt
      emit_alt(node, warnings)
    when :quant
      base = emit_node(node[:atom], warnings)
      case node[:quantifier]
      when "?" then "[ #{base} ]"
      when "*" then "*( #{base} )"
      when "+" then "1*( #{base} )"
      else base
      end
    else
      raise "unknown node #{node[:kind]}"
    end
  end

  def emit_alt(node, warnings)
    parts = node[:alternatives].map { |alternative| emit_node(alternative, warnings) }.reject(&:empty?)
    raise "empty lexer rule body" if parts.empty?

    parts.length == 1 ? parts.first : "( #{parts.join(' / ')} )"
  end

  def emit_seq(items, warnings)
    parts = []
    index = 0
    while index < items.length
      quant = items[index]
      if quant[:kind] == :quant && quant[:atom][:kind] == :any && quant[:quantifier] == "*" && quant[:non_greedy]
        following = items[index + 1]
        if following && following[:kind] == :quant && following[:atom][:kind] == :string
          literal = parg_string(following[:atom][:value])
          parts << "*( !( #{literal} ) ANY )"
          index += 1
          next
        else
          warnings << "non-greedy quantifier approximated as greedy"
        end
      end
      parts << emit_node(quant, warnings)
      index += 1
    end
    parts.join(" ")
  end

  def role_for(token_name, mapping)
    mapping[:entries].each do |entry|
      pattern = Regexp.new(entry[:key])
      return entry if pattern.match?(token_name)
    rescue RegexpError
      next
    end
    nil
  end

  def build_report(rules, mapping, roles)
    warnings = []
    token_rules = rules.reject { |rule| rule[:fragment] }
    emitted = {}
    rules.each do |rule|
      body_tokens = tokenize_body(rule[:body], warnings)
      parser = BodyParser.new(body_tokens, warnings)
      ast = parser.parse
      rule[:ast] = ast
      rule[:emitted] = emit_alt(ast, warnings)
    rescue StandardError => e
      warnings << "rule #{rule[:name]}: #{e.message}"
      rule[:error] = e.message
    end

    token_roles = []
    unmapped = []
    token_rules.each do |rule|
      next if rule[:error]

      matched = role_for(rule[:name], mapping)
      role = matched ? matched[:role] : "other"
      unmapped << rule[:name] unless matched
      token_roles << {
        "token" => rule[:name],
        "capture" => "t_#{rule[:name].downcase}",
        "role" => role,
        "modifiers" => matched ? matched[:modifiers] : [],
        "hidden" => rule[:commands][:skip] || rule[:commands][:hidden],
        "commands" => rule[:commands][:names],
      }
    end
    Ecosystem.validate_roles!(token_roles, roles, "antlr tokens")
    {
      "kind" => "semalume.ecosystem-map",
      "schema_version" => "1.0.0",
      "ecosystem" => "antlr",
      "tool" => "grammars/tools/ecosystem/antlr_lexer.rb",
      "mapping" => File.basename(mapping[:path]),
      "tokens" => token_roles,
      "fragments" => rules.select { |rule| rule[:fragment] }.map { |rule| rule[:name] },
      "unmapped_tokens" => unmapped,
      "warnings" => warnings.uniq,
      "deviations" => [
        "ANTLR lexers use longest-match; PARG ordered choice is first-match",
        "semantic actions/predicates are skipped",
        "mode stacks/custom channels are reported but not simulated",
      ],
      "mapped" => token_roles.length - unmapped.length,
      "unmapped" => unmapped.length,
    }
  end

  def emit_parg(source_name, id, rules, warnings)
    lines = []
    lines << "# ANTLR lexer scaffold generated from #{source_name} by tools/ecosystem/antlr_lexer.rb."
    lines << "# Deviation: ANTLR lexers use longest-match; PARG ordered choice is first-match."
    lines << "grammar #{id.split('_').map(&:capitalize).join} version \"1.0.0\" edition 2 {"
    rules.each do |rule|
      next if rule[:error]

      rule_name = "r_#{rule[:name].downcase}"
      if rule[:fragment]
        lines << "  #{rule_name} = ( #{rule[:emitted]} )"
      else
        lines << "  #{rule_name} = ( #{rule[:emitted]} ) as t_#{rule[:name].downcase}"
      end
    end
    token_refs = rules.reject { |rule| rule[:fragment] || rule[:error] }.map { |rule| "r_#{rule[:name].downcase}" }
    lines << "  document = *( #{token_refs.join(' / ')} )"
    lines << "  entry main: document"
    lines << "}"
    lines << ""
    lines.join("\n")
  end

  def emit_smls(id, report)
    lines = []
    lines << "# ANTLR lexer scaffold semantics generated by tools/ecosystem/antlr_lexer.rb."
    lines << "semalume_semantics \"1.0\" language #{id} {"
    lines << "  grammar \"#{id}.parg\" entry \"main\""
    report["tokens"].each do |token|
      lines << "  rule #{token['capture']} -> scope #{token['role']}"
    end
    lines << "}"
    lines << ""
    lines.join("\n")
  end

  def run(options)
    raise "--input PATH is required" unless options[:input]
    raise "--out-dir DIR is required" unless options[:out_dir]

    roles = Ecosystem.vocabulary_roles(options[:vocabulary])
    mapping = Ecosystem.load_mapping(options[:mapping])
    Ecosystem.validate_roles!(mapping[:entries], roles, options[:mapping])
    source = File.basename(options[:input])
    grammar_name = source.sub(/\.[^.]+$/, "")
    id = options[:id] || snake(grammar_name).sub(/_lexer\z/, "")
    rules = parse_rules(File.read(options[:input]))
    raise "no lexer rules found in #{options[:input]}" if rules.empty?

    report = build_report(rules, mapping, roles)
    report["id"] = id
    report["source"] = source
    warnings = report["warnings"]
    parg_text = emit_parg(source, id, rules, warnings)
    smls_text = emit_smls(id, report)

    require "fileutils"
    FileUtils.mkdir_p(options[:out_dir])
    parg_path = File.join(options[:out_dir], "#{id}.parg")
    smls_path = File.join(options[:out_dir], "#{id}.smls")
    report_path = File.join(options[:out_dir], "#{id}.antlr-report.json")
    File.write(parg_path, parg_text)
    File.write(smls_path, smls_text)
    Ecosystem.write_json(report_path, report)
    puts "scaffolded #{source} -> #{parg_path}, #{smls_path} (#{report['tokens'].length} tokens, #{report['unmapped']} unmapped)"
    report
  end

  def main(argv)
    options = parse_args(argv)
    run(options)
    0
  end
end

exit(AntlrLexer.main(ARGV)) if $PROGRAM_NAME == __FILE__
