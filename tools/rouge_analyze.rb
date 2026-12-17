#!/usr/bin/env ruby
# frozen_string_literal: true

# Porting-batch analysis for the Rouge lexer inventory.
#
# Assigns every Rouge lexer to a migration batch and a porting lane, and
# records source-level features (states, transitions, callbacks, regex
# constructs) that guide the port. The analysis reads the installed Rouge
# source; it never modifies it.

require "json"
require "optparse"
require "rouge"

module RougeAnalyze
  DATA_MARKUP = %w[
    apiblueprint bibtex biml conf css csvs digdag dot email hocon html
    ini json json-doc json5 jsonnet markdown mxml opentype_feature_file
    plaintext plist properties sass scss tex toml turtle xml xpath xquery
    yaml
  ].freeze

  DYNAMIC_SCRIPTING = %w[
    actionscript awk batchfile clojure coffeescript common_lisp cython
    elixir erlang gjs groovy gradle hack irb irb_output janet javascript
    julia livescript literate_coffeescript lua matlab mojo moonscript perl
    php powershell python qml r racket ruby scheme sed shell tcl typescript
    tsx jsx gts viml
  ].freeze

  SYSTEMS_COMPILED = %w[
    ada bsl c ceylon cobol cpp crystal csharp cuda d dart dafny eiffel elm
    fsharp fortran go graphql haskell hql idris isabelle java kotlin lean
    literate_haskell nim objective_c objective_cpp ocaml ocl pascal plsql
    pony reasonml rescript rocq scala smalltalk sml sparql sql swift vala
    vb veryl wollok xojo zig
  ].freeze

  TEMPLATES_EMBEDDED = %w[
    eex epp erb haml handlebars jinja jsp lasso liquid mason php smarty
    svelte twig velocity vue
  ].freeze

  FEATURE_PATTERNS = {
    "delegate" => /\bdelegate\b/,
    "mixin" => /\bmixin\b/,
    "push_state" => /\bpush\b/,
    "pop_state" => /\bpop!\b/,
    "goto_state" => /\bgoto\b/,
    "state_switch" => /\bswitch\b/,
    "callback_block" => /(->|lambda\b|proc\b|Proc\.new)/,
    "dynamic_send" => /\b(send|public_send|instance_eval|class_eval|define_method)\b/,
    "instance_variable" => /@\w+/,
    "detect_hook" => /def\s+self\.detect\?/,
    "lookahead" => /\(\?[=!]/,
    "lookbehind" => /\(\?<[=!]/,
    "backreference" => /\\[1-9]|\\k</,
    "named_capture" => /\(\?<\w+/,
    "heredoc_rule" => /<<[-~]?\w+/,
    "regex_interpolation" => /#\{/,
  }.freeze

  module_function

  def batch_for(tag, superclass)
    return "templates-embedded" if TEMPLATES_EMBEDDED.include?(tag)
    return "data-markup" if DATA_MARKUP.include?(tag)
    return "dynamic-scripting" if DYNAMIC_SCRIPTING.include?(tag)
    return "systems-compiled" if SYSTEMS_COMPILED.include?(tag)
    return "templates-embedded" if superclass == "Rouge::TemplateLexer"

    "long-tail"
  end

  def source_location(lexer)
    location = Object.const_source_location(lexer.name.to_s)
    return nil unless location

    { "path" => location[0], "line" => location[1] }
  rescue NameError
    nil
  end

  def state_names(lexer)
    return [] unless lexer.respond_to?(:state_definitions)

    lexer.state_definitions.keys.map(&:to_s).sort
  rescue StandardError
    []
  end

  def features(source)
    FEATURE_PATTERNS.each_with_object({}) do |(name, pattern), out|
      out[name] = source.scan(pattern).size
    end
  end

  def analyze(lexer)
    location = source_location(lexer)
    source = location && File.file?(location["path"]) ? File.read(location["path"]) : ""
    tag = lexer.tag.to_s
    superclass = lexer.superclass.name.to_s
    feature_counts = features(source)
    flagged = feature_counts.select { |_name, count| count.positive? }.keys
    states = state_names(lexer)

    lane =
      if superclass == "Rouge::RegexLexer"
        dynamic = %w[callback_block dynamic_send instance_variable delegate mixin].any? do |name|
          feature_counts[name].positive?
        end
        dynamic ? "B" : "A"
      else
        "C"
      end

    {
      "tag" => tag,
      "class_name" => lexer.name.to_s,
      "superclass" => superclass,
      "batch" => batch_for(tag, superclass),
      "lane" => lane,
      "source_path" => location && location["path"],
      "source_line" => location && location["line"],
      "states" => states,
      "state_count" => states.size,
      "features" => feature_counts,
      "flagged_features" => flagged,
    }
  end

  def all_analyses
    Rouge::Lexer.all.sort_by { |lexer| lexer.tag.to_s }.map { |lexer| analyze(lexer) }
  end

  def batch_tsv(analyses)
    header = %w[tag class_name batch lane superclass state_count flagged_features source_file]
    lines = [header.join("\t")]
    analyses.each do |row|
      lines << [
        row["tag"],
        row["class_name"],
        row["batch"],
        row["lane"],
        row["superclass"],
        row["state_count"],
        row["flagged_features"].join(","),
        row["source_path"] || "",
      ].join("\t")
    end
    lines.join("\n") + "\n"
  end

  def summary_tsv(analyses)
    header = %w[batch lane count]
    counts = analyses.group_by { |row| [row["batch"], row["lane"]] }
                     .map { |(batch, lane), rows| [batch, lane, rows.size] }
                     .sort
    lines = [header.join("\t")]
    counts.each { |batch, lane, count| lines << [batch, lane, count].join("\t") }
    lines.join("\n") + "\n"
  end

  def main(argv)
    options = { out_dir: nil, batches: nil, summary: nil }
    OptionParser.new do |parser|
      parser.on("--out-dir DIR") { |value| options[:out_dir] = value }
      parser.on("--batches PATH") { |value| options[:batches] = value }
      parser.on("--summary PATH") { |value| options[:summary] = value }
      parser.on("-h", "--help") do
        warn "usage: rouge_analyze.rb [--out-dir DIR] [--batches PATH] [--summary PATH]"
        exit 0
      end
    end.parse!(argv)

    analyses = all_analyses
    if options[:out_dir]
      require "fileutils"
      FileUtils.mkdir_p(options[:out_dir])
      analyses.each do |row|
        File.write(File.join(options[:out_dir], "#{row['tag']}.json"),
                   JSON.pretty_generate(row) + "\n")
      end
      File.write(File.join(options[:out_dir], "summary.json"),
                 JSON.pretty_generate(analyses) + "\n")
    end
    File.write(options[:batches], batch_tsv(analyses)) if options[:batches]
    File.write(options[:summary], summary_tsv(analyses)) if options[:summary]
    $stdout.write(summary_tsv(analyses)) unless options[:batches] || options[:summary] || options[:out_dir]
  end
end

RougeAnalyze.main(ARGV) if $PROGRAM_NAME == __FILE__
