# frozen_string_literal: true

# One fail-closed embedded/delegate/literate closure helper shared by the CI
# dependency scan, the runtime replay and the bundle builder.
#
# Dependencies come from two representations of the same information:
# - `.smls` sources: `embed <capture> with grammar "../<id>/<id>.parg" ...`
#   lines, `delegate root ".../<id>/..." language ".../<id>/..." ...` lines
#   and `literate base ".../<id>/..." tex ".../<id>/..." ...` lines;
# - compiled `<id>.smls.json` packages: an `embedded` array plus a `delegate`
#   object with `kind: "delegating"` (root/language) or `kind: "literate"`
#   (base/tex).
#
# Both are fail-closed: a missing source, an unknown dependency kind, a
# dependency language without a directory/semantics source, or a compiled
# dependency without artifacts raise instead of being skipped silently.
module LanguageClosure
  GRAMMAR_REF = %r{"\.\./([A-Za-z0-9_]+)/[^"]+\.parg"}

  module_function

  # Dependency ids referenced by one `.smls` source (embed, delegate and
  # literate lines).
  def source_dependency_ids(root, id)
    path = File.join(root, "languages", id, "#{id}.smls")
    raise "missing semantics source #{path}" unless File.file?(path)

    deps = []
    File.foreach(path) do |line|
      text = line.split("#").first.to_s
      next unless text.match?(/\A\s*(embed|delegate|literate)\s/)

      deps.concat(text.scan(GRAMMAR_REF).map(&:first))
    end
    deps.uniq
  end

  # Transitive closure over `.smls` sources; raises when any dependency
  # language has no language directory or no semantics source.
  def source_closure(root, ids)
    seen = {}
    queue = Array(ids).dup
    until queue.empty?
      id = queue.shift
      next if seen[id]

      dir = File.join(root, "languages", id)
      raise "dependency language has no directory: languages/#{id}" unless File.directory?(dir)

      seen[id] = true
      queue.concat(source_dependency_ids(root, id) - seen.keys)
    end
    seen.keys.sort
  end

  # Dependency ids referenced by one compiled semantics package; an unknown
  # delegate kind is a hard error, never an empty fallback.
  def compiled_dependency_ids(artifact)
    ids = Array(artifact["embedded"]).filter_map do |embed|
      embed.is_a?(Hash) ? embed["language"] : nil
    end
    delegate = artifact["delegate"]
    if delegate.is_a?(Hash)
      refs = case delegate["kind"]
             when "delegating" then [delegate["root"], delegate["language"]]
             when "literate" then [delegate["base"], delegate["tex"]]
             else raise "unknown delegate kind: #{delegate["kind"].inspect}"
             end
      refs.each do |ref|
        raise "delegate reference without a language: #{ref.inspect}" unless ref.is_a?(Hash) && ref["language"].is_a?(String) && !ref["language"].empty?

        ids << ref["language"]
      end
    end
    ids.reject { |id| id.nil? || id.empty? }.uniq
  end

  # Transitive closure over compiled semantics packages. `artifact_for` loads
  # the compiled package for an id; the loader (or the traversal) raises when
  # an artifact is missing, and every dependency must resolve.
  def compiled_closure(language_id, artifact_for)
    start = artifact_for.call(language_id)
    raise "semantics package for #{language_id.inspect} not found" unless start

    result = []
    visited = { language_id => true }
    queue = compiled_dependency_ids(start)
    until queue.empty?
      current = queue.shift
      next if visited[current]

      visited[current] = true
      artifact = artifact_for.call(current)
      raise "dependency semantics package #{current.inspect} (required by #{language_id.inspect}) not found" unless artifact

      result << current
      compiled_dependency_ids(artifact).each { |nested| queue << nested }
    end
    result.sort
  end
end
