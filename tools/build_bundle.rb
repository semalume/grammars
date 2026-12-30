#!/usr/bin/env ruby
# frozen_string_literal: true

# Builds a self-contained Semalume data bundle (semalume.bundle, contract v1)
# from a compiled artifacts directory plus the language/theme sources.
#
# Copies languages/<id>/{package,parg,smls}.json (and optional compiled plans
# from --compiled-dir), themes/*.smlt.json, formatting/*.smlf.json and
# vocabulary.json into the output bundle directory,
# writes semalume.bundle.json (entries sorted by (kind, id), checksum over the
# canonical manifest minus checksum), optionally writes a deterministic
# tarball (mtime=0, uid/gid=0, sorted files), and validates the manifest
# against schema/bundle.schema.json.

require "digest"
require "fileutils"
require "json"
require "optparse"
require "zlib"

require_relative "lib/canonical_json"
require_relative "lib/compiled_plan"
require_relative "lib/language_closure"
require_relative "lib/data_support"
require_relative "lib/semver"

module BuildBundle
  DEFAULT_ARTIFACTS = File.expand_path("../../build/artifacts", __dir__)
  DEFAULT_GRAMMARS = File.expand_path("..", __dir__)
  DEFAULT_THEMES = File.expand_path("../../themes", __dir__)
  DEFAULT_BASE_URL = "https://www.semalume.org/data"
  DEFAULT_BUNDLE_VERSION = "1.0.0"
  DEFAULT_RUNTIME_MIN = "0.1.0"
  DEFAULT_RUNTIME_MAX = "1.0.0"
  SCHEMA_VERSION = "1.0.0"

  module_function

  def build(options)
    artifacts_dir = File.expand_path(options[:artifacts])
    grammars_dir = File.expand_path(options[:grammars_dir])
    themes_dir = File.expand_path(options[:themes_dir])
    out_dir = File.expand_path(options[:out])
    languages_dir = File.join(artifacts_dir, "languages")
    raise "languages directory not found: #{languages_dir}" unless File.directory?(languages_dir)

    Semalume::Semver.parse(options[:bundle_version], context: "--bundle-version")
    Semalume::Semver.parse(options[:runtime_min], context: "--runtime-min")
    Semalume::Semver.parse(options[:runtime_max], context: "--runtime-max") if options[:runtime_max]

    vocabulary_source = options[:vocabulary] || File.join(artifacts_dir, "vocabulary.json")
    raise "vocabulary file not found: #{vocabulary_source}" unless File.file?(vocabulary_source)

    vocabulary = Semalume::DataSupport.load_json(vocabulary_source, what: "vocabulary")
    vocabulary_version = vocabulary["version"]
    unless Semalume::Semver.valid?(vocabulary_version)
      raise "vocabulary #{vocabulary_source} has invalid or missing version #{vocabulary_version.inspect}"
    end
    vocabulary_dest = File.join(out_dir, "vocabulary.json")
    copy_file(vocabulary_source, vocabulary_dest)
    vocabulary_sha = Semalume::DataSupport.sha256_file(vocabulary_dest)

    entries = []
    entries.concat(build_language_entries(
      languages_dir, grammars_dir, out_dir, options[:base_url], options[:bundle_version],
      options[:compiled_dir], options[:schema_dir]
    ))
    entries.concat(build_theme_entries(artifacts_dir, themes_dir, out_dir, options[:base_url]))
    entries.concat(build_formatting_entries(artifacts_dir, out_dir, options[:base_url]))
    entries.sort_by! { |entry| [entry["kind"], entry["id"]] }

    runtime_compat = { "min" => options[:runtime_min] }
    runtime_compat["max"] = options[:runtime_max] if options[:runtime_max]

    manifest = {
      "kind" => "semalume.bundle",
      "schema_version" => SCHEMA_VERSION,
      "bundle_version" => options[:bundle_version],
      "vocabulary_version" => vocabulary_version,
      "runtime_compat" => runtime_compat,
      "vocabulary" => { "path" => "vocabulary.json", "sha256" => vocabulary_sha },
      "entries" => entries
    }
    manifest = Semalume::CanonicalJSON.with_checksum(manifest)

    errors = Semalume::DataSupport.validate_instance(manifest, "bundle.schema.json", schema_dir: options[:schema_dir])
    raise "bundle manifest failed schema validation:\n#{errors.join("\n")}" unless errors.empty?

    manifest_path = File.join(out_dir, "semalume.bundle.json")
    Semalume::DataSupport.write_json(manifest_path, manifest)

    tarball = nil
    tarball_sha = nil
    if options[:tarball]
      tarball = File.expand_path(options[:tarball])
      relative_files = ["semalume.bundle.json", "vocabulary.json"]
      entries.each { |entry| relative_files.concat(Array(entry.dig("files")&.values)) }
      relative_files = relative_files.uniq.sort
      write_tarball(out_dir, relative_files, tarball)
      tarball_sha = Semalume::DataSupport.sha256_file(tarball)
    end

    { manifest: manifest, manifest_path: manifest_path, tarball: tarball, tarball_sha256: tarball_sha }
  end

  def build_language_entries(languages_dir, grammars_dir, out_dir, base_url, _bundle_version, compiled_dir = nil, schema_dir = nil)
    smls_cache = {}
    dirs = Dir.children(languages_dir).sort.map { |name| File.join(languages_dir, name) }.select { |path| File.directory?(path) }
    complete_dirs = []
    dirs.each do |dir|
      id = File.basename(dir)
      missing = ["#{id}.package.json", "#{id}.parg.json", "#{id}.smls.json"].reject do |name|
        File.file?(File.join(dir, name))
      end
      if missing.any?
        raise "incomplete language artifact #{id}: #{missing.join(", ")} missing " \
              "(fail closed: a partial registry must not be published)"
      end
      complete_dirs << dir
    end

    complete_dirs.map do |dir|
      id = File.basename(dir)
      package_path = File.join(dir, "#{id}.package.json")
      grammar_path = File.join(dir, "#{id}.parg.json")
      semantics_path = File.join(dir, "#{id}.smls.json")

      package = Semalume::DataSupport.load_json(package_path, what: "language package #{id}")
      semantics = Semalume::DataSupport.load_json(semantics_path, what: "semantics package #{id}")
      source_manifest = load_language_manifest(grammars_dir, id)

      package_id = package["id"] || id
      raise "#{package_path}: id #{package_id.inspect} does not match directory #{id.inspect}" unless package_id == id

      version = package["version"] || source_manifest["version"] || "1.0.0"
      unless Semalume::Semver.valid?(version)
        raise "#{package_path}: invalid language version #{version.inspect}"
      end

      semantics_checksum = normalize_sha256(package.dig("artifacts", "semantics", "checksum") || semantics["checksum"])
      grammar_checksum = normalize_sha256(package.dig("artifacts", "grammar", "checksum"))
      source_hash = normalize_sha256(package.dig("artifacts", "grammar", "source_hash"))
      [
        ["artifacts.semantics.checksum", semantics_checksum],
        ["artifacts.grammar.checksum", grammar_checksum],
        ["artifacts.grammar.source_hash", source_hash]
      ].each do |label, value|
        raise "#{package_path}: missing #{label}" if value.nil?
        raise "#{package_path}: #{label} is not a sha256" unless value.match?(/\Asha256:[0-9a-f]{64}\z/)
      end

      files = {
        "package" => "languages/#{id}/#{File.basename(package_path)}",
        "grammar" => "languages/#{id}/#{File.basename(grammar_path)}",
        "semantics" => "languages/#{id}/#{File.basename(semantics_path)}"
      }
      file_paths = {
        "package" => [package_path, File.join(out_dir, files["package"])],
        "grammar" => [grammar_path, File.join(out_dir, files["grammar"])],
        "semantics" => [semantics_path, File.join(out_dir, files["semantics"])]
      }
      compiled_path = find_compiled_plan(compiled_dir, id)
      if compiled_path
        plan = Semalume::CompiledPlan.validate_file(
          compiled_path,
          language_id: id,
          grammar_checksum: grammar_checksum,
          semantics_checksum: semantics_checksum,
          source_hash: source_hash
        )
        errors = Semalume::DataSupport.validate_instance(
          plan, "compiled-plan.schema.json", schema_dir: schema_dir || Semalume::DataSupport.default_schema_dir
        )
        raise "#{compiled_path}: compiled plan failed schema validation:\n#{errors.join("\n")}" unless errors.empty?

        files["compiled"] = "languages/#{id}/#{id}.compiled.json"
        file_paths["compiled"] = [compiled_path, File.join(out_dir, files["compiled"])]
      end
      file_sha256 = {}
      urls = {}
      file_paths.each do |key, (source, dest)|
        copy_file(source, dest)
        sha = Semalume::DataSupport.sha256_file(dest)
        file_sha256[key] = sha
        urls[key] = Semalume::DataSupport.object_url(base_url, sha, File.basename(files[key]))
      end

      entry = {
        "kind" => "language",
        "id" => id,
        "version" => version,
        "schema_version" => package["schema_version"] || SCHEMA_VERSION,
        "checksum" => semantics_checksum,
        "grammar_checksum" => grammar_checksum,
        "source_hash" => source_hash,
        "embedded" => embedded_closure(id, complete_dirs, smls_cache),
        "files" => files,
        "file_sha256" => file_sha256,
        "urls" => urls
      }
      capability_tier = source_manifest["capability_tier"]
      entry["capability_tier"] = capability_tier if %w[tokenizer parser lint semantic].include?(capability_tier)
      manifest_capabilities = source_manifest.dig("service_model", "capabilities")
      if manifest_capabilities.is_a?(Hash)
        capabilities = {}
        manifest_capabilities.each do |name, value|
          status = value.is_a?(Hash) ? value["status"] : nil
          capabilities[name] = status if %w[available deferred not-applicable].include?(status)
        end
        entry["capabilities"] = capabilities.sort.to_h unless capabilities.empty?
      end
      provenance = source_manifest.key?("provenance") ? source_manifest["provenance"] : package["provenance"]
      entry["provenance"] = provenance if provenance.is_a?(Hash)
      license = source_manifest.key?("license") ? source_manifest["license"] : package["license"]
      entry["license"] = license unless license.nil?
      entry
    end
  end

  def load_language_manifest(grammars_dir, id)
    path = File.join(grammars_dir, "languages", id, "manifest.json")
    return {} unless File.file?(path)

    Semalume::DataSupport.load_json(path, what: "language manifest #{id}")
  end

  def find_compiled_plan(compiled_dir, id)
    return nil if compiled_dir.nil? || compiled_dir.to_s.empty?

    root = File.expand_path(compiled_dir)
    raise "compiled plan directory not found: #{root}" unless File.directory?(root)

    candidates = [
      File.join(root, "#{id}.json"),
      File.join(root, "#{id}.plan.json"),
      File.join(root, "#{id}.compiled.json"),
      File.join(root, id, "#{id}.json"),
      File.join(root, id, "#{id}.plan.json"),
      File.join(root, id, "#{id}.compiled.json")
    ]
    matches = candidates.select { |path| File.file?(path) }
    raise "multiple compiled plans for language #{id}: #{matches.join(", ")}" if matches.length > 1

    matches.first
  end

  # Transitive embedded-language closure from compiled semantics packages
  # (fail-closed embed/delegate/literate traversal shared with the CI scan
  # and the runtime replay): sorted ids, excluding the language itself.
  def embedded_closure(language_id, language_dirs, smls_cache)
    loader = lambda do |id|
      dir = language_dirs.find { |path| File.basename(path) == id }
      raise "embedded language #{id.inspect} (required by #{language_id.inspect}) not found in artifacts" unless dir

      path = File.join(dir, "#{id}.smls.json")
      raise "missing semantics package #{path}" unless File.file?(path)

      Semalume::DataSupport.load_json(path, what: "semantics package #{id}")
    end
    LanguageClosure.compiled_closure(language_id, lambda do |id|
      smls_cache[id] ||= loader.call(id)
    end)
  end

  def build_theme_entries(artifacts_dir, themes_dir, out_dir, base_url)
    Dir.glob(File.join(artifacts_dir, "themes", "*.smlt.json")).sort.map do |path|
      artifact = Semalume::DataSupport.load_json(path, what: "theme #{File.basename(path)}")
      id = artifact["id"]
      expected_id = File.basename(path, ".smlt.json")
      unless artifact["kind"] == "semalume.theme" && artifact["schema_version"] == "1.0.0"
        raise "#{path}: not a semalume.theme 1.0.0 artifact (kind=#{artifact['kind'].inspect}, schema_version=#{artifact['schema_version'].inspect})"
      end
      raise "#{path}: theme id #{id.inspect} does not match file name #{expected_id.inspect}" unless id == expected_id
      raise "#{path}: theme base must be an object" unless artifact["base"].is_a?(Hash)
      raise "#{path}: theme selectors must be an array" unless artifact["selectors"].is_a?(Array)

      version = artifact["version"]
      unless Semalume::Semver.valid?(version)
        raise "#{path}: invalid theme version #{version.inspect}"
      end

      declared = normalize_sha256(artifact["checksum"])
      raise "#{path}: missing theme checksum" if declared.nil?

      recomputed = Semalume::CanonicalJSON.checksum(artifact)
      raise "#{path}: theme checksum mismatch (declared #{declared}, recomputed #{recomputed})" unless declared == recomputed

      checksum = recomputed
      relative_path = "themes/#{File.basename(path)}"
      dest = File.join(out_dir, relative_path)
      copy_file(path, dest)
      file_sha = Semalume::DataSupport.sha256_file(dest)

      sidecar = load_theme_sidecar(themes_dir, id)
      entry = {
        "kind" => "theme",
        "id" => id,
        "version" => version,
        "schema_version" => artifact["schema_version"] || SCHEMA_VERSION,
        "checksum" => checksum,
        "files" => { "theme" => relative_path },
        "file_sha256" => { "theme" => file_sha },
        "urls" => { "theme" => Semalume::DataSupport.object_url(base_url, file_sha, File.basename(path)) }
      }
      provenance = sidecar["provenance"] || artifact["provenance"]
      entry["provenance"] = provenance if provenance.is_a?(Hash)
      license = sidecar["license"] || artifact["license"]
      entry["license"] = license unless license.nil?
      entry
    end
  end

  def load_theme_sidecar(themes_dir, id)
    path = File.join(themes_dir, "themes", "#{id}.json")
    return {} unless File.file?(path)

    Semalume::DataSupport.load_json(path, what: "theme manifest #{id}")
  end

  def build_formatting_entries(artifacts_dir, out_dir, base_url)
    Dir.glob(File.join(artifacts_dir, "formatting", "*.smlf.json")).sort.map do |path|
      artifact = Semalume::DataSupport.load_json(path, what: "formatting #{File.basename(path)}")
      id = artifact["id"] || artifact["language"] || File.basename(path, ".smlf.json")
      version = artifact["version"] || "1.0.0"
      unless Semalume::Semver.valid?(version)
        raise "#{path}: invalid formatting version #{version.inspect}"
      end

      checksum = normalize_sha256(artifact["checksum"]) ||
                 Semalume::CanonicalJSON.checksum(artifact)
      relative_path = "formatting/#{File.basename(path)}"
      dest = File.join(out_dir, relative_path)
      copy_file(path, dest)
      file_sha = Semalume::DataSupport.sha256_file(dest)

      entry = {
        "kind" => "formatting",
        "id" => id,
        "version" => version,
        "schema_version" => artifact["schema_version"] || SCHEMA_VERSION,
        "checksum" => checksum,
        "files" => { "formatting" => relative_path },
        "file_sha256" => { "formatting" => file_sha },
        "urls" => { "formatting" => Semalume::DataSupport.object_url(base_url, file_sha, File.basename(path)) }
      }
      provenance = artifact["provenance"]
      entry["provenance"] = provenance if provenance.is_a?(Hash)
      license = artifact["license"]
      entry["license"] = license unless license.nil?
      entry
    end
  end

  def copy_file(source, dest)
    FileUtils.mkdir_p(File.dirname(dest))
    FileUtils.cp(source, dest)
    dest
  end

  # Normalizes tagged checksums to "sha256:<64 hex>"; legacy artifacts may
  # carry the bare hex digest without the "sha256:" prefix.
  def normalize_sha256(value)
    text = value.to_s
    return text if text.match?(/\Asha256:[0-9a-f]{64}\z/)
    return "sha256:#{text}" if text.match?(/\A[0-9a-f]{64}\z/)

    nil
  end

  # Deterministic gzip-compressed USTAR tarball: files sorted by path, fixed
  # mtime=0, uid=0, gid=0, mode 0644, gzip header mtime=0.
  def write_tarball(out_dir, relative_files, tarball_path)
    FileUtils.mkdir_p(File.dirname(tarball_path))
    File.open(tarball_path, "wb") do |file|
      gzip = Zlib::GzipWriter.new(file)
      gzip.mtime = 0 if gzip.respond_to?(:mtime=)
      relative_files.each do |relative_path|
        source = File.join(out_dir, relative_path)
        raise "bundle file missing for tarball: #{source}" unless File.file?(source)

        data = File.binread(source)
        gzip.write(tar_header(relative_path, data.bytesize))
        gzip.write(data)
        padding = (512 - (data.bytesize % 512)) % 512
        gzip.write("\0".b * padding) if padding.positive?
      end
      gzip.write("\0".b * 1024)
      gzip.finish
    end
    tarball_path
  end

  def tar_header(relative_path, size, mode: 0o644)
    name = relative_path.b
    prefix = "".b
    if name.bytesize > 100
      split = nil
      name.each_byte.with_index do |byte, index|
        next unless byte == 47 # "/"
        next unless index <= 155
        next unless name.bytesize - index - 1 <= 100

        split = index
        break
      end
      raise "tar path too long: #{relative_path}" if split.nil?

      prefix = name.byteslice(0, split)
      name = name.byteslice(split + 1, name.bytesize - split - 1)
    end

    header = "".b
    header << pad_bytes(name, 100)
    header << format("%07o\0", mode).b
    header << "0000000\0".b
    header << "0000000\0".b
    header << format("%011o\0", size).b
    header << format("%011o\0", 0).b
    header << (" " * 8).b
    header << "0".b
    header << ("\0" * 100).b
    header << "ustar\0".b
    header << "00".b
    header << ("\0" * 32).b
    header << ("\0" * 32).b
    header << "0000000\0".b
    header << "0000000\0".b
    header << pad_bytes(prefix, 155)
    header << ("\0" * 12).b
    raise "internal tar header size #{header.bytesize}" unless header.bytesize == 512

    checksum = header.bytes.sum
    header[148, 8] = format("%06o\0 ", checksum).b
    header
  end

  def pad_bytes(value, length)
    value = value.b
    raise "field too long (#{value.bytesize} > #{length}): #{value.inspect}" if value.bytesize > length

    value + ("\0".b * (length - value.bytesize))
  end

  def main(argv)
    options = {
      artifacts: DEFAULT_ARTIFACTS,
      grammars_dir: DEFAULT_GRAMMARS,
      themes_dir: DEFAULT_THEMES,
      base_url: DEFAULT_BASE_URL,
      bundle_version: DEFAULT_BUNDLE_VERSION,
      runtime_min: DEFAULT_RUNTIME_MIN,
      runtime_max: DEFAULT_RUNTIME_MAX,
      vocabulary: nil,
      compiled_dir: nil,
      tarball: nil,
      schema_dir: Semalume::DataSupport.default_schema_dir
    }
    OptionParser.new do |parser|
      parser.banner = "usage: ruby tools/build_bundle.rb --out DIR [options]"
      parser.on("--out DIR", "Output bundle directory") { |value| options[:out] = value }
      parser.on("--artifacts DIR", "Compiled artifacts directory (default #{DEFAULT_ARTIFACTS})") { |value| options[:artifacts] = value }
      parser.on("--grammars-dir DIR", "Grammars source checkout (manifests) (default #{DEFAULT_GRAMMARS})") { |value| options[:grammars_dir] = value }
      parser.on("--themes-dir DIR", "Themes source checkout (default #{DEFAULT_THEMES})") { |value| options[:themes_dir] = value }
      parser.on("--vocabulary PATH", "Vocabulary JSON (default <artifacts>/vocabulary.json)") { |value| options[:vocabulary] = value }
      parser.on("--compiled-dir DIR", "Optional directory containing <id>.json compiled plans") { |value| options[:compiled_dir] = value }
      parser.on("--bundle-version VERSION", "Bundle version x.y.z (default #{DEFAULT_BUNDLE_VERSION})") { |value| options[:bundle_version] = value }
      parser.on("--runtime-min VERSION", "runtime_compat.min inclusive (default #{DEFAULT_RUNTIME_MIN})") { |value| options[:runtime_min] = value }
      parser.on("--runtime-max VERSION", "runtime_compat.max exclusive (default #{DEFAULT_RUNTIME_MAX})") { |value| options[:runtime_max] = value }
      parser.on("--base-url URL", "Object URL base (default #{DEFAULT_BASE_URL})") { |value| options[:base_url] = value }
      parser.on("--tarball PATH", "Also write a deterministic .tar.gz bundle") { |value| options[:tarball] = value }
      parser.on("--schema-dir DIR", "JSON Schema directory") { |value| options[:schema_dir] = value }
    end.parse!(argv)
    raise "--out DIR is required" unless options[:out]
    raise "unexpected arguments: #{argv.join(" ")}" unless argv.empty?

    result = build(options)
    puts "wrote #{result[:manifest_path]} (checksum #{result[:manifest]["checksum"]})"
    if result[:tarball]
      puts "wrote #{result[:tarball]}"
      puts result[:tarball_sha256]
    end
    0
  rescue OptionParser::ParseError, ArgumentError, RuntimeError, Errno::ENOENT => e
    warn "error: #{e.message}"
    1
  end
end

exit(BuildBundle.main(ARGV)) if $PROGRAM_NAME == __FILE__
