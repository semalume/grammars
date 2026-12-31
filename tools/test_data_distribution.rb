#!/usr/bin/env ruby
# frozen_string_literal: true

# Offline self-test for the Semalume data distribution tooling (contract v1):
#
#   ruby tools/test_data_distribution.rb
#
# Exercises build_bundle.rb (schema validation, deterministic checksum,
# deterministic tarball, embedded closure), resolve_collection.rb (semver
# resolution, aliases, embedded closure, lockfile emission, --verify mismatch
# detection), build_registry.rb (aggregation, ordering, validation),
# validate_manifests.rb and the cache-index schema. Works on synthetic
# fixtures in a temp dir; when the local compiled artifacts exist, a small
# subset is additionally smoke-tested.

require "digest"
require "fileutils"
require "json"
require "stringio"
require "tmpdir"
require "zlib"

require_relative "lib/canonical_json"
require_relative "lib/data_support"
require_relative "lib/json_schema"
require_relative "lib/semver"

# The tool scripts expose module-level main(argv) entry points; the test
# invokes those in-process (capturing stdout/stderr and the exit code) so the
# suite stays fast on slow filesystems. Each module's `exit(main(ARGV)) if
# $PROGRAM_NAME == __FILE__` guard keeps requiring them side-effect free.
require_relative "build_bundle"
require_relative "resolve_collection"
require_relative "build_registry"
require_relative "validate_manifests"
require_relative "data_manifest"

module TestDataDistribution
  TOOLS_DIR = __dir__
  TOOL_MODULES = {
    "build_bundle.rb" => BuildBundle,
    "resolve_collection.rb" => ResolveCollection,
    "build_registry.rb" => BuildRegistry,
    "validate_manifests.rb" => ValidateManifests,
    "data_manifest.rb" => DataManifest
  }.freeze
  REAL_ARTIFACTS = File.expand_path("../../build/artifacts", __dir__)
  REAL_GRAMMARS = File.expand_path("..", __dir__)
  REAL_THEMES = File.expand_path("../../themes", __dir__)
  SHA_PATTERN = /\Asha256:[0-9a-f]{64}\z/

  class AssertionFailed < StandardError; end

  module_function

  # ---------------------------------------------------------------- assertions

  def assert(condition, message = "assertion failed")
    raise AssertionFailed, message unless condition
  end

  def assert_equal(expected, actual, message = nil)
    return if expected == actual

    raise AssertionFailed, "#{message || "values differ"}: expected #{expected.inspect}, got #{actual.inspect}"
  end

  def assert_includes(haystack, needle, message = nil)
    return if haystack.include?(needle)

    raise AssertionFailed, "#{message || "missing value"}: expected #{haystack.inspect} to include #{needle.inspect}"
  end

  def refute(condition, message = "unexpected true")
    raise AssertionFailed, message if condition
  end

  def assert_sha_value(value, label)
    assert(value.is_a?(String) && SHA_PATTERN.match?(value), "#{label}: expected sha256:<64 hex>, got #{value.inspect}")
  end

  # ---------------------------------------------------------------- tool entry

  def run_tool(script, *args)
    mod = TOOL_MODULES.fetch(script)
    out = StringIO.new
    err = StringIO.new
    old_out = $stdout
    old_err = $stderr
    begin
      $stdout = out
      $stderr = err
      code = mod.main(args.dup)
    ensure
      $stdout = old_out
      $stderr = old_err
    end
    [out.string, err.string, code]
  end

  def run_tool!(script, *args, expect: 0)
    stdout, stderr, code = run_tool(script, *args)
    unless code == expect
      raise AssertionFailed,
            "#{script} exit #{code} (expected #{expect})\nargs: #{args.join(" ")}\nstdout: #{stdout}\nstderr: #{stderr}"
    end
    [stdout, stderr]
  end

  # ---------------------------------------------------------------- files

  def write_json_file(path, data)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, Semalume::CanonicalJSON.pretty(data))
    path
  end

  def sha_tag(text)
    "sha256:#{Digest::SHA256.hexdigest(text)}"
  end

  def load_json(path)
    JSON.parse(File.read(path))
  end

  # ---------------------------------------------------------------- fixtures

  def build_fixture(root)
    artifacts = File.join(root, "artifacts")
    grammars = File.join(root, "grammars")
    themes_src = File.join(root, "themes")
    expected = { languages: {}, themes: {}, formatting: {} }

    language_specs = {
      "core" => { version: "1.0.0", embedded: [], license: ["MIT"] },
      "inner" => { version: "1.0.0", embedded: ["core"], license: ["MIT", "BSD-2-Clause"] },
      "outer" => { version: "1.2.0", embedded: ["inner", "inner", "outer"], license: ["BSD-2-Clause"],
                   omit_package_version: true },
      "json" => { version: "1.0.0", embedded: [], license: "BSD-2-Clause",
                  capability_tier: "semantic",
                  capabilities: {
                    "highlighting" => { "status" => "available" },
                    "parser" => { "status" => "available" },
                    "semantic_lint" => { "status" => "available" },
                    "formatting" => { "status" => "deferred" }
                  } }
    }

    language_specs.each do |id, spec|
      dir = File.join(artifacts, "languages", id)
      FileUtils.mkdir_p(dir)

      grammar_artifact = { "kind" => "semalume.parg", "schema_version" => "1.0.0", "grammar" => id }
      grammar_checksum = Semalume::CanonicalJSON.checksum(grammar_artifact)
      source_hash = sha_tag("source #{id} #{spec[:version]}")
      smls_artifact = {
        "kind" => "semalume.semantics",
        "schema_version" => "1.0.0",
        "language" => id,
        "language_version" => spec[:version],
        "vocabulary_version" => "1.0.0",
        "compiler" => { "name" => "fixture", "version" => "1.0.0" },
        "grammar" => {
          "file" => "#{id}.parg", "entry" => "main", "checked_entries" => ["main"],
          "checksum" => grammar_checksum, "source_hash" => source_hash
        },
        "source" => { "file" => "#{id}.smls", "hash" => sha_tag("smls #{id}") },
        "defaults" => {
          "role" => "text", "whitespace_role" => "whitespace",
          "unparsed_role" => "text", "invalid_role" => "invalid"
        },
        "bindings" => [],
        "embedded" => spec[:embedded].uniq.map do |language|
          { "selector" => "embed", "selector_kind" => "rule", "language" => language, "entry" => "main" }
        end
      }
      smls_artifact = Semalume::CanonicalJSON.with_checksum(smls_artifact)
      semantics_checksum = smls_artifact["checksum"]

      provenance = {
        "upstream" => "manifest-source",
        "upstream_version" => "1.0.0",
        "upstream_class" => "Fixture::#{id}",
        "license" => spec[:license],
        "attribution" => "synthetic fixture"
      }
      package = {
        "kind" => "semalume.language-package",
        "schema_version" => "1.0.0",
        "id" => id,
        "title" => id.upcase,
        "aliases" => [],
        "filenames" => [],
        "mimetypes" => [],
        "entries" => [{ "name" => "main", "grammar_entry" => "main" }],
        "default_entry" => "main",
        "sources" => { "grammar" => "#{id}.parg", "semantics" => "#{id}.smls" },
        "artifacts" => {
          "grammar" => {
            "path" => "#{id}.parg.json",
            "checksum" => grammar_checksum,
            "source_hash" => source_hash,
            "source_file_hash" => source_hash
          },
          "semantics" => {
            "path" => "#{id}.smls.json",
            "checksum" => semantics_checksum,
            "source_file_hash" => sha_tag("smls #{id}")
          }
        },
        "provenance" => provenance.merge("upstream" => "package-source"),
        "license" => spec[:license],
        "corpus" => "corpus/corpus.json"
      }
      package["version"] = spec[:version] unless spec[:omit_package_version]

      File.write(File.join(dir, "#{id}.parg.json"), Semalume::CanonicalJSON.pretty(grammar_artifact))
      File.write(File.join(dir, "#{id}.smls.json"), Semalume::CanonicalJSON.pretty(smls_artifact))
      File.write(File.join(dir, "#{id}.package.json"), Semalume::CanonicalJSON.pretty(package))

      manifest_dir = File.join(grammars, "languages", id)
      FileUtils.mkdir_p(manifest_dir)
      source_manifest = {
        "kind" => "semalume.language",
        "schema_version" => "1.0.0",
        "id" => id,
        "version" => spec[:version],
        "provenance" => provenance,
        "license" => spec[:license]
      }
      if spec[:capability_tier]
        source_manifest["capability_tier"] = spec[:capability_tier]
        source_manifest["service_model"] = { "capabilities" => spec[:capabilities] }
      end
      write_json_file(File.join(manifest_dir, "manifest.json"), source_manifest)

      expected[:languages][id] = {
        version: spec[:version],
        grammar_checksum: grammar_checksum,
        semantics_checksum: semantics_checksum,
        source_hash: source_hash,
        license: spec[:license],
        provenance: provenance
      }
    end

    themes_dir = File.join(artifacts, "themes")
    FileUtils.mkdir_p(themes_dir)
    { "github" => "1.0.0", "solarized" => "1.0.0" }.each do |id, version|
      artifact = {
        "kind" => "semalume.theme",
        "schema_version" => "1.0.0",
        "id" => id,
        "name" => id,
        "version" => version,
        "vocabulary_version" => "1.0.0",
        "provenance" => {
          "upstream" => "rouge", "upstream_version" => "5.1.0",
          "upstream_class" => "Fixture::Theme", "license" => ["MIT"]
        },
        "palette" => [{ "name" => "bg", "value" => "#ffffff" }],
        "base" => { "foreground" => "#000000", "background" => "#ffffff" },
        "selectors" => []
      }
      artifact = Semalume::CanonicalJSON.with_checksum(artifact)
      File.write(File.join(themes_dir, "#{id}.smlt.json"), Semalume::CanonicalJSON.pretty(artifact))
      expected[:themes][id] = { version: version, checksum: artifact["checksum"] }
    end
    FileUtils.mkdir_p(File.join(themes_src, "themes"))
    File.write(File.join(themes_src, "themes", "github.slt"), "semalume_theme \"github\" {}\n")

    formatting_dir = File.join(artifacts, "formatting")
    FileUtils.mkdir_p(formatting_dir)
    constructs = {
      "pairs" => [{ "open" => "{", "close" => "}" }], "separators" => [","],
      "space_after" => [], "no_space_before" => [], "no_space_after" => [], "on_type_triggers" => []
    }
    options = {
      "indent_width" => 2, "line_width" => 80, "line_ending" => "lf",
      "final_newline" => true, "max_blank_lines" => 1
    }
    fmt_json = {
      "kind" => "semalume.formatting", "schema_version" => "1.0.0",
      "language" => "json", "options" => options, "constructs" => constructs
    }
    File.write(File.join(formatting_dir, "json.smlf.json"), Semalume::CanonicalJSON.pretty(fmt_json))
    expected[:formatting]["json"] = { id: "json", version: "1.0.0", checksum: Semalume::CanonicalJSON.checksum(fmt_json) }

    fmt_yaml = {
      "kind" => "semalume.formatting", "schema_version" => "1.0.0",
      "id" => "yaml", "version" => "2.0.0", "language" => "yaml",
      "options" => options, "constructs" => constructs
    }
    File.write(File.join(formatting_dir, "yaml.smlf.json"), Semalume::CanonicalJSON.pretty(fmt_yaml))
    expected[:formatting]["yaml"] = { id: "yaml", version: "2.0.0", checksum: Semalume::CanonicalJSON.checksum(fmt_yaml) }

    vocabulary = {
      "kind" => "semalume.vocabulary", "schema_version" => "1.0.0",
      "version" => "1.0.0", "roles" => [], "modifiers" => []
    }
    File.write(File.join(artifacts, "vocabulary.json"), Semalume::CanonicalJSON.pretty(vocabulary))

    {
      root: root, artifacts: artifacts, grammars: grammars, themes: themes_src,
      expected: expected,
      vocabulary_sha: Semalume::DataSupport.sha256_file(File.join(artifacts, "vocabulary.json"))
    }
  end

  def build_bundle!(fixture, out_dir, tarball: nil, base_url: nil, bundle_version: "1.0.0", compiled_dir: nil)
    args = [
      "--artifacts", fixture[:artifacts],
      "--grammars-dir", fixture[:grammars],
      "--themes-dir", fixture[:themes],
      "--out", out_dir,
      "--bundle-version", bundle_version,
      "--runtime-min", "0.1.0",
      "--runtime-max", "1.0.0"
    ]
    args += ["--base-url", base_url] if base_url
    args += ["--tarball", tarball] if tarball
    args += ["--compiled-dir", compiled_dir] if compiled_dir
    stdout, stderr = run_tool!("build_bundle.rb", *args)
    [stdout, stderr]
  end

  def compiled_plan_fixture(language, expected)
    plan = {
      "kind" => "semalume.compiled-plan",
      "schema_version" => "1.0.0",
      "plan_format_version" => 1,
      "codegen_version" => "0.1.0",
      "main_language" => language,
      "main_entry" => "main",
      "sources" => [{
        "language" => language,
        "grammar_checksum" => expected[:grammar_checksum],
        "semantics_checksum" => expected[:semantics_checksum],
        "source_hash" => expected[:source_hash]
      }],
      "char_classes" => [],
      "languages" => [{
        "id" => language,
        "entries" => [{
          "name" => "main",
          "root" => 0,
          "atoms" => [{ "Str" => "" }],
          "memo_modes" => []
        }],
        "default_entry" => "main",
        "defaults" => {
          "role" => "text",
          "whitespace_role" => "whitespace",
          "unparsed_role" => "text",
          "invalid_role" => "invalid",
          "modifiers" => []
        },
        "bindings" => [],
        "embeds" => []
      }]
    }
    Semalume::CanonicalJSON.with_checksum(plan)
  end

  def make_ref(kind, id, version, seed, embedded: nil)
    checksum = sha_tag("ref #{kind} #{id} #{version} #{seed}")
    entry = {
      "kind" => kind, "id" => id, "version" => version,
      "schema_version" => "1.0.0", "checksum" => checksum
    }
    return entry unless kind == "language"

    entry["grammar_checksum"] = sha_tag("grammar #{kind} #{id} #{version} #{seed}")
    entry["source_hash"] = sha_tag("source #{kind} #{id} #{version} #{seed}")
    entry["embedded"] = embedded || []
    entry["files"] = {
      "package" => "languages/#{id}/#{id}.package.json",
      "grammar" => "languages/#{id}/#{id}.parg.json",
      "semantics" => "languages/#{id}/#{id}.smls.json"
    }
    entry["file_sha256"] = entry["files"].transform_values do |path|
      sha_tag("file #{seed} #{path}")
    end
    entry["urls"] = entry["files"].transform_values do |path|
      hex = Digest::SHA256.hexdigest("file #{seed} #{path}")
      "https://www.semalume.org/data/objects/sha256/#{hex}/#{File.basename(path)}"
    end
    entry["provenance"] = {
      "upstream" => "fixture", "upstream_version" => "1.0.0",
      "upstream_class" => "Multi::#{id}", "license" => "MIT"
    }
    entry["license"] = "MIT"
    entry
  end

  def write_bundle_manifest(dir, bundle_version:, entries:, vocabulary_version: "1.0.0")
    manifest = {
      "kind" => "semalume.bundle",
      "schema_version" => "1.0.0",
      "bundle_version" => bundle_version,
      "vocabulary_version" => vocabulary_version,
      "runtime_compat" => { "min" => "0.1.0", "max" => "1.0.0" },
      "vocabulary" => {
        "path" => "vocabulary.json",
        "sha256" => sha_tag("vocab #{vocabulary_version}")
      },
      "entries" => entries.sort_by { |entry| [entry["kind"], entry["id"], Semalume::Semver.sort_key(entry["version"])] }
    }
    manifest = Semalume::CanonicalJSON.with_checksum(manifest)
    write_json_file(File.join(dir, "semalume.bundle.json"), manifest)
    manifest
  end

  def resolve!(tmp, name, collection, bundles)
    collection_path = File.join(tmp, "collections", "#{name}.collection.json")
    lock_path = File.join(tmp, "locks", "#{name}.semalume.lock.json")
    write_json_file(collection_path, collection)
    args = ["--collection", collection_path, "--out", lock_path]
    bundles.each { |bundle| args += ["--bundle", bundle] }
    stdout, = run_tool!("resolve_collection.rb", *args)
    [load_json(lock_path), lock_path, collection_path, stdout]
  end

  # ---------------------------------------------------------------- tarball

  def inspect_tarball(path, expected_names)
    header = File.binread(path, 10)
    assert_equal [0x1f, 0x8b, 0x08, 0x00], header.bytes.first(4), "gzip magic/id"
    assert_equal [0, 0, 0, 0], header.bytes[4, 4], "gzip header mtime must be 0"
    tar = Zlib::GzipReader.open(path) { |gzip| gzip.read }
    assert_equal 0, tar.bytesize % 512, "tar stream must be 512-byte aligned"

    entries = []
    position = 0
    while position < tar.bytesize
      block = tar.byteslice(position, 512)
      break if block.bytes.all?(&:zero?)

      name = block.byteslice(0, 100).sub(/\0.*\z/m, "")
      prefix = block.byteslice(345, 155).sub(/\0.*\z/m, "")
      full_name = prefix.empty? ? name : "#{prefix}/#{name}"
      mode = block.byteslice(100, 8).sub(/\0.*\z/m, "").to_i(8)
      uid = block.byteslice(108, 8).sub(/\0.*\z/m, "").to_i(8)
      gid = block.byteslice(116, 8).sub(/\0.*\z/m, "").to_i(8)
      size = block.byteslice(124, 12).sub(/\0.*\z/m, "").to_i(8)
      mtime = block.byteslice(136, 12).sub(/\0.*\z/m, "").to_i(8)
      typeflag = block.byteslice(156, 1)
      magic = block.byteslice(257, 6)

      assert_equal "0", typeflag, "tar typeflag for #{full_name}"
      assert_equal "ustar\0", magic, "tar magic for #{full_name}"
      assert_equal 0, mtime, "tar mtime for #{full_name}"
      assert_equal 0, uid, "tar uid for #{full_name}"
      assert_equal 0, gid, "tar gid for #{full_name}"
      assert_equal 0o644, mode, "tar mode for #{full_name}"

      content = tar.byteslice(position + 512, size)
      entries << { name: full_name, size: size, content: content }
      position += 512 + ((size + 511) / 512) * 512
    end

    names = entries.map { |entry| entry[:name] }
    assert_equal names.sort, names, "tar entries must be sorted"
    assert_equal expected_names.sort, names, "tar entry names"
    assert tar.byteslice(position, 1024).bytes.all?(&:zero?), "tar must end with two zero blocks"
    entries
  end

  # ---------------------------------------------------------------- tests

  def test_bundle_build(fixture, tmp, bundle_dir, tar_path)
    manifest_path = File.join(bundle_dir, "semalume.bundle.json")
    manifest = load_json(manifest_path)
    assert_equal "semalume.bundle", manifest["kind"]
    assert_equal "1.0.0", manifest["schema_version"]
    assert_equal "1.0.0", manifest["bundle_version"]
    assert_equal "1.0.0", manifest["vocabulary_version"]
    assert_equal({ "min" => "0.1.0", "max" => "1.0.0" }, manifest["runtime_compat"])
    assert_equal({ "path" => "vocabulary.json", "sha256" => fixture[:vocabulary_sha] }, manifest["vocabulary"])
    assert_equal Semalume::CanonicalJSON.checksum(manifest), manifest["checksum"], "bundle checksum"
    assert_equal Semalume::CanonicalJSON.pretty(manifest), File.read(manifest_path), "manifest file must be canonical JSON"

    entries = manifest["entries"]
    assert_equal entries.sort_by { |entry| [entry["kind"], entry["id"]] }, entries, "entries sorted by (kind, id)"
    languages = entries.select { |entry| entry["kind"] == "language" }
    assert_equal %w[core inner json outer], languages.map { |entry| entry["id"] }
    themes = entries.select { |entry| entry["kind"] == "theme" }
    assert_equal %w[github solarized], themes.map { |entry| entry["id"] }
    formatting = entries.select { |entry| entry["kind"] == "formatting" }
    assert_equal %w[json yaml], formatting.map { |entry| entry["id"] }

    languages.each do |entry|
      id = entry["id"]
      expected = fixture[:expected][:languages][id]
      assert_equal expected[:version], entry["version"], "#{id} version"
      assert_equal "1.0.0", entry["schema_version"]
      assert_equal expected[:semantics_checksum], entry["checksum"], "#{id} semantics checksum"
      assert_equal expected[:grammar_checksum], entry["grammar_checksum"], "#{id} grammar checksum"
      assert_equal expected[:source_hash], entry["source_hash"], "#{id} source hash"
      assert_equal expected[:license], entry["license"], "#{id} license"
      assert_equal expected[:provenance], entry["provenance"], "#{id} provenance from source manifest"
      assert_equal({ "package" => "languages/#{id}/#{id}.package.json",
                     "grammar" => "languages/#{id}/#{id}.parg.json",
                     "semantics" => "languages/#{id}/#{id}.smls.json" }, entry["files"])
      entry["files"].each do |key, relative|
        path = File.join(bundle_dir, relative)
        assert File.file?(path), "bundle file missing: #{relative}"
        actual_sha = Semalume::DataSupport.sha256_file(path)
        assert_equal actual_sha, entry["file_sha256"][key], "#{id} #{key} file_sha256"
        assert_sha_value entry["file_sha256"][key], "#{id} #{key} file_sha256"
        expected_url = "https://www.semalume.org/data/objects/sha256/" \
                       "#{actual_sha.sub(/\Asha256:/, "")}/#{File.basename(relative)}"
        assert_equal expected_url, entry["urls"][key], "#{id} #{key} url"
      end
    end

    by_id = languages.each_with_object({}) { |entry, out| out[entry["id"]] = entry }
    assert_equal [], by_id["core"]["embedded"]
    assert_equal ["core"], by_id["inner"]["embedded"]
    assert_equal ["core", "inner"], by_id["outer"]["embedded"], "transitive embedded closure sorted, self excluded"
    assert_equal [], by_id["json"]["embedded"]
    assert_equal "semantic", by_id["json"]["capability_tier"], "language capability tier copied from manifest"
    assert_equal({ "formatting" => "deferred", "highlighting" => "available",
                   "parser" => "available", "semantic_lint" => "available" },
                 by_id["json"]["capabilities"], "language capability statuses copied from manifest")
    assert_equal "1.2.0", by_id["outer"]["version"], "version falls back to source manifest when package lacks it"

    themes.each do |entry|
      expected = fixture[:expected][:themes][entry["id"]]
      assert_equal expected[:version], entry["version"]
      assert_equal expected[:checksum], entry["checksum"]
      assert_equal "themes/#{entry["id"]}.smlt.json", entry["files"]["theme"]
      assert_equal Semalume::DataSupport.sha256_file(File.join(bundle_dir, entry["files"]["theme"])),
                   entry["file_sha256"]["theme"]
      assert entry["urls"]["theme"].start_with?("https://www.semalume.org/data/objects/sha256/"),
             "#{entry["id"]} theme url: #{entry["urls"]["theme"].inspect}"
    end

    formatting.each do |entry|
      expected = fixture[:expected][:formatting][entry["id"]]
      assert_equal expected[:version], entry["version"], "#{entry["id"]} formatting version"
      assert_equal expected[:checksum], entry["checksum"], "#{entry["id"]} formatting checksum"
      assert_equal "formatting/#{entry["id"]}.smlf.json", entry["files"]["formatting"]
      assert_equal Semalume::DataSupport.sha256_file(File.join(bundle_dir, entry["files"]["formatting"])),
                   entry["file_sha256"]["formatting"]
    end

    # vocabulary copied verbatim
    assert_equal fixture[:vocabulary_sha],
                 Semalume::DataSupport.sha256_file(File.join(bundle_dir, "vocabulary.json"))

    # schema validation via the validator tool
    run_tool!("validate_manifests.rb", manifest_path)

    # deterministic rebuild: identical manifest bytes and identical tarball bytes
    out2 = File.join(tmp, "determinism-bundle")
    tar2 = File.join(tmp, "determinism-tarballs", "1.0.0.tar.gz")
    build_bundle!(fixture, out2, tarball: tar2)
    assert_equal File.binread(manifest_path), File.binread(File.join(out2, "semalume.bundle.json")),
                 "two builds must produce identical manifest bytes"
    assert_equal File.binread(tar_path), File.binread(tar2), "two builds must produce identical tarball bytes"
    assert_equal Semalume::DataSupport.sha256_file(tar_path),
                 "sha256:#{Digest::SHA256.file(tar2).hexdigest}", "tarball sha256 deterministic"

    expected_names = ["semalume.bundle.json", "vocabulary.json"] +
                     entries.flat_map { |entry| entry["files"].values }
    tar_entries = inspect_tarball(tar_path, expected_names)
    manifest_entry = tar_entries.find { |entry| entry[:name] == "semalume.bundle.json" }
    assert_equal File.binread(manifest_path), manifest_entry[:content], "tarball manifest matches bundle manifest"
    language_entry = tar_entries.find { |entry| entry[:name] == "languages/outer/outer.smls.json" }
    assert_equal File.binread(File.join(bundle_dir, "languages/outer/outer.smls.json")),
                 language_entry[:content], "tarball language bytes"
  end

  def test_validate_manifests(fixture, tmp, bundle_dir)
    manifest_path = File.join(bundle_dir, "semalume.bundle.json")
    stdout, = run_tool!("validate_manifests.rb", manifest_path)
    assert_includes stdout, "valid:"

    sha = sha_tag("sample")
    hex = sha.sub(/\Asha256:/, "")

    sample_collection = {
      "kind" => "semalume.collection", "schema_version" => "1.0.0",
      "id" => "sample", "version" => "1.0.0",
      "languages" => [{ "id" => "json", "version" => "^1.0.0" }]
    }
    sample_lock = {
      "kind" => "semalume.lock", "schema_version" => "1.0.0",
      "collection" => { "id" => "sample", "version" => "1.0.0" },
      "entries" => [{
        "kind" => "language", "id" => "json", "version" => "1.0.0",
        "checksum" => sha, "grammar_checksum" => sha, "source_hash" => sha, "embedded" => []
      }]
    }
    sample_registry = {
      "kind" => "semalume.registry", "schema_version" => "1.0.0",
      "registry_version" => "1.0.0", "vocabulary_version" => "1.0.0",
      "bundles" => [{
        "bundle_version" => "1.0.0", "vocabulary_version" => "1.0.0",
        "runtime_compat" => { "min" => "0.1.0", "max" => "1.0.0" },
        "checksum" => sha,
        "manifest_url" => "https://www.semalume.org/data/bundles/1.0.0/semalume.bundle.json",
        "tarball_url" => "https://www.semalume.org/data/bundles/1.0.0.tar.gz",
        "tarball_sha256" => sha
      }],
      "artifacts" => [],
      "vocabulary" => { "version" => "1.0.0",
                        "url" => "https://www.semalume.org/data/objects/sha256/#{hex}/vocabulary.json",
                        "sha256" => sha },
      "licenses" => { "MIT" => 1 },
      "provenance" => []
    }
    sample_cache_index = {
      "kind" => "semalume.cache-index", "schema_version" => "1.0.0",
      "vocabulary" => { "version" => "1.0.0", "sha256" => sha },
      "artifacts" => [{
        "kind" => "language", "id" => "json", "version" => "1.0.0",
        "checksum" => sha, "grammar_checksum" => sha, "source_hash" => sha,
        "path" => "languages/json",
        "origin" => "registry:https://www.semalume.org/data",
        "files" => {
          "package" => { "path" => "objects/sha256/#{hex}/json.package.json", "sha256" => sha },
          "grammar" => { "path" => "objects/sha256/#{hex}/json.parg.json", "sha256" => sha },
          "semantics" => { "path" => "objects/sha256/#{hex}/json.smls.json", "sha256" => sha }
        }
      }]
    }

    {
      "collection" => sample_collection,
      "lock" => sample_lock,
      "registry" => sample_registry,
      "cache-index" => sample_cache_index
    }.each do |name, document|
      path = write_json_file(File.join(tmp, "schema-samples", "#{name}.json"), document)
      stdout, = run_tool!("validate_manifests.rb", path)
      assert_includes stdout, "valid: #{path}"
      assert_equal [], Semalume::DataSupport.schema_errors(document, File.join(TOOLS_DIR, "..", "schema",
        { "collection" => "collection.schema.json", "lock" => "lockfile.schema.json",
          "registry" => "registry.schema.json", "cache-index" => "cache-index.schema.json" }[name]))
    end

    # negative cases exit 1
    invalid_bundle = load_json(manifest_path)
    invalid_bundle["entries"][0]["checksum"] = "not-a-checksum"
    invalid_bundle_path = write_json_file(File.join(tmp, "schema-samples", "invalid-bundle.json"), invalid_bundle)
    _stdout, stderr, code = run_tool("validate_manifests.rb", invalid_bundle_path)
    assert_equal 1, code, "invalid bundle must fail validation"
    assert_includes stderr, "pattern"

    invalid_collection = sample_collection.merge("languages" => [], "themes" => [], "formatting" => [])
    invalid_collection_path = write_json_file(File.join(tmp, "schema-samples", "invalid-collection.json"), invalid_collection)
    _stdout, _stderr, code = run_tool("validate_manifests.rb", invalid_collection_path)
    assert_equal 1, code, "collection without requirements must fail validation"

    invalid_cache = Marshal.load(Marshal.dump(sample_cache_index))
    invalid_cache["artifacts"][0].delete("origin")
    invalid_cache_path = write_json_file(File.join(tmp, "schema-samples", "invalid-cache-index.json"), invalid_cache)
    _stdout, stderr, code = run_tool("validate_manifests.rb", invalid_cache_path)
    assert_equal 1, code, "cache index entry without origin must fail validation"
    assert_includes stderr, "origin"

    # unknown kind and missing file
    unknown_path = write_json_file(File.join(tmp, "schema-samples", "unknown.json"), { "kind" => "semalume.mystery" })
    _stdout, stderr, code = run_tool("validate_manifests.rb", unknown_path)
    assert_equal 1, code
    assert_includes stderr, "unknown manifest kind"
  end

  def test_resolve_collection(fixture, tmp, bundle_dir)
    collection = {
      "kind" => "semalume.collection", "schema_version" => "1.0.0",
      "id" => "test-default", "version" => "1.0.0",
      "title" => "Test default languages",
      "languages" => [
        { "id" => "outer", "version" => ">=1.0.0, <2.0.0" },
        { "id" => "j", "version" => "^1.0.0" }
      ],
      "themes" => [{ "id" => "github", "version" => "~1.0.0" }],
      "formatting" => [{ "id" => "json", "version" => "*" }],
      "aliases" => { "j" => "json" }
    }
    lock, lock_path, collection_path, = resolve!(tmp, "default", collection, [bundle_dir])
    run_tool!("validate_manifests.rb", lock_path)

    assert_equal "semalume.lock", lock["kind"]
    assert_equal "1.0.0", lock["schema_version"]
    assert_equal({ "id" => "test-default", "version" => "1.0.0" }, lock["collection"])
    assert_equal "1.0.0", lock["bundle_version"]
    assert_equal "1.0.0", lock["vocabulary_version"]

    entries = lock["entries"]
    assert_equal entries.sort_by { |entry| [entry["kind"], entry["id"]] }, entries, "lock entries sorted"
    assert_equal [["formatting", "json"], ["language", "core"], ["language", "inner"],
                  ["language", "json"], ["language", "outer"], ["theme", "github"]],
                 entries.map { |entry| [entry["kind"], entry["id"]] }

    outer = entries.find { |entry| entry["kind"] == "language" && entry["id"] == "outer" }
    expected_outer = fixture[:expected][:languages]["outer"]
    assert_equal "1.2.0", outer["version"]
    assert_equal "1.0.0", outer["schema_version"]
    assert_equal expected_outer[:semantics_checksum], outer["checksum"]
    assert_equal expected_outer[:grammar_checksum], outer["grammar_checksum"]
    assert_equal expected_outer[:source_hash], outer["source_hash"]
    assert_equal ["core", "inner"], outer["embedded"]
    entries.each do |entry|
      %w[files urls provenance license].each do |key|
        refute entry.key?(key), "lock entry #{entry["kind"]} #{entry["id"]} should not carry #{key}"
      end
      assert entry["file_sha256"].is_a?(Hash) && !entry["file_sha256"].empty?,
             "lock entry #{entry["kind"]} #{entry["id"]} pins file_sha256"
    end
    assert_equal fixture[:expected][:languages]["json"][:semantics_checksum],
                 entries.find { |entry| entry["kind"] == "language" && entry["id"] == "json" }["checksum"]
    assert_equal fixture[:expected][:themes]["github"][:checksum],
                 entries.find { |entry| entry["kind"] == "theme" }["checksum"]
    assert_equal fixture[:expected][:formatting]["json"][:checksum],
                 entries.find { |entry| entry["kind"] == "formatting" }["checksum"]

    # verify passes against the emitted lock
    stdout, = run_tool!("resolve_collection.rb", "--collection", collection_path,
                        "--bundle", bundle_dir, "--verify", lock_path)
    assert_includes stdout, "ok:"

    # include_embedded false leaves out the closure (still pins embedded metadata)
    no_embed_collection = {
      "kind" => "semalume.collection", "schema_version" => "1.0.0",
      "id" => "no-embed", "version" => "1.0.0",
      "languages" => [{ "id" => "outer", "version" => "*" }],
      "include_embedded" => false
    }
    no_embed_lock, = resolve!(tmp, "no-embed", no_embed_collection, [bundle_dir])
    assert_equal [["language", "outer"]],
                 no_embed_lock["entries"].map { |entry| [entry["kind"], entry["id"]] }
    assert_equal ["core", "inner"], no_embed_lock["entries"][0]["embedded"]

    # default include_embedded true pulls the closure
    closure_collection = {
      "kind" => "semalume.collection", "schema_version" => "1.0.0",
      "id" => "closure", "version" => "1.0.0",
      "languages" => [{ "id" => "outer", "version" => "1.0.0" }]
    }
    # outer is 1.2.0, so 1.0.0 is unsatisfiable -> test error path separately below.
    stdout, stderr, code = run_tool("resolve_collection.rb",
                                    "--collection", write_json_file(File.join(tmp, "collections", "closure-fail.json"),
                                                                    closure_collection),
                                    "--bundle", bundle_dir, "--out", File.join(tmp, "locks", "never.json"))
    assert_equal 1, code, "unsatisfiable constraint must fail"
    assert_includes stderr, "no version of language \"outer\" satisfies"
    assert_includes stderr, "available: 1.2.0"

    closure_collection["languages"][0]["version"] = "*"
    closure_lock, = resolve!(tmp, "closure-ok", closure_collection, [bundle_dir])
    assert_equal [["language", "core"], ["language", "inner"], ["language", "outer"]],
                 closure_lock["entries"].map { |entry| [entry["kind"], entry["id"]] }

    # error diagnostics
    missing_collection = {
      "kind" => "semalume.collection", "schema_version" => "1.0.0",
      "id" => "missing", "version" => "1.0.0",
      "languages" => [{ "id" => "nope", "version" => "*" }]
    }
    missing_path = write_json_file(File.join(tmp, "collections", "missing.json"), missing_collection)
    _stdout, stderr, code = run_tool("resolve_collection.rb", "--collection", missing_path,
                                     "--bundle", bundle_dir, "--out", File.join(tmp, "locks", "missing.lock.json"))
    assert_equal 1, code
    assert_includes stderr, "no available language \"nope\""

    bad_constraint = Marshal.load(Marshal.dump(missing_collection))
    bad_constraint["languages"] = [{ "id" => "outer", "version" => "banana" }]
    bad_constraint_path = write_json_file(File.join(tmp, "collections", "bad-constraint.json"), bad_constraint)
    _stdout, stderr, code = run_tool("resolve_collection.rb", "--collection", bad_constraint_path,
                                     "--bundle", bundle_dir, "--out", File.join(tmp, "locks", "bad.lock.json"))
    assert_equal 1, code
    assert_includes stderr, "invalid version constraint"

    invalid_collection = missing_collection.merge("languages" => [], "themes" => [], "formatting" => [])
    invalid_path = write_json_file(File.join(tmp, "collections", "invalid.json"), invalid_collection)
    _stdout, stderr, code = run_tool("resolve_collection.rb", "--collection", invalid_path,
                                     "--bundle", bundle_dir, "--out", File.join(tmp, "locks", "invalid.lock.json"))
    assert_equal 1, code
    assert_includes stderr, "collection failed schema validation"
  end

  def test_verify_mismatches(fixture, tmp, bundle_dir)
    collection = {
      "kind" => "semalume.collection", "schema_version" => "1.0.0",
      "id" => "verify-test", "version" => "1.0.0",
      "languages" => [{ "id" => "outer", "version" => ">=1.0.0, <2.0.0" }],
      "themes" => [{ "id" => "github", "version" => "^1.0.0" }]
    }
    lock, lock_path, collection_path, = resolve!(tmp, "verify", collection, [bundle_dir])
    verify_args = ["--collection", collection_path, "--bundle", bundle_dir, "--verify"]

    stdout, = run_tool!("resolve_collection.rb", *verify_args, lock_path)
    assert_includes stdout, "ok:"

    locked_entries = lock["entries"]

    # missing entry
    missing = Marshal.load(Marshal.dump(lock))
    missing["entries"].reject! { |entry| entry["kind"] == "language" && entry["id"] == "core" }
    missing_path = write_json_file(File.join(tmp, "locks", "verify-missing.json"), missing)
    stdout, _stderr, code = run_tool("resolve_collection.rb", *verify_args, missing_path)
    assert_equal 1, code
    assert_includes stdout, "missing entry: language core"

    # version mismatch
    versioned = Marshal.load(Marshal.dump(lock))
    versioned["entries"].find { |entry| entry["id"] == "outer" }["version"] = "1.2.1"
    versioned_path = write_json_file(File.join(tmp, "locks", "verify-version.json"), versioned)
    stdout, _stderr, code = run_tool("resolve_collection.rb", *verify_args, versioned_path)
    assert_equal 1, code
    assert_includes stdout, "version mismatch: language outer"
    assert_includes stdout, "locked 1.2.1, resolved 1.2.0"

    # checksum mismatch
    checksummed = Marshal.load(Marshal.dump(lock))
    inner_entry = checksummed["entries"].find { |entry| entry["kind"] == "language" && entry["id"] == "inner" }
    inner_entry["checksum"] = inner_entry["checksum"].sub(/.\z/) { |ch| ch == "0" ? "1" : "0" }
    checksummed_path = write_json_file(File.join(tmp, "locks", "verify-checksum.json"), checksummed)
    stdout, _stderr, code = run_tool("resolve_collection.rb", *verify_args, checksummed_path)
    assert_equal 1, code
    assert_includes stdout, "checksum mismatch: language inner"

    # expected lock entries untouched (outer + embedded core/inner + theme github)
    assert_equal 4, locked_entries.length

    # multiple mismatches are reported deterministically in (kind, id) order
    combined = Marshal.load(Marshal.dump(lock))
    combined["entries"].reject! { |entry| entry["kind"] == "language" && entry["id"] == "core" }
    combined["entries"].find { |entry| entry["kind"] == "language" && entry["id"] == "inner" }["checksum"] =
      "sha256:#{"0" * 64}"
    combined["entries"].find { |entry| entry["kind"] == "language" && entry["id"] == "outer" }["version"] = "9.9.9"
    combined_path = write_json_file(File.join(tmp, "locks", "verify-combined.json"), combined)

    first_stdout, _first_stderr, first_code = run_tool("resolve_collection.rb", *verify_args, combined_path)
    second_stdout, _second_stderr, second_code = run_tool("resolve_collection.rb", *verify_args, combined_path)
    assert_equal 1, first_code
    assert_equal first_code, second_code
    assert_equal first_stdout, second_stdout, "verification output must be deterministic"
    lines = first_stdout.lines.map(&:chomp)
    missing_index = lines.index { |line| line.start_with?("missing entry: language core") }
    checksum_index = lines.index { |line| line.start_with?("checksum mismatch: language inner") }
    version_index = lines.index { |line| line.start_with?("version mismatch: language outer") }
    assert missing_index && checksum_index && version_index, "all mismatches reported: #{lines.inspect}"
    assert missing_index < checksum_index && checksum_index < version_index,
           "mismatches ordered by (kind, id): #{lines.inspect}"
  end

  def test_semver_and_multi_version_resolution(fixture, tmp)
    assert Semalume::Semver.match?("1.9.9", "^1.2.3")
    refute Semalume::Semver.match?("2.0.0", "^1.2.3")
    refute Semalume::Semver.match?("1.2.2", "^1.2.3")
    assert Semalume::Semver.match?("1.2.9", "~1.2.3")
    refute Semalume::Semver.match?("1.3.0", "~1.2.3")
    assert Semalume::Semver.match?("2.0.0", "*")
    assert Semalume::Semver.match?("1.5.0", ">=1.0.0, <2.0.0")
    refute Semalume::Semver.match?("1.2.0", "!=1.2.0")
    assert Semalume::Semver.match?("1.2.0", "=1.2.0")
    assert Semalume::Semver.match?("1.2.0", "<2.0.0, !=1.0.0")
    refute Semalume::Semver.match?("1.0.0", "<2.0.0, !=1.0.0")
    assert Semalume::Semver.match?("2.0.0", ">1.0.0, <=2.0.0")
    refute Semalume::Semver.match?("2.0.1", ">1.0.0, <=2.0.0")

    entries = [
      make_ref("language", "app", "1.0.0", "multi", embedded: []),
      make_ref("language", "app", "1.2.0", "multi", embedded: ["lib"]),
      make_ref("language", "app", "2.0.0", "multi", embedded: ["lib"]),
      make_ref("language", "lib", "1.0.0", "multi"),
      make_ref("language", "lib", "1.5.0", "multi"),
      make_ref("theme", "github", "1.0.0", "multi"),
      make_ref("theme", "github", "1.1.0", "multi"),
      make_ref("formatting", "json", "1.0.0", "multi"),
      make_ref("formatting", "json", "1.2.0", "multi")
    ]
    multi_dir = File.join(tmp, "multi-bundle")
    write_bundle_manifest(multi_dir, bundle_version: "1.0.0", entries: entries)

    second_dir = File.join(tmp, "multi-bundle-2")
    second_entries = [
      make_ref("language", "app", "1.3.0", "multi2", embedded: ["lib"]),
      make_ref("language", "lib", "1.5.0", "multi")
    ]
    write_bundle_manifest(second_dir, bundle_version: "1.1.0", entries: second_entries)

    cases = [
      ["caret", ">=1.0.0, <2.0.0", "1.2.0", ["app", "lib"]],
      ["range-not", ">=1.0.0, <2.0.0, !=1.2.0", "1.0.0", ["app"]],
      ["tilde", "~1.0.0", "1.0.0", ["app"]],
      ["any", "*", "2.0.0", ["app", "lib"]],
      ["exact", "=1.2.0", "1.2.0", ["app", "lib"]],
      ["gt-le", ">1.0.0, <=1.2.0", "1.2.0", ["app", "lib"]],
      ["caret-one", "^1.0.0", "1.2.0", ["app", "lib"]]
    ]
    cases.each do |name, constraint, expected_version, expected_ids|
      collection = {
        "kind" => "semalume.collection", "schema_version" => "1.0.0",
        "id" => "multi-#{name}", "version" => "1.0.0",
        "languages" => [{ "id" => "app", "version" => constraint }]
      }
      lock, = resolve!(tmp, "multi-#{name}", collection, [multi_dir])
      language_entries = lock["entries"].select { |entry| entry["kind"] == "language" }
      assert_equal expected_ids, language_entries.map { |entry| entry["id"] }, "#{name}: closure ids"
      app = language_entries.find { |entry| entry["id"] == "app" }
      assert_equal expected_version, app["version"], "#{name}: app version"
      lib = language_entries.find { |entry| entry["id"] == "lib" }
      assert_equal "1.5.0", lib["version"], "#{name}: embedded lib picks highest available" if lib
    end

    # themes/formatting pick highest matching version
    themed_collection = {
      "kind" => "semalume.collection", "schema_version" => "1.0.0",
      "id" => "multi-themed", "version" => "1.0.0",
      "themes" => [{ "id" => "github", "version" => "^1.0.0" }],
      "formatting" => [{ "id" => "json", "version" => "~1.0.0" }]
    }
    lock, = resolve!(tmp, "multi-themed", themed_collection, [multi_dir])
    assert_equal "1.1.0", lock["entries"].find { |entry| entry["kind"] == "theme" }["version"]
    assert_equal "1.0.0", lock["entries"].find { |entry| entry["kind"] == "formatting" }["version"]

    # multiple bundles: highest available version across bundles; lock records highest bundle_version
    collection = {
      "kind" => "semalume.collection", "schema_version" => "1.0.0",
      "id" => "multi-bundles", "version" => "1.0.0",
      "languages" => [{ "id" => "app", "version" => ">=1.0.0, <2.0.0" }]
    }
    lock, = resolve!(tmp, "multi-bundles", collection, [multi_dir, second_dir])
    app = lock["entries"].find { |entry| entry["id"] == "app" }
    assert_equal "1.3.0", app["version"]
    assert_equal "1.1.0", lock["bundle_version"]
    assert_equal "1.5.0", lock["entries"].find { |entry| entry["id"] == "lib" }["version"]
  end

  def test_registry_build(fixture, tmp)
    tarballs_dir = File.join(tmp, "registry-tarballs")
    bundle1 = File.join(tmp, "registry-bundle-1.0.0")
    tar1 = File.join(tarballs_dir, "1.0.0.tar.gz")
    build_bundle!(fixture, bundle1, tarball: tar1)
    bundle2 = File.join(tmp, "registry-bundle-1.1.0")
    tar2 = File.join(tarballs_dir, "1.1.0.tar.gz")
    stdout, stderr = build_bundle!(fixture, bundle2, tarball: tar2, bundle_version: "1.1.0")

    signature_path = write_json_file(File.join(tmp, "signature.json"),
                                     { "algorithm" => "ed25519", "key_id" => "test-key", "signature" => "AAAA" })
    out_path = File.join(tmp, "registry", "index.json")
    run_tool!(
      "build_registry.rb",
      "--bundle-dir", bundle1,
      "--bundle-dir", bundle2,
      "--tarball-dir", tarballs_dir,
      "--out", out_path,
      "--base-url", "https://www.semalume.org/data",
      "--registry-version", "1.0.0",
      "--signature", signature_path,
      "--mirror", "https://mirror.example.test/data"
    )
    run_tool!("validate_manifests.rb", out_path)
    registry = load_json(out_path)

    assert_equal "semalume.registry", registry["kind"]
    assert_equal "1.0.0", registry["schema_version"]
    assert_equal "1.0.0", registry["registry_version"]
    assert_equal "1.0.0", registry["vocabulary_version"]
    assert_equal [{ "algorithm" => "ed25519", "key_id" => "test-key", "signature" => "AAAA" }],
                 [registry["signature"]]
    assert_equal ["https://mirror.example.test/data"], registry["mirrors"]

    bundles = registry["bundles"]
    assert_equal %w[1.0.0 1.1.0], bundles.map { |bundle| bundle["bundle_version"] }, "bundles sorted by bundle_version"
    %w[1.0.0 1.1.0].zip([tar1, tar2]).each do |version, tar_path|
      item = bundles.find { |bundle| bundle["bundle_version"] == version }
      manifest = load_json(File.join(tmp, "registry-bundle-#{version}", "semalume.bundle.json"))
      assert_equal "1.0.0", item["vocabulary_version"]
      assert_equal({ "min" => "0.1.0", "max" => "1.0.0" }, item["runtime_compat"])
      assert_equal manifest["checksum"], item["checksum"]
      assert_equal "https://www.semalume.org/data/bundles/#{version}/semalume.bundle.json", item["manifest_url"]
      assert_equal "https://www.semalume.org/data/bundles/#{version}.tar.gz", item["tarball_url"]
      assert_equal Semalume::DataSupport.sha256_file(tar_path), item["tarball_sha256"]
    end

    artifacts = registry["artifacts"]
    assert_equal artifacts.sort_by { |artifact| [artifact["kind"], artifact["id"],
                                                   Semalume::Semver.sort_key(artifact["version"])] },
                 artifacts, "artifacts sorted by (kind, id, version)"
    assert_equal 8, artifacts.length, "artifacts deduplicated across bundles"
    assert_equal [["formatting", "json"], ["formatting", "yaml"],
                  ["language", "core"], ["language", "inner"], ["language", "json"], ["language", "outer"],
                  ["theme", "github"], ["theme", "solarized"]],
                 artifacts.map { |artifact| [artifact["kind"], artifact["id"]] }
    artifacts.each do |artifact|
      refute artifact.key?("provenance"), "registry artifacts carry provenance in the top-level list"
      assert artifact.key?("urls") && artifact.key?("file_sha256"), "registry artifact has urls + file_sha256"
    end
    outer = artifacts.find { |artifact| artifact["kind"] == "language" && artifact["id"] == "outer" }
    assert_equal ["core", "inner"], outer["embedded"]
    assert_equal fixture[:expected][:languages]["outer"][:semantics_checksum], outer["checksum"]
    assert_equal fixture[:expected][:languages]["outer"][:grammar_checksum], outer["grammar_checksum"]
    assert_equal fixture[:expected][:languages]["outer"][:source_hash], outer["source_hash"]
    assert_equal ["BSD-2-Clause"], outer["license"]

    vocabulary = registry["vocabulary"]
    assert_equal "1.0.0", vocabulary["version"]
    assert_equal fixture[:vocabulary_sha], vocabulary["sha256"]
    hex = fixture[:vocabulary_sha].sub(/\Asha256:/, "")
    assert_equal "https://www.semalume.org/data/objects/sha256/#{hex}/vocabulary.json", vocabulary["url"]

    assert_equal({ "BSD-2-Clause" => 3, "MIT" => 2 }, registry["licenses"], "licenses aggregation")

    provenance = registry["provenance"]
    ids = provenance.map { |record| record["id"] }
    assert_equal ids.sort, ids, "provenance sorted by id"
    assert_equal 6, provenance.length, "provenance deduplicated (4 languages + 2 themes)"
    outer_provenance = provenance.find { |record| record["id"] == "outer" }
    assert_equal fixture[:expected][:languages]["outer"][:provenance], outer_provenance["provenance"]

    # missing tarball is an actionable error
    _stdout, stderr, code = run_tool("build_registry.rb", "--bundle-dir", bundle1,
                                     "--out", File.join(tmp, "registry", "no-tarball.json"))
    assert_equal 1, code
    assert_includes stderr, "no tarball for bundle_version 1.0.0"
  end

  def test_data_manifest(tmp)
    root = File.join(tmp, "canonical-data")
    FileUtils.mkdir_p(File.join(root, "artifacts", "languages", "json"))
    FileUtils.mkdir_p(File.join(root, "registry", "bundles", "1.0.0"))
    File.write(File.join(root, "artifacts", "languages", "json", "json.package.json"), '{"id":"json"}\n')
    File.write(File.join(root, "registry", "index.json"), '{"kind":"semalume.registry"}\n')

    stdout, _stderr, code = run_tool(
      "data_manifest.rb", "create", "--root", root,
      "--bundle-version", "1.0.0", "--registry-version", "1.0.0",
      "--source", "grammars=semalume/grammars@abc123",
      "--tool", "compiler=0.1.4", "--tool", "parsanol=1.8.20.7"
    )
    assert_equal 0, code
    assert_includes stdout, "wrote"
    manifest_path = File.join(root, "manifest.json")
    manifest = load_json(manifest_path)
    assert_equal "semalume.data-build", manifest["kind"]
    assert_equal "sha256:abc123", "sha256:#{manifest.dig("sources", "grammars", "commit")}"
    assert_equal 1, manifest.dig("trees", "artifacts", "files")
    assert_equal 1, manifest.dig("trees", "registry", "files")
    assert_equal 2, manifest["files"].length
    assert manifest["checksum"].start_with?("sha256:")
    assert_equal DataManifest.provenance("1.0.0"), manifest["provenance"], "provenance pointers recorded"
    assert_equal "https://slsa.dev/provenance/v1",
                 manifest.dig("provenance", "attestation", "predicate_type")
    assert_includes manifest.dig("provenance", "attestation", "subjects"),
                    "registry/bundles/1.0.0.tar.gz"
    assert_includes manifest.dig("provenance", "attestation", "verify"),
                    "--signer-workflow semalume/grammars/.github/workflows/data-build.yml"
    sums = File.read(File.join(root, "SHA256SUMS"))
    assert_equal 2, sums.lines.length
    assert sums.lines.all? { |line| line.match?(/\A[0-9a-f]{64}  \S/) }

    first_bytes = File.binread(manifest_path)
    run_tool!("data_manifest.rb", "create", "--root", root,
              "--bundle-version", "1.0.0", "--registry-version", "1.0.0",
              "--source", "grammars=semalume/grammars@abc123",
              "--tool", "compiler=0.1.4", "--tool", "parsanol=1.8.20.7")
    assert_equal first_bytes, File.binread(manifest_path), "manifest build is deterministic"

    stdout, _stderr, code = run_tool("data_manifest.rb", "verify", "--root", root)
    assert_equal 0, code
    assert_includes stdout, "verified"

    target = File.join(root, "registry", "index.json")
    original = File.binread(target)
    File.write(target, '{"kind":"tampered"}\n')
    _stdout, stderr, code = run_tool("data_manifest.rb", "verify", "--root", root)
    assert_equal 1, code
    assert_includes stderr, "registry/index.json"
    File.write(target, original)
    assert_equal 0, run_tool("data_manifest.rb", "verify", "--root", root).last

    extra = File.join(root, "artifacts", "unexpected.txt")
    File.write(extra, "extra")
    _stdout, stderr, code = run_tool("data_manifest.rb", "verify", "--root", root)
    assert_equal 1, code
    assert_includes stderr, "unexpected payload file"
    FileUtils.rm_f(extra)

    original_manifest = File.binread(manifest_path)
    tampered = load_json(manifest_path)
    tampered["provenance"]["attestation"]["verify"] = "true"
    tampered = Semalume::CanonicalJSON.with_checksum(tampered)
    File.write(manifest_path, Semalume::CanonicalJSON.pretty(tampered))
    _stdout, stderr, code = run_tool("data_manifest.rb", "verify", "--root", root)
    assert_equal 1, code
    assert_includes stderr, "provenance"
    File.write(manifest_path, original_manifest)
    assert_equal 0, run_tool("data_manifest.rb", "verify", "--root", root).last

    File.write(File.join(root, "SHA256SUMS"), "tampered\n")
    _stdout, stderr, code = run_tool("data_manifest.rb", "verify", "--root", root)
    assert_equal 1, code
    assert_includes stderr, "SHA256SUMS"
  end

  def test_local_artifacts_smoke(tmp)
    languages_dir = File.join(REAL_ARTIFACTS, "languages")
    json_dir = File.join(languages_dir, "json")
    json_files = %w[json.package.json json.parg.json json.smls.json].map { |name| File.join(json_dir, name) }
    unless json_files.all? { |path| File.file?(path) }
      return :skipped
    end

    artifacts = File.join(tmp, "real-subset-artifacts")
    FileUtils.mkdir_p(File.join(artifacts, "languages", "json"))
    json_files.each { |path| FileUtils.cp(path, File.join(artifacts, "languages", "json", File.basename(path))) }
    if File.file?(File.join(REAL_ARTIFACTS, "vocabulary.json"))
      FileUtils.cp(File.join(REAL_ARTIFACTS, "vocabulary.json"), File.join(artifacts, "vocabulary.json"))
    end
    theme = File.join(REAL_ARTIFACTS, "themes", "github.smlt.json")
    if File.file?(theme)
      FileUtils.mkdir_p(File.join(artifacts, "themes"))
      FileUtils.cp(theme, File.join(artifacts, "themes", "github.smlt.json"))
    end
    formatting = File.join(REAL_ARTIFACTS, "formatting", "json.smlf.json")
    if File.file?(formatting)
      FileUtils.mkdir_p(File.join(artifacts, "formatting"))
      FileUtils.cp(formatting, File.join(artifacts, "formatting", "json.smlf.json"))
    end

    out_dir = File.join(tmp, "real-subset-bundle")
    stdout, stderr, code = run_tool(
      "build_bundle.rb",
      "--artifacts", artifacts,
      "--grammars-dir", REAL_GRAMMARS,
      "--themes-dir", REAL_THEMES,
      "--out", out_dir
    )
    raise AssertionFailed, "real artifact subset build failed: #{stderr}" unless code.zero?

    manifest_path = File.join(out_dir, "semalume.bundle.json")
    run_tool!("validate_manifests.rb", manifest_path)
    manifest = load_json(manifest_path)
    language = manifest["entries"].find { |entry| entry["kind"] == "language" }
    assert_equal "json", language["id"]
    package = load_json(json_files[0])
    expected_checksum = package.dig("artifacts", "semantics", "checksum")
    expected_checksum = "sha256:#{expected_checksum}" unless expected_checksum.start_with?("sha256:")
    assert_equal expected_checksum, language["checksum"]
    assert_sha_value language["file_sha256"]["semantics"], "real json semantics file sha"
    assert_equal File.binread(json_files[1]), File.binread(File.join(out_dir, language["files"]["grammar"]))
    :ran
  end

  # ---------------------------------------------------------------- runner

  def test_compiled_plan_role(fixture, tmp)
    compiled_dir = File.join(tmp, "compiled-plans")
    FileUtils.mkdir_p(compiled_dir)
    plan = compiled_plan_fixture("json", fixture[:expected][:languages]["json"])
    write_json_file(File.join(compiled_dir, "json.json"), plan)
    standalone = write_json_file(File.join(tmp, "standalone.plan.json"), plan)
    stdout, = run_tool!("validate_manifests.rb", standalone)
    assert_includes stdout, "valid:"

    bad_plan = Marshal.load(Marshal.dump(plan))
    bad_plan["checksum"] = sha_tag("wrong")
    bad_path = write_json_file(File.join(tmp, "bad.plan.json"), bad_plan)
    _stdout, stderr, code = run_tool("validate_manifests.rb", bad_path)
    assert_equal 1, code, "tampered compiled plan checksum must fail validation"
    assert_includes stderr, "checksum mismatch"

    bundle_dir = File.join(tmp, "bundle-compiled")
    tar_path = File.join(tmp, "tarballs-compiled", "1.0.0.tar.gz")
    build_bundle!(fixture, bundle_dir, tarball: tar_path, compiled_dir: compiled_dir)
    manifest = load_json(File.join(bundle_dir, "semalume.bundle.json"))
    run_tool!("validate_manifests.rb", File.join(bundle_dir, "semalume.bundle.json"))
    languages = manifest["entries"].select { |entry| entry["kind"] == "language" }
    json_entry = languages.find { |entry| entry["id"] == "json" }
    core_entry = languages.find { |entry| entry["id"] == "core" }
    assert_equal "languages/json/json.compiled.json", json_entry["files"]["compiled"]
    assert_equal nil, core_entry["files"]["compiled"], "languages without a supplied plan omit the role"
    compiled_file = File.join(bundle_dir, json_entry["files"]["compiled"])
    assert File.file?(compiled_file), "compiled plan file must be copied into the bundle"
    compiled_sha = Semalume::DataSupport.sha256_file(compiled_file)
    assert_equal compiled_sha, json_entry["file_sha256"]["compiled"], "compiled plan file_sha256"
    assert_equal Semalume::DataSupport.object_url("https://www.semalume.org/data", compiled_sha, "json.compiled.json"),
                 json_entry["urls"]["compiled"], "compiled plan content-addressed URL"
    expected_names = ["semalume.bundle.json", "vocabulary.json"] +
                     manifest["entries"].flat_map { |entry| entry["files"].values }
    inspect_tarball(tar_path, expected_names)

    registry_path = File.join(tmp, "registry-compiled.json")
    run_tool!("build_registry.rb", "--bundle-dir", bundle_dir, "--tarball", tar_path,
              "--out", registry_path, "--base-url", "https://www.semalume.org/data")
    registry = load_json(registry_path)
    json_ref = registry["artifacts"].find { |entry| entry["kind"] == "language" && entry["id"] == "json" }
    assert_equal "languages/json/json.compiled.json", json_ref["files"]["compiled"]
    assert_equal compiled_sha, json_ref["file_sha256"]["compiled"]
    assert_equal json_entry["urls"]["compiled"], json_ref["urls"]["compiled"]

    wrong = compiled_plan_fixture("json", fixture[:expected][:languages]["json"])
    wrong["sources"][0]["grammar_checksum"] = sha_tag("not-the-artifact")
    wrong = Semalume::CanonicalJSON.with_checksum(wrong)
    write_json_file(File.join(compiled_dir, "json.json"), wrong)
    _stdout, stderr, code = run_tool("build_bundle.rb",
                                     "--artifacts", fixture[:artifacts],
                                     "--grammars-dir", fixture[:grammars],
                                     "--themes-dir", fixture[:themes],
                                     "--out", File.join(tmp, "bundle-bad-plan"),
                                     "--compiled-dir", compiled_dir)
    assert_equal 1, code, "mismatched plan provenance must fail closed"
    assert_includes stderr, "grammar_checksum"

    bad_json_path = File.join(compiled_dir, "json.json")
    File.write(bad_json_path, "{not json")
    _stdout, stderr, code = run_tool("build_bundle.rb",
                                     "--artifacts", fixture[:artifacts],
                                     "--grammars-dir", fixture[:grammars],
                                     "--themes-dir", fixture[:themes],
                                     "--out", File.join(tmp, "bundle-invalid-plan"),
                                     "--compiled-dir", compiled_dir)
    assert_equal 1, code, "malformed compiled plan must fail closed"
    assert_includes stderr, "invalid JSON"
  end

  def test(name)
    yield
    puts "ok - #{name}"
    true
  rescue AssertionFailed => e
    puts "not ok - #{name}: #{e.message}"
    false
  rescue StandardError => e
    puts "not ok - #{name}: #{e.class}: #{e.message}"
    e.backtrace.first(4).each { |line| puts "  #{line}" }
    false
  end

  def main
    failures = 0
    Dir.mktmpdir("semalume-data-test-") do |tmp|
      fixture = build_fixture(File.join(tmp, "fixture"))
      bundle_dir = File.join(tmp, "bundle")
      tar_path = File.join(tmp, "tarballs", "1.0.0.tar.gz")
      build_bundle!(fixture, bundle_dir, tarball: tar_path)

      failures += 1 unless test("bundle build, checksum, tarball determinism, closure") do
        test_bundle_build(fixture, tmp, bundle_dir, tar_path)
      end
      failures += 1 unless test("compiled plan role: bundle/registry/validation") do
        test_compiled_plan_role(fixture, tmp)
      end
      failures += 1 unless test("validate_manifests: schemas, positive and negative cases") do
        test_validate_manifests(fixture, tmp, bundle_dir)
      end
      failures += 1 unless test("resolve_collection: constraints, aliases, closure, lockfile") do
        test_resolve_collection(fixture, tmp, bundle_dir)
      end
      failures += 1 unless test("resolve_collection --verify: deterministic mismatch detection") do
        test_verify_mismatches(fixture, tmp, bundle_dir)
      end
      failures += 1 unless test("semver constraints and multi-version resolution") do
        test_semver_and_multi_version_resolution(fixture, tmp)
      end
      failures += 1 unless test("build_registry: aggregation, ordering, validation") do
        test_registry_build(fixture, tmp)
      end
      failures += 1 unless test("data_manifest: canonical artifact checksums and verification") do
        test_data_manifest(tmp)
      end
      local_result = nil
      failures += 1 unless test("local build artifacts smoke (if present)") do
        local_result = test_local_artifacts_smoke(tmp)
      end
      puts "skip - local build artifacts not present" if local_result == :skipped
    end

    if failures.zero?
      puts "all data distribution tests passed"
      0
    else
      puts "#{failures} test(s) failed"
      1
    end
  end
end

exit(TestDataDistribution.main) if $PROGRAM_NAME == __FILE__
