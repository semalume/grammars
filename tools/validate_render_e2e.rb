#!/usr/bin/env ruby
# frozen_string_literal: true

# End-to-end lexer + theme validation: renders each golden corpus case with
# BOTH Rouge (lexer + CSSTheme) and Semalume (sealed artifacts + .smlt),
# parses the emitted HTML and CSS for each side, and compares the effective
# visual style (color/background/bold/italic/underline) of every source
# character. The two pipelines have different source tokens and class names;
# comparing the rendered style per character proves the output is equivalent
# regardless of the internal architecture.
#
# Usage:
#   validate_render_e2e.rb --themes-dir PATH --semalume-bin PATH \
#     [--languages-dir PATH] [--vocabulary PATH] [--mapping PATH] \
#     [--language LANG[,LANG]] [--theme ID[,ID]] [--receipt PATH]

require "json"
require "open3"
require "optparse"
require "rouge"
require "tempfile"

module RenderE2E
  module_function

  STYLE_KEYS = %w[foreground background bold italic underline].freeze

  def decode_entities(text)
    text.gsub(/&(?:#x([0-9a-fA-F]+)|#(\d+)|(amp|lt|gt|quot|apos|nbsp));/) do
      if Regexp.last_match(1)
        [Regexp.last_match(1).to_i(16)].pack("U")
      elsif Regexp.last_match(2)
        [Regexp.last_match(2).to_i].pack("U")
      else
        { "amp" => "&", "lt" => "<", "gt" => ">", "quot" => '"', "apos" => "'", "nbsp" => " " }
          .fetch(Regexp.last_match(3))
      end
    end
  end

  # Returns [[char, [cumulative classes]], ...]
  def parse_html(html)
    chars = []
    stack = [[]]
    index = 0
    while index < html.length
      if html[index] == "<"
        close = html.index(">", index)
        raise "unterminated HTML tag in rendered output" unless close

        tag = html[index..close]
        if tag.start_with?("</")
          stack.pop if stack.size > 1
        elsif tag.match?(/\A<span\b/i)
          classes = tag[/class="([^"]*)"/, 1].to_s.split
          stack.push(stack.last + classes)
        end
        index = close + 1
      else
        close = html.index("<", index) || html.length
        decode_entities(html[index...close]).each_char do |character|
          chars << [character, stack.last.dup]
        end
        index = close
      end
    end
    chars
  end

  def normalize_color(value)
    text = value.to_s.strip.downcase
    return text unless text.match?(/\A#[0-9a-f]{3}\z/)

    "##{text[1] * 2}#{text[2] * 2}#{text[3] * 2}"
  end

  def parse_declarations(body)
    style = {}
    body.split(";").each do |declaration|
      property, value = declaration.split(":", 2)
      next if value.nil?

      property = property.strip
      value = value.strip
      case property
      when "color"
        style["foreground"] = normalize_color(value)
      when "background-color", "background"
        if value == "transparent"
          style.delete("background")
        else
          style["background"] = normalize_color(value)
        end
      when "font-weight"
        style["bold"] = true if value.match?(/bold|[6-9]00/)
      when "font-style"
        style["italic"] = true if value == "italic" || value == "oblique"
      when "text-decoration"
        style["underline"] = true if value.include?("underline")
      end
    end
    style
  end

  # Maps a CSS class name to its declared style. Returns [class_map, root_style].
  def parse_css(css)
    class_map = {}
    root = {}
    css.scan(/([^{}]+)\{([^{}]*)\}/m).each do |selectors, body|
      style = parse_declarations(body)
      selectors.split(",").each do |selector|
        classes = selector.scan(/\.([A-Za-z0-9_-]+)/).flatten
        next if classes.empty?

        if classes.length == 1 && %w[highlight sl-root].include?(classes.first)
          root.merge!(style)
        else
          klass = classes.last
          class_map[klass] = (class_map[klass] || {}).merge(style)
        end
      end
    end
    [class_map, root]
  end

  def normalize_style(style)
    {
      "foreground" => style["foreground"],
      "background" => style["background"],
      "bold" => style["bold"] ? true : false,
      "italic" => style["italic"] ? true : false,
      "underline" => style["underline"] ? true : false,
    }
  end

  def effective_styles(chars, class_map, root_style)
    chars.map do |_character, classes|
      style = root_style.dup
      classes.each do |klass|
        declaration = class_map[klass]
        style.merge!(declaration) if declaration
      end
      normalize_style(style)
    end
  end

  def run_capture(*args)
    stdout, stderr, status = Open3.capture3(*args)
    unless status.success?
      raise "command failed (#{status.exitstatus}): #{args.join(' ')}\n#{stderr}"
    end

    stdout
  end

  def semalume_html(bin, grammar, classification, theme_path, input)
    Tempfile.create(["semalume-e2e", ".txt"]) do |file|
      file.binmode
      file.write(input)
      file.flush
      run_capture(bin, "render-html", "--grammar", grammar, "--classification", classification,
                  "--theme", theme_path, "--input", file.path)
    end
  end

  def semalume_css(bin, theme_path, vocabulary)
    run_capture(bin, "css", "--theme", theme_path, "--vocabulary", vocabulary)
  end

  def rouge_html(lexer, input)
    Rouge::Formatters::HTML.new.format(lexer.lex(input))
  end

  def rouge_css(theme_id)
    theme = Rouge::Theme.registry.fetch(theme_id)
    theme.render(scope: ".highlight")
  end

  def compare_case(input, rouge_chars, semalume_chars)
    # Browser/HTML rendering normalizes CRLF line endings; compare the
    # visible characters with CR stripped so the lossless Semalume stream
    # (which preserves CR) aligns with Rouge's line-normalized output.
    normalized_input = input.delete("\r")
    rouge_text = rouge_chars.map(&:first).join.delete("\r")
    semalume_text = semalume_chars.map(&:first).join.delete("\r")
    return [{ kind: "text-mismatch", detail: "rendered text differs from input" }] unless rouge_text == normalized_input && semalume_text == normalized_input

    rouge_chars = rouge_chars.reject { |entry| entry[0] == "\r" }
    semalume_chars = semalume_chars.reject { |entry| entry[0] == "\r" }
    mismatches = []
    index = 0
    while index < rouge_chars.length
      rouge_char = rouge_chars[index]
      semalume_char = semalume_chars[index]
      if rouge_char[0] != semalume_char[0]
        mismatches << { kind: "char-mismatch", index: index }
        index += 1
        next
      end
      rouge_style = rouge_style_at(rouge_chars, index)
      semalume_style = semalume_style_at(semalume_chars, index)
      if rouge_style != semalume_style
        start = index
        index += 1
        while index < rouge_chars.length &&
              rouge_style_at(rouge_chars, index) != semalume_style_at(semalume_chars, index) &&
              rouge_chars[index][0] == semalume_chars[index][0]
          index += 1
        end
        mismatches << {
          kind: "style-mismatch",
          start: start,
          finish: index,
          text: rouge_chars[start...index].map(&:first).join,
          rouge: rouge_style,
          semalume: semalume_style,
        }
      else
        index += 1
      end
    end
    mismatches
  end

  def rouge_style_at(chars, index)
    chars[index][2]
  end

  def semalume_style_at(chars, index)
    chars[index][2]
  end

  def attach_styles(chars, class_map, root_style)
    styles = effective_styles(chars, class_map, root_style)
    chars.each_with_index.map { |(character, classes), index| [character, classes, styles[index]] }
  end

  def main(argv)
    options = {
      languages_dir: File.expand_path("../languages", __dir__),
      build_dir: File.expand_path("../../build/artifacts/languages", __dir__),
      vocabulary: File.expand_path("../vocabulary/semalume-vocabulary.json", __dir__),
    }
    OptionParser.new do |parser|
      parser.on("--languages-dir DIR") { |value| options[:languages_dir] = value }
      parser.on("--build-dir DIR") { |value| options[:build_dir] = value }
      parser.on("--themes-dir DIR") { |value| options[:themes_dir] = value }
      parser.on("--vocabulary PATH") { |value| options[:vocabulary] = value }
      parser.on("--mapping PATH") { |value| options[:mapping] = value }
      parser.on("--semalume-bin PATH") { |value| options[:semalume_bin] = value }
      parser.on("--language LANG") { |value| options[:languages] = value.split(",") }
      parser.on("--theme ID") { |value| options[:themes] = value.split(",") }
      parser.on("--receipt PATH") { |value| options[:receipt] = value }
      parser.on("--max-report N", Integer) { |value| options[:max_report] = value }
    end.parse!(argv)
    raise "--themes-dir is required" unless options[:themes_dir]
    raise "--semalume-bin is required" unless options[:semalume_bin]

    languages = options[:languages] ||
                Dir.children(options[:languages_dir]).sort.select do |entry|
                  File.file?(File.join(options[:languages_dir], entry, "corpus", "corpus.json"))
                end
    themes = options[:themes] || Dir.glob(File.join(options[:themes_dir], "themes", "*.smlt.json"))
                   .map { |path| File.basename(path).sub(/\.smlt\.json\z/, "") }
                   .select { |theme_id| Rouge::Theme.registry.key?(theme_id) }.sort
    max_report = options[:max_report] || 10

    css_cache = {}
    theme_styles = themes.to_h do |theme_id|
      theme_path = File.join(options[:themes_dir], "themes", "#{theme_id}.smlt.json")
      semalume_map, semalume_root = parse_css(semalume_css(options[:semalume_bin], theme_path, options[:vocabulary]))
      rouge_map, rouge_root = parse_css(rouge_css(theme_id))
      css_cache[theme_id] = [semalume_map, semalume_root, rouge_map, rouge_root, theme_path]
      [theme_id, css_cache[theme_id]]
    end

    receipt = {
      "kind" => "semalume.render-e2e-receipt",
      "schema_version" => "1.0.0",
      "tool" => "grammars/tools/validate_render_e2e.rb",
      "rouge_version" => Rouge.version,
      "languages" => {},
      "totals" => { "cases" => 0, "theme_runs" => 0, "chars" => 0, "mismatched_chars" => 0,
                    "mismatch_runs" => 0, "recovery_mismatched_chars" => 0,
                    "recovery_mismatch_runs" => 0, "intentional_mismatched_chars" => 0,
                    "intentional_mismatch_runs" => 0 },
    }
    failures = 0

    languages.each do |language|
      language_dir = File.join(options[:languages_dir], language)
      corpus_path = File.join(language_dir, "corpus", "corpus.json")
      grammar_path = File.join(options[:build_dir], language, "#{language}.parg.json")
      classification_path = File.join(options[:build_dir], language, "#{language}.smls.json")
      next unless File.file?(corpus_path) && File.file?(grammar_path) && File.file?(classification_path)

      manifest_path = File.join(language_dir, "manifest.json")
      upstream_tag = File.file?(manifest_path) ? JSON.parse(File.read(manifest_path)).dig("provenance", "upstream_tag") : nil
      lexer = Rouge::Lexer.find(upstream_tag || language)
      raise "no Rouge lexer for language #{language.inspect}" unless lexer

      corpus = JSON.parse(File.read(corpus_path))
      differences_path = File.join(language_dir, "intentional-differences.json")
      intentional_differences =
        File.file?(differences_path) ? JSON.parse(File.read(differences_path)).fetch("differences", []) : []
      language_receipt = { "cases" => {}, "themes" => {} }
      receipt["languages"][language] = language_receipt

      corpus["cases"].each do |test_case|
        input = test_case.fetch("input")
        recovery_case = Array(test_case["tags"]).include?("recovery")
        receipt["totals"]["cases"] += 1
        theme_styles.each do |theme_id, (semalume_map, semalume_root, rouge_map, rouge_root, theme_path)|
          receipt["totals"]["theme_runs"] += 1
          rouge_chars = attach_styles(parse_html(rouge_html(lexer, input)), rouge_map, rouge_root)
          semalume_html_output = semalume_html(options[:semalume_bin], grammar_path, classification_path, theme_path, input)
          semalume_chars = attach_styles(parse_html(semalume_html_output), semalume_map, semalume_root)
          mismatches = compare_case(input, rouge_chars, semalume_chars)
          receipt["totals"]["chars"] += rouge_chars.length
          language_receipt["themes"][theme_id] ||= { "cases" => 0, "mismatches" => 0 }
          language_receipt["themes"][theme_id]["cases"] += 1
          next if mismatches.empty?

          if recovery_case
            # Malformed input: Rouge keeps tokenizing with best-effort regex
            # states; Semalume marks uncovered spans as invalid/recovered.
            # Both are deterministic; the difference is architectural and is
            # recorded as an intentional recovery difference.
            mismatch_chars = mismatches.sum { |entry| entry[:kind] == "style-mismatch" ? entry[:finish] - entry[:start] : 1 }
            receipt["totals"]["recovery_mismatched_chars"] += mismatch_chars
            receipt["totals"]["recovery_mismatch_runs"] += mismatches.length
            language_receipt["recovery_differences"] ||= {}
            language_receipt["recovery_differences"][test_case["name"]] ||= {}
            language_receipt["recovery_differences"][test_case["name"]][theme_id] = mismatches.first(max_report)
            next
          end

          intentional, real = mismatches.partition do |mismatch|
            mismatch[:kind] == "style-mismatch" && intentional_differences.any? do |difference|
              (difference["case"].nil? || difference["case"] == test_case["name"]) &&
                (difference["text"].nil? || difference["text"] == mismatch[:text]) &&
                (difference["themes"].nil? || difference["themes"].include?(theme_id))
            end
          end
          unless intentional.empty?
            receipt["totals"]["intentional_mismatched_chars"] += intentional.sum { |entry| entry[:finish] - entry[:start] }
            receipt["totals"]["intentional_mismatch_runs"] += intentional.length
            language_receipt["intentional_differences"] ||= {}
            language_receipt["intentional_differences"][test_case["name"]] ||= {}
            language_receipt["intentional_differences"][test_case["name"]][theme_id] = intentional.first(max_report)
          end
          next if real.empty?

          mismatch_chars = real.sum { |entry| entry[:kind] == "style-mismatch" ? entry[:finish] - entry[:start] : 1 }
          receipt["totals"]["mismatched_chars"] += mismatch_chars
          receipt["totals"]["mismatch_runs"] += real.length
          language_receipt["themes"][theme_id]["mismatches"] += mismatch_chars
          failures += 1
          language_receipt["cases"][test_case["name"]] ||= {}
          language_receipt["cases"][test_case["name"]][theme_id] = real.first(max_report)
          real.first(2).each do |mismatch|
            if mismatch[:kind] == "style-mismatch"
              warn "[#{language}/#{test_case['name']}/#{theme_id}] style differs at chars #{mismatch[:start]}..#{mismatch[:finish]} #{mismatch[:text].inspect}: rouge=#{mismatch[:rouge]} semalume=#{mismatch[:semalume]}"
            else
              warn "[#{language}/#{test_case['name']}/#{theme_id}] #{mismatch}"
            end
          end
        end
      end
    end

    if options[:receipt]
      File.write(options[:receipt], JSON.pretty_generate(receipt) + "\n")
      warn "receipt written: #{options[:receipt]}"
    end
    puts JSON.generate(receipt["totals"])
    exit(failures.zero? ? 0 : 1)
  end
end

RenderE2E.main(ARGV) if $PROGRAM_NAME == __FILE__
