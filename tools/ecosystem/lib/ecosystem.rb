# frozen_string_literal: true

# Shared helpers for ecosystem importers/mappers (TextMate scopes, Prism
# tokens, Lezer tags, tree-sitter highlight captures, ANTLR lexers): TSV
# mapping loading, vocabulary role validation, and deterministic JSON output.

require "json"
require_relative "../../lib/canonical_json"

module Ecosystem
  ROOT = File.expand_path("../../..", __dir__)
  DEFAULT_VOCABULARY = File.join(ROOT, "vocabulary", "semalume-vocabulary.json")
  MAPPING_DIR = File.join(ROOT, "mapping", "ecosystem")

  module_function

  # Loads a TSV mapping with a header row (key, role, modifiers, notes).
  # Lines are returned in file order with their source index.
  def load_mapping(path)
    lines = File.readlines(path, chomp: true).reject { |line| line.empty? || line.start_with?("#") }
    header = lines.shift&.split("\t", -1)
    raise ArgumentError, "#{path}: missing header row" unless header && header.length >= 2

    entries = []
    index = {}
    lines.each_with_index do |line, position|
      columns = line.split("\t", -1)
      key = columns[0].to_s.strip
      role = columns[1].to_s.strip
      next if key.empty? || role.empty?

      entry = {
        key: key,
        role: role,
        modifiers: columns[2].to_s.strip.split(/[\s,]+/).reject(&:empty?),
        order: position,
      }
      entries << entry
      index[key] = entry
    end
    { path: path, entries: entries, index: index }
  end

  # Exact match first, then longest dot-separated prefix (TextMate-style
  # scope selectors such as `keyword.control.js` -> `keyword.control`).
  def resolve_dotted(mapping, candidate)
    index = mapping[:index]
    return index[candidate] if index.key?(candidate)

    parts = candidate.split(".")
    (parts.length - 1).downto(1) do |length|
      entry = index[parts[0, length].join(".")]
      return entry if entry
    end
    nil
  end

  # Maps a TextMate-style selector: descendant selectors take the last
  # component; leading `-` exclusion markers are stripped.
  def resolve_selector(mapping, selector)
    candidate = selector.split(/\s+/).last.to_s.delete_prefix("-")
    resolve_dotted(mapping, candidate)
  end

  def vocabulary_roles(path = DEFAULT_VOCABULARY)
    data = JSON.parse(File.read(path))
    data.fetch("roles").map { |role| role.is_a?(Hash) ? role["name"] : role }
  end

  def validate_roles!(entries, roles, label)
    unknown = entries.map { |entry| entry.is_a?(Hash) ? entry[:role] || entry["role"] : entry }.compact.uniq - roles
    return true if unknown.empty?

    raise ArgumentError, "#{label}: unknown Semalume roles: #{unknown.inspect}"
  end

  def write_json(path, object)
    require "fileutils"
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, Semalume::CanonicalJSON.pretty(object))
    path
  end

  def read_lines(path)
    File.readlines(path, chomp: true).map(&:strip).reject { |line| line.empty? || line.start_with?("#") }
  end
end
