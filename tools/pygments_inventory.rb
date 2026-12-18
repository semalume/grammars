#!/usr/bin/env ruby
# frozen_string_literal: true

# Regenerates the Pygments reference inventory from the installed Pygments
# package: lexer metadata rows, a coverage column indicating whether a
# Semalume language already claims one of the lexer's aliases, and a pinned
# provenance record. Output is deterministic; existing status/notes columns
# can be preserved when regenerating a ledger.

require "digest"
require "json"
require "open3"
require "optparse"

module PygmentsInventory
  PYGEN_DUMP = <<~'PY'
    import inspect, importlib, json, pygments
    from pygments.lexers import get_all_lexers
    from pygments.lexers._mapping import LEXERS

    by_key = {}
    for cls_name, (mod_name, name, aliases, filenames, mimetypes) in LEXERS.items():
        by_key[(name, tuple(aliases), tuple(filenames), tuple(mimetypes))] = (mod_name, cls_name)

    rows = []
    for name, aliases, filenames, mimetypes in get_all_lexers():
        cls = None
        try:
            mod_name, cls_name = by_key[(name, tuple(aliases), tuple(filenames), tuple(mimetypes))]
            cls = getattr(importlib.import_module(mod_name), cls_name)
        except Exception:
            pass
        superclass = ""
        module = ""
        source_file = ""
        state_count = 0
        rule_count = 0
        features = []
        if cls is not None:
            superclass = cls.__mro__[1].__module__ + "." + cls.__mro__[1].__name__ if len(cls.__mro__) > 1 else ""
            module = cls.__module__
            try:
                source_file = inspect.getsourcefile(cls) or ""
                marker = "/pygments/"
                idx = source_file.find(marker)
                if idx >= 0:
                    source_file = "pygments/" + source_file[idx + len(marker):]
            except Exception:
                source_file = ""
            try:
                src = inspect.getsource(cls)
            except Exception:
                src = ""
            tokens = getattr(cls, "tokens", None)
            if isinstance(tokens, dict):
                state_count = len(tokens)
                for rules in tokens.values():
                    if isinstance(rules, (list, tuple)):
                        rule_count += len(rules)
            for flag, needle in [
                ("bygroups", "bygroups"),
                ("using", "using("),
                ("include", "include("),
                ("callback", "def "),
                ("states_delegate", "delegate"),
                ("priority", "Priority"),
            ]:
                if needle in src:
                    features.append(flag)
        rows.append({
            "class_name": (module + "." + cls.__name__) if cls is not None else name,
            "superclass": superclass,
            "name": name,
            "aliases": aliases,
            "filenames": filenames,
            "mimetypes": mimetypes,
            "module": module,
            "source_file": source_file,
            "state_count": state_count,
            "rule_count": rule_count,
            "features": features,
        })
    rows.sort(key=lambda row: (row["class_name"], row["name"]))
    print(json.dumps({"version": pygments.__version__, "lexers": rows}))
  PY

  module_function

  def tsv_field(value)
    value.nil? || value.to_s.empty? ? '""' : value.to_s
  end

  def load_language_aliases(dir)
    aliases = {}
    Dir.glob(File.join(dir, "*", "manifest.json")).sort.each do |path|
      manifest = JSON.parse(File.read(path))
      lang = manifest["id"].to_s
      next if lang.empty?

      aliases[lang.downcase] = lang
      Array(manifest["aliases"]).each { |al| aliases[al.to_s.downcase] = lang }
    end
    aliases
  end

  def read_prior(path, key_column, status_column, notes_column)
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

      table[key] = {
        status: fields[header.index(status_column)],
        notes: notes_column ? fields[header.index(notes_column)] : nil,
        language: header.index("language") ? fields[header.index("language")] : nil,
      }
    end
    table
  end

  def dump
    stdout, stderr, status = Open3.capture3("python3", "-c", PYGEN_DUMP)
    raise "pygments dump failed: #{stderr}" unless status.success?

    JSON.parse(stdout)
  end

  def lexer_ledger(dump, aliases, existing)
    prior = read_prior(existing, "class_name", "status", "notes")
    header = %w[class_name module name aliases filenames mimetypes source_file state_count rule_count features language status notes]
    lines = [header.join("\t")]
    dump["lexers"].each do |row|
      hit = row["aliases"].map { |al| aliases[al.to_s.downcase] }.compact.first
      old = prior[row["class_name"]] || {}
      status = old[:status] || (hit ? "covered" : "pending")
      language = old[:language] || hit || ""
      fields = [
        row["class_name"],
        row["module"],
        row["name"],
        Array(row["aliases"]).join(","),
        Array(row["filenames"]).join("|"),
        Array(row["mimetypes"]).join(","),
        row["source_file"],
        row["state_count"],
        row["rule_count"],
        Array(row["features"]).join(","),
        language,
        status,
        old[:notes] || '""',
      ]
      lines << fields.map { |f| tsv_field(f) }.join("\t")
    end
    lines.join("\n") + "\n"
  end

  def pin_record(dump)
    {
      "kind" => "semalume.pygments-pin",
      "upstream" => "pygments",
      "version" => dump["version"],
      "counts" => {
        "lexers" => dump["lexers"].size,
      },
      "extraction" => {
        "api" => "pygments.lexers.get_all_lexers",
        "python" => `python3 -c 'import platform; print(platform.python_version())'`.strip,
      },
    }
  end

  def main(argv)
    command = argv.shift
    options = { existing: nil, output: nil, languages_dir: File.expand_path("../languages", __dir__) }
    OptionParser.new do |parser|
      parser.on("--existing PATH") { |value| options[:existing] = value }
      parser.on("--languages-dir DIR") { |value| options[:languages_dir] = value }
      parser.on("-o", "--output PATH") { |value| options[:output] = value }
    end.parse!(argv)

    data = dump
    output =
      case command
      when "lexers"
        lexer_ledger(data, load_language_aliases(options[:languages_dir]), options[:existing])
      when "pin"
        JSON.pretty_generate(pin_record(data)) + "\n"
      else
        warn "usage: pygments_inventory.rb {lexers|pin} [--existing PATH] [--languages-dir DIR] [-o PATH]"
        exit 64
      end

    if options[:output]
      File.write(options[:output], output)
    else
      $stdout.write(output)
    end
  end
end

PygmentsInventory.main(ARGV) if $PROGRAM_NAME == __FILE__
