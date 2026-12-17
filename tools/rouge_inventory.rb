#!/usr/bin/env ruby
# frozen_string_literal: true

# Regenerates the Rouge reference inventory from the installed Rouge gem:
# lexer metadata rows, theme rows, the token taxonomy, and a pinned-provenance
# record. Output is deterministic; existing status/notes columns can be
# preserved when regenerating a ledger.

require "digest"
require "json"
require "optparse"
require "rouge"

module RougeInventory
  module_function

  def lexer_rows
    Rouge::Lexer.all.sort_by { |lexer| [lexer.tag.to_s, lexer.name.to_s] }.map do |lexer|
      {
        class_name: lexer.name.to_s,
        superclass: lexer.superclass.name.to_s,
        tag: lexer.tag.to_s,
        title: lexer.title.to_s,
        aliases: Array(lexer.aliases).join(","),
        filenames: Array(lexer.filenames).join("|"),
        mimetypes: Array(lexer.mimetypes).join(","),
      }
    end
  end

  def theme_rows
    Rouge::Themes.constants.map do |const|
      theme = Rouge::Themes.const_get(const)
      theme_name = theme.name.to_s
      {
        class_name: theme_name,
        constant: const.to_s,
        rouge_name: theme_name,
        ruby_class: theme.to_s,
      }
    end.sort_by { |row| row[:rouge_name] }
  end

  def token_rows
    rows = []
    Rouge::Token.each_token do |token|
      rows << [token.qualname.to_s, token.shortname.to_s, token.name.to_s]
    end
    rows.sort_by { |qualname, _short, _name| qualname }
  end

  def tsv_field(value)
    value.nil? || value.empty? ? '""' : value
  end

  def read_ledger_status(path, key_column, status_column, notes_column = nil)
    table = {}
    return table unless path && File.file?(path)

    lines = File.readlines(path, chomp: true)
    header = lines.shift&.split("\t")
    return table unless header

    lines.each do |line|
      next if line.empty?

      fields = line.split("\t", -1)
      key = fields[header.index(key_column)]
      next if key.nil?

      entry = { status: fields[header.index(status_column)] }
      entry[:notes] = fields[header.index(notes_column)] if notes_column
      table[key] = entry
    end
    table
  end

  def emit_lexer_ledger(existing = nil)
    prior = read_ledger_status(existing, "class_name", "status", "notes")
    header = %w[class_name superclass tag title aliases filenames mimetypes status notes]
    lines = [header.join("\t")]
    lexer_rows.each do |row|
      old = prior[row[:class_name]] || { status: "pending", notes: '""' }
      fields = [
        tsv_field(row[:class_name]),
        tsv_field(row[:superclass]),
        tsv_field(row[:tag]),
        tsv_field(row[:title]),
        tsv_field(row[:aliases]),
        tsv_field(row[:filenames]),
        tsv_field(row[:mimetypes]),
        tsv_field(old[:status]),
        tsv_field(old[:notes]),
      ]
      lines << fields.join("\t")
    end
    lines.join("\n") + "\n"
  end

  def emit_theme_ledger(existing = nil)
    prior = read_ledger_status(existing, "rouge_name", "status")
    header = %w[class_name constant rouge_name status]
    lines = [header.join("\t")]
    theme_rows.each do |row|
      old = prior[row[:rouge_name]] || { status: "pending" }
      fields = [
        tsv_field(row[:class_name]),
        tsv_field(row[:constant]),
        tsv_field(row[:rouge_name]),
        tsv_field(old[:status]),
      ]
      lines << fields.join("\t")
    end
    lines.join("\n") + "\n"
  end

  def emit_token_taxonomy
    lines = ["qualname\tshortname\tname"]
    token_rows.each do |qualname, short, name|
      lines << [qualname, short, name].join("\t")
    end
    lines.join("\n") + "\n"
  end

  def gem_tree_sha256(root)
    files = Dir.glob(File.join(root, "**", "*"), File::FNM_DOTMATCH)
               .select { |path| File.file?(path) }
               .sort
    digest = Digest::SHA256.new
    files.each do |path|
      rel = path.delete_prefix(root + File::SEPARATOR)
      digest.update(rel)
      digest.update("\0")
      digest.update(File.binread(path))
      digest.update("\0")
    end
    digest.hexdigest
  end

  def gem_file_sha256(version)
    cache = Gem.dir
    candidates = Dir.glob(File.join(cache, "cache", "rouge-#{version}.gem"))
    candidates.first && Digest::SHA256.file(candidates.first).hexdigest
  end

  def pin_record
    spec = Gem::Specification.find_by_name("rouge")
    version = spec.version.to_s
    gem_dir = spec.full_gem_path
    license_path = File.join(gem_dir, "LICENSE")
    {
      "kind" => "semalume.rouge-pin",
      "upstream" => "rouge",
      "version" => version,
      "homepage" => spec.homepage.to_s,
      "authors" => Array(spec.authors),
      "licenses" => Array(spec.licenses),
      "gem_full_name" => spec.full_name,
      "gem_dir" => gem_dir,
      "gem_tree_sha256" => gem_tree_sha256(gem_dir),
      "gem_file_sha256" => gem_file_sha256(version),
      "license_file" => "LICENSE",
      "license_sha256" => File.file?(license_path) ? Digest::SHA256.file(license_path).hexdigest : nil,
      "pygments_notice" => File.file?(license_path) && File.read(license_path).include?("pygments/LICENSE"),
      "counts" => {
        "lexers" => Rouge::Lexer.all.size,
        "theme_classes" => Rouge::Themes.constants.size,
        "registered_themes" => Rouge::Theme.registry.size,
        "token_types" => token_rows.size,
      },
      "extraction" => {
        "rouge_version_loaded" => Rouge.version.to_s,
        "lexer_api" => "Rouge::Lexer.all",
        "theme_api" => "Rouge::Themes.constants",
        "token_api" => "Rouge::Token.each_token",
        "ruby" => RUBY_VERSION,
      },
    }
  end

  def main(argv)
    command = argv.shift
    options = { existing: nil, output: nil }
    OptionParser.new do |parser|
      parser.on("--existing PATH") { |value| options[:existing] = value }
      parser.on("-o", "--output PATH") { |value| options[:output] = value }
    end.parse!(argv)

    output =
      case command
      when "lexers"
        emit_lexer_ledger(options[:existing])
      when "themes"
        emit_theme_ledger(options[:existing])
      when "tokens"
        emit_token_taxonomy
      when "pin"
        JSON.pretty_generate(pin_record) + "\n"
      else
        warn "usage: rouge_inventory.rb {lexers|themes|tokens|pin} [--existing PATH] [-o PATH]"
        exit 64
      end

    if options[:output]
      File.write(options[:output], output)
    else
      $stdout.write(output)
    end
  end
end

RougeInventory.main(ARGV) if $PROGRAM_NAME == __FILE__
