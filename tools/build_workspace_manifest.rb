#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "optparse"
require "pathname"

module WorkspaceManifestBuilder
  ROOT = File.expand_path("..", __dir__)
  WORKSPACE = File.expand_path("..", ROOT)

  module_function

  def build(languages:, artifacts_dir:, output_path:, index_cache: nil)
    output_dir = File.dirname(File.expand_path(output_path))
    entries = languages.map do |id|
      language_dir = File.join(ROOT, "languages", id)
      source_manifest = File.join(language_dir, "manifest.json")
      raise "missing language manifest: #{source_manifest}" unless File.file?(source_manifest)

      parsed = JSON.parse(File.read(source_manifest))
      grammar = File.join(artifacts_dir, "languages", id, "#{id}.parg.json")
      classification = File.join(artifacts_dir, "languages", id, "#{id}.smls.json")
      raise "missing grammar artifact: #{grammar}" unless File.file?(grammar)
      raise "missing classification artifact: #{classification}" unless File.file?(classification)

      filenames = Array(parsed["filenames"]).map(&:to_s)
      extensions = filenames.filter_map do |pattern|
        match = /\A\*\.(.+)\z/.match(pattern)
        match ? ".#{match[1].downcase}" : nil
      end.uniq.sort
      {
        "id" => id,
        "grammar" => relative(grammar, output_dir),
        "classification" => relative(classification, output_dir),
        "entry" => parsed["default_entry"] || Array(parsed["entries"]).first&.fetch("name", nil),
        "filenames" => filenames,
        "extensions" => extensions
      }.compact
    end

    manifest = {
      "kind" => "semalume.workspace",
      "schema_version" => "1.0.0",
      "languages" => entries
    }
    manifest["index_cache"] = index_cache if index_cache
    manifest
  end

  def relative(path, base)
    expanded = File.expand_path(path)
    rel = Pathname.new(expanded).relative_path_from(Pathname.new(File.expand_path(base))).to_s
    rel.start_with?("..") ? expanded : rel
  end

  def main
    languages = []
    artifacts_dir = File.join(WORKSPACE, "build", "artifacts")
    output = nil
    index_cache = nil
    OptionParser.new do |opts|
      opts.banner = "usage: build_workspace_manifest.rb --languages id[,id...] --output FILE [--artifacts DIR] [--index-cache PATH]"
      opts.on("--languages LIST", "Comma-separated language ids") { |v| languages = v.split(",").map(&:strip).reject(&:empty?) }
      opts.on("--artifacts DIR", "Compiled artifacts directory") { |v| artifacts_dir = File.expand_path(v) }
      opts.on("--output FILE", "Workspace manifest path") { |v| output = File.expand_path(v) }
      opts.on("--index-cache PATH", "Optional semantic-index cache path") { |v| index_cache = v }
    end.parse!
    raise "--languages is required" if languages.empty?
    raise "--output is required" if output.nil?

    manifest = build(languages: languages, artifacts_dir: artifacts_dir, output_path: output, index_cache: index_cache)
    File.write(output, JSON.pretty_generate(manifest) + "\n")
    puts "workspace manifest: #{languages.length} languages -> #{output}"
    0
  end
end

exit(WorkspaceManifestBuilder.main) if $PROGRAM_NAME == __FILE__
