# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "open3"

# Shared helpers for the Semalume <-> parsanol/grammars SSOT pointer.
module ParsanolGrammars
  REPOSITORY = "parsanol/grammars"
  MAPPING_PATH = "mapping/parsanol-grammars.json"
  TARGET_SEGMENTS = %w[
    java cpp cpp14 csharp python python3 go dart javascript typescript
    csharpsharwell python2 js swift c rust ruby golang
  ].freeze

  # Curated primary deep grammar for languages with several candidate units.
  # nil = no canonical deep unit yet (keep the lite tokenizer only).
  PRIMARY_OVERRIDES = {
    "ada" => "ada_ada2022",
    "antlr" => "antlr_antlr4",
    "cobol" => "cobol85_cobol85",
    "cpp" => "cpp_cpp23",
    "csharp" => "csharp_v15",
    "eiffel" => "eiffel_eiffel",
    "fortran" => "fortran_fortran90",
    "gas" => nil,
    "glsl" => "glsl_glsl",
    "java" => "java_java",
    "javascript" => "javascript_javascript",
    "kotlin" => "kotlin_kotlin",
    "lua" => "lua_antlr",
    "mysql" => "sql_mysql_Oracle",
    "objective_c" => "objc",
    "objective_cpp" => "objc",
    "ocl" => "ocl_ocl",
    "protobuf" => "protobuf_protobuf3",
    "ptx" => "asm_ptx_ptx-isa-2.1",
    "python" => "python_python3",
    "python2" => "python_python2",
    "qbasic" => "basic_fullbasic",
    "r" => "r",
    "scala" => "scala_scala3",
    "smalltalk" => "smalltalk",
    "sql" => "sql_postgresql",
    "swift" => "swift_swift5",
    "systemverilog" => "verilog_systemverilog_systemverilog",
    "turtle" => "turtle",
    "verilog" => "verilog_verilog_verilog",
    "vhdl" => "vhdl_vhdl",
    "xpath" => "xpath_xpath31",
  }.freeze

  # Languages whose lite grammar is a tailored projection derived from the
  # canonical deep grammar with `semalume-rs tailor` (tracked as a derived
  # source in languages/<id>/<id>.parg; not materialized from the lite tier).
  TAILORED_LANGUAGES = %w[abnf antlr bibtex bicep blueprint bnf brainfuck bsl capnp clojure cmake common_lisp dot ebnf fluent fsharp go graphql groovy http java javascript json json5 julia kql ladl limbo lua make markdown matlab mf2 miniscript ocaml perl postscript powershell protobuf prolog promql properties r redcode rego restructuredtext rust scala shell sieve smalltalk snobol spice supercollider swift tcl terraform thrift tnt typescript yaml zone dart zig scss python c elixir ini toml kotlin verilog php xml css objective_c ruby nasm vhdl html cpp haskell systemverilog csharp sql].freeze

  module_function

  def normalize(name)
    name.to_s.downcase.gsub(/[^a-z0-9]/, "")
  end

  def sha256_file(path)
    "sha256:#{Digest::SHA256.hexdigest(File.binread(path))}"
  end

  # Case-sensitive file test: File.file? follows the platform's case
  # sensitivity, so a mapping path with the wrong casing passes on macOS and
  # fails on Linux CI. Compare against the directory listing instead.
  def exact_file?(path)
    dir = File.dirname(path)
    return false unless File.directory?(dir)

    Dir.children(dir).include?(File.basename(path))
  end

  def language_dirs(root)
    Dir.children(File.join(root, "languages")).sort.select do |id|
      File.file?(File.join(root, "languages", id, "manifest.json"))
    end
  end

  def load_manifests(root)
    language_dirs(root).to_h do |id|
      [id, JSON.parse(File.read(File.join(root, "languages", id, "manifest.json")))]
    end
  end

  def load_mapping(root)
    path = File.join(root, MAPPING_PATH)
    JSON.parse(File.read(path))
  end

  def git_head(parsanol_root)
    out, status = Open3.capture2("git", "-C", parsanol_root, "rev-parse", "HEAD")
    status.success? ? out.strip : nil
  rescue StandardError
    nil
  end

  def run_git(dir, *args)
    out, status = Open3.capture2e("git", "-C", dir, *args)
    raise "git #{args.join(' ')} failed in #{dir}: #{out.strip}" unless status.success?

    out
  end

  # Fetch the pinned parsanol/grammars commit into dir (creating a shallow
  # checkout when absent or moving an existing checkout to the pin).
  def ensure_pinned_checkout(dir, commit, repository: REPOSITORY)
    dir = File.expand_path(dir)
    if File.directory?(File.join(dir, ".git"))
      head = git_head(dir)
      return dir if head == commit
    else
      FileUtils.mkdir_p(dir)
      run_git(dir, "init", "-q")
    end
    remotes = run_git(dir, "remote").lines.map(&:strip)
    unless remotes.include?("origin")
      run_git(dir, "remote", "add", "origin", "https://github.com/#{repository}.git")
    end
    run_git(dir, "fetch", "--depth", "1", "origin", commit)
    run_git(dir, "checkout", "-q", "FETCH_HEAD")
    head = git_head(dir)
    raise "pinned checkout #{dir} is at #{head.inspect}, expected #{commit}" unless head == commit

    dir
  end

  def key_index(manifests)
    index = Hash.new { |h, k| h[k] = [] }
    manifests.each do |id, manifest|
      index[normalize(id)] << [id, 3]
      ([manifest["title"].to_s] + Array(manifest["aliases"])).each do |key|
        norm = normalize(key)
        index[norm] << [id, 1] unless norm.empty?
      end
    end
    index
  end

  def clean_unit_name(name)
    normalize(name.to_s.sub(/(Parser|Lexer|Grammar)\z/, ""))
  end

  def match_unit(unit, key_index)
    idn = normalize(unit["id"])
    segments = unit["dir"].to_s.split("/").reject(&:empty?)
    base = normalize(segments.last)
    segnorms = segments.map { |s| normalize(s) }
    leaf_target = segnorms.length > 1 && TARGET_SEGMENTS.include?(base)
    name = clean_unit_name(unit["name"])

    cands = {}
    add = lambda do |lang, score, reason|
      current = cands[lang]
      cands[lang] = [score, reason] if current.nil? || score > current[0]
    end

    key_index[idn].each { |lang, w| add.call(lang, 120 + 5 * w, "id_exact:#{unit['id']}") }
    unless leaf_target
      key_index[base].each { |lang, w| add.call(lang, 105 + 5 * w, "dir_leaf:#{segments.last}") }
    end
    joined = segnorms.join
    key_index[joined].each do |lang, w|
      add.call(lang, 100 + 5 * w, "dir_joined:#{segments.join('/')}")
    end
    unless name.empty?
      key_index[name].each { |lang, w| add.call(lang, 80 + 3 * w, "name_clean:#{unit['name']}") }
    end
    segnorms.each_with_index do |seg, idx|
      next if seg.empty?
      next if idx == segnorms.length - 1 && leaf_target

      key_index[seg].each do |lang, w|
        add.call(lang, 55 + idx * 4 + 3 * w, "dir_segment:#{segments[idx]}")
      end
    end

    [[idn, 75, "id_prefix:#{unit['id']}"],
     [leaf_target ? nil : base, 80, "leaf_prefix:#{segments.last}"]].each do |tok, base_score, reason|
      next if tok.nil? || tok.length < 4

      key_index.each do |key, langs|
        next unless key.length >= 3 && tok.start_with?(key)

        rem = tok[key.length..]
        next unless rem.length <= 4 && rem.match?(/\A(v?\d+[a-z]?|[a-z]{0,3}\d+)\z/)

        langs.each { |lang, w| add.call(lang, base_score + 2 * w, reason) }
      end
    end
    cands
  end

  def build_mapping(root, parsanol_root)
    manifests = load_manifests(root)
    index = key_index(manifests)
    ledger_path = File.join(parsanol_root, "coverage", "ledger.json")
    ledger = JSON.parse(File.read(ledger_path))
    # Ledger unit ids and file names differ in case (csharp_v6_csharp vs
    # csharp_v6_CSharp.parg); map ids to the actual file name so the mapping
    # references real paths on case-sensitive filesystems.
    grammar_files = Dir.children(File.join(parsanol_root, "grammars"))
                       .select { |name| name.end_with?(".parg") }
                       .group_by { |name| File.basename(name, ".parg").downcase }
    unit_path = lambda do |unit_id|
      name = grammar_files[unit_id.downcase].to_a.first
      File.join("grammars", name || "#{unit_id}.parg")
    end
    units = ledger["units"].select do |u|
      # Ledger-only rows without a grammar file (retired units such as the
      # script templates) have no pinned source to materialize or tailor, so
      # the mapping lists only real grammar files.
      !u["parser_rules"].nil? && u["compile_ok"] != false &&
        exact_file?(File.join(parsanol_root, unit_path.call(u["id"])))
    end
    known_units = units.map { |unit| unit["id"] }
    Dir.glob(File.join(parsanol_root, "grammars", "*.parg")).sort.each do |path|
      unit_id = File.basename(path, ".parg")
      next if known_units.include?(unit_id)

      units << {
        "id" => unit_id,
        "dir" => unit_id,
        "name" => unit_id,
        "kind" => "combined",
        "parser_rules" => 1,
        "compile_ok" => true,
      }
      known_units << unit_id
    end

    by_lang = Hash.new { |h, k| h[k] = [] }
    units.each do |unit|
      cands = match_unit(unit, index)
      if unit["id"].end_with?("_antlr")
        stripped = unit.merge("id" => unit["id"].sub(/_antlr\z/, ""))
        match_unit(stripped, index).each do |lang, (score, reason)|
          current = cands[lang]
          cands[lang] = [score, reason] if current.nil? || score > current[0]
        end
      end
      next if cands.empty?

      best = cands.values.map(&:first).max
      cands.each do |lang, (score, reason)|
        next unless score == best

        by_lang[lang] << [unit["id"], score, unit, reason]
      end
    end

    file_sha = lambda do |relative|
      path = File.join(parsanol_root, relative)
      File.file?(path) ? sha256_file(path) : nil
    end

    languages = {}
    manifests.each_key do |id|
      tok_rel = File.join("lite", "grammars", "#{id}.parg")
      tok_sha = file_sha.call(tok_rel)
      raise "missing lite grammar for #{id}: #{tok_rel}" unless tok_sha

      candidate_list = by_lang[id].sort_by { |uid, score, _unit, _reason| [-score, uid] }
      override = PRIMARY_OVERRIDES.key?(id) ? PRIMARY_OVERRIDES[id] : :auto
      primary_id = if override == :auto
                     candidate_list.empty? ? nil : candidate_list.first[0]
                   else
                     override
                   end
      if primary_id && candidate_list.none? { |uid, _, _, _| uid == primary_id }
        unit = override == :auto ? nil : units.find { |candidate| candidate["id"] == primary_id }
        rel = unit_path.call(primary_id)
        if unit && exact_file?(File.join(parsanol_root, rel))
          # An explicit override may pick a pinned unit that matched another
          # language more strongly (e.g. SQL's PostgreSQL dialect grammar).
          candidate_list = [[primary_id, 0, unit, "primary_override"]] + candidate_list
        else
          raise "primary override #{primary_id.inspect} for #{id} is not a matched unit"
        end
      end

      primary = if primary_id
                  rel = unit_path.call(primary_id)
                  match = candidate_list.find { |uid, _, _, _| uid == primary_id }
                  rationale = if override != :auto
                                "primary_override:#{PRIMARY_OVERRIDES[id]}"
                              else
                                "best_match:#{match && match[3]}"
                              end
                  {
                    "repository" => REPOSITORY,
                    "profile" => "parser",
                    "unit" => primary_id,
                    "path" => rel,
                    "sha256" => file_sha.call(rel),
                    "rationale" => rationale,
                  }
                end

      candidates = candidate_list.map do |uid, score, unit, reason|
        rel = unit_path.call(uid)
        {
          "unit" => uid,
          "name" => unit["name"],
          "dir" => unit["dir"],
          "kind" => unit["kind"],
          "path" => rel,
          "sha256" => file_sha.call(rel),
          "score" => score,
          "matched_by" => reason,
        }
      end

      languages[id] = {
        "tokenizer" => {
          "repository" => REPOSITORY,
          "profile" => "tokenizer",
          "path" => tok_rel,
          "sha256" => tok_sha,
        },
        "deep" => primary,
        "deep_candidates" => candidates,
        "active" => TAILORED_LANGUAGES.include?(id) ? "parser" : "tokenizer",
      }
    end

    commit = git_head(parsanol_root)
    raise "cannot read parsanol/grammars HEAD" unless commit

    {
      "kind" => "semalume.parsanol-grammars",
      "schema_version" => "1.0.0",
      "source" => {
        "repository" => REPOSITORY,
        "branch" => "main",
        "commit" => commit,
        "units" => units.length,
        "lite_grammars" => languages.length,
      },
      "languages" => languages,
      "units" => units.each_with_object({}) do |unit, out|
        rel = unit_path.call(unit["id"])
        out[unit["id"]] = {
          "name" => unit["name"],
          "dir" => unit["dir"],
          "kind" => unit["kind"],
          "path" => rel,
          "sha256" => file_sha.call(rel),
          "semalume_language" => languages.find { |_, entry| entry["deep"] && entry["deep"]["unit"] == unit["id"] }&.first,
        }
      end,
    }
  end

  def active_source(mapping, id)
    entry = mapping["languages"][id]
    raise "mapping has no language #{id}" unless entry

    profile = entry["active"] || "tokenizer"
    profile = "deep" if profile == "parser"
    entry.fetch(profile)
  end

  def tailored_language?(mapping, id)
    entry = mapping["languages"][id]
    entry && (entry["active"] || "tokenizer") == "parser"
  end

  def materialize(root, parsanol_root, mapping)
    written = []
    language_dirs(root).each do |id|
      next if tailored_language?(mapping, id)

      manifest = JSON.parse(File.read(File.join(root, "languages", id, "manifest.json")))
      rel_dest = manifest.dig("artifacts", "grammar", "path").to_s
      raise "invalid grammar path for #{id}: #{rel_dest.inspect}" if rel_dest.empty? || rel_dest.include?("..")

      source = active_source(mapping, id)
      src_path = File.join(parsanol_root, source["path"])
      raise "missing grammar source #{source['path']} for #{id}" unless File.file?(src_path)

      actual = sha256_file(src_path)
      raise "sha256 mismatch for #{id} (#{source['path']}): #{actual} != #{source['sha256']}" unless actual == source["sha256"]

      dest = File.join(root, "languages", id, rel_dest)
      next if File.file?(dest) && File.binread(dest) == File.binread(src_path)

      tmp = "#{dest}.tmp-#{Process.pid}"
      File.binwrite(tmp, File.binread(src_path))
      File.rename(tmp, dest)
      written << id
    end
    written
  end

  def grammar_source_for(mapping, id)
    active = active_source(mapping, id)
    {
      "repository" => REPOSITORY,
      "branch" => mapping.dig("source", "branch"),
      "commit" => mapping.dig("source", "commit"),
      "profile" => active["profile"],
      "path" => active["path"],
      "sha256" => active["sha256"],
    }
  end

  def update_manifests(root, mapping)
    changed = []
    language_dirs(root).each do |id|
      path = File.join(root, "languages", id, "manifest.json")
      manifest = JSON.parse(File.read(path))
      source = grammar_source_for(mapping, id)
      grammar_ref = manifest["artifacts"] && manifest["artifacts"]["grammar"]
      if tailored_language?(mapping, id)
        derived_path = File.join(root, "languages", id, grammar_ref && grammar_ref["path"].to_s)
        derived_hash = File.file?(derived_path) ? sha256_file(derived_path) : nil
        source_changed = manifest["grammar_source"] != source
        hash_changed = !derived_hash.nil? && grammar_ref && grammar_ref["source_hash"] != derived_hash
        next unless source_changed || hash_changed

        grammar_ref["source_hash"] = derived_hash if hash_changed
        manifest["grammar_source"] = source if source_changed
      else
        next if manifest["grammar_source"] == source && grammar_ref && grammar_ref["source_hash"] == source["sha256"]

        manifest["grammar_source"] = source
        grammar_ref["source_hash"] = source["sha256"] if grammar_ref
      end
      File.write(path, JSON.pretty_generate(manifest) + "\n")
      changed << id
    end
    changed
  end

  def check(root, parsanol_root, mapping)
    errors = []
    head = git_head(parsanol_root)
    pinned = mapping.dig("source", "commit")
    errors << "parsanol checkout HEAD #{head.inspect} != mapping pin #{pinned.inspect}" unless head == pinned
    missing = language_dirs(root) - mapping.fetch("languages").keys
    extra = mapping.fetch("languages").keys - language_dirs(root)
    errors << "mapping missing languages: #{missing.join(', ')}" unless missing.empty?
    errors << "mapping extra languages: #{extra.join(', ')}" unless extra.empty?

    language_dirs(root).each do |id|
      entry = mapping["languages"][id]
      next unless entry

      used_paths = ([entry["tokenizer"]] + [entry["deep"]]).compact
      used_paths.each do |source|
        src = File.join(parsanol_root, source["path"])
        if !exact_file?(src)
          errors << "#{id}: missing source #{source['path']}"
        elsif sha256_file(src) != source["sha256"]
          errors << "#{id}: source sha256 mismatch for #{source['path']}"
        end
      end

      manifest_path = File.join(root, "languages", id, "manifest.json")
      manifest = JSON.parse(File.read(manifest_path))
      expected_source = grammar_source_for(mapping, id)
      if manifest["grammar_source"] != expected_source
        errors << "#{id}: manifest grammar_source is not synchronized"
      end
      grammar_ref = manifest.dig("artifacts", "grammar") || {}
      rel_dest = manifest.dig("artifacts", "grammar", "path").to_s
      dest = File.join(root, "languages", id, rel_dest)
      if tailored_language?(mapping, id)
        if File.file?(dest)
          errors << "#{id}: derived #{rel_dest} sha256 mismatch" unless sha256_file(dest) == grammar_ref["source_hash"]
        else
          errors << "#{id}: tailored grammar source missing (#{rel_dest})"
        end
      else
        if grammar_ref["source_hash"] != expected_source["sha256"]
          errors << "#{id}: manifest artifacts.grammar.source_hash is not synchronized"
        end
        if File.file?(dest)
          expected = active_source(mapping, id)
          errors << "#{id}: materialized #{rel_dest} sha256 mismatch" unless sha256_file(dest) == expected["sha256"]
        else
          errors << "#{id}: grammar source not materialized (#{rel_dest})"
        end
      end

      unless entry["tokenizer"].is_a?(Hash) && entry["tokenizer"]["sha256"].to_s.start_with?("sha256:")
        errors << "#{id}: mapping has no pinned tokenizer source"
      end
      if tailored_language?(mapping, id) && entry["deep"].nil?
        errors << "#{id}: tailored language has no deep grammar in the mapping"
      end
      Array(entry["deep_candidates"]).each do |candidate|
        errors << "#{id}: deep candidate #{candidate['unit']} has no pinned sha256" unless candidate["sha256"].to_s.start_with?("sha256:")
        errors << "#{id}: deep candidate #{candidate['unit']} has no path" if candidate["path"].to_s.empty?
      end
    end

    mapping.fetch("units").each do |unit_id, unit|
      errors << "unit #{unit_id}: mapping has no pinned sha256" unless unit["sha256"].to_s.start_with?("sha256:")
      rel = unit["path"].to_s
      errors << "unit #{unit_id}: mapping has no path" if rel.empty?
      next if rel.empty? || !unit["sha256"].to_s.start_with?("sha256:")

      src = File.join(parsanol_root, rel)
      if !exact_file?(src)
        errors << "unit #{unit_id}: missing grammar file #{rel}"
      elsif sha256_file(src) != unit["sha256"]
        errors << "unit #{unit_id}: source sha256 mismatch for #{rel}"
      end
    end
    errors
  end
end
