#!/usr/bin/env ruby
# frozen_string_literal: true

# Checks that a ported language's semantic roles match the pinned Pygments
# lexer's token stream for every corpus case, byte for byte. Pygments token
# types are mapped through the shared Pygments-token -> semantic-role table;
# token boundaries may differ, so the comparison is per input byte.

require "json"
require "open3"
require "optparse"
require "tempfile"

module PygmentsParity
  PY_DUMP = <<~'PY'
    import json, sys
    from pygments.lexers import get_lexer_by_name

    payload = json.load(sys.stdin)
    mapping = {}
    for i, line in enumerate(open(payload["mapping"])):
        if i == 0:
            continue
        parts = line.rstrip("\n").split("\t")
        if len(parts) >= 2:
            mapping[parts[0]] = parts[1]

    def role_for(token):
        t = token
        while t is not None:
            name = str(t)
            if name in mapping:
                return mapping[name]
            t = t.parent
        return "unmapped:" + str(token)

    lexer = get_lexer_by_name(payload["alias"], stripnl=False, ensurenl=False)
    results = []
    for text in payload["inputs"]:
        roles = []
        for token, value in lexer.get_tokens(text):
            role = role_for(token)
            roles.extend([role] * len(value.encode("utf-8")))
        results.append(roles)
    print(json.dumps(results))
  PY

  module_function

  def pygments_roles(alias_name, inputs, mapping)
    payload = JSON.generate({ "alias" => alias_name, "inputs" => inputs, "mapping" => mapping })
    stdout, stderr, status = Open3.capture3("python3", "-c", PY_DUMP, stdin_data: payload)
    raise "pygments dump failed: #{stderr}" unless status.success?

    JSON.parse(stdout)
  end

  def semalume_roles(bin, grammar, classification, input)
    Tempfile.create(["semalume-input", ".txt"]) do |file|
      file.binmode
      file.write(input)
      file.flush
      stdout, stderr, status = Open3.capture3(
        bin, "tokenize", "--grammar", grammar, "--classification", classification, "--input", file.path
      )
      raise "semalume-rs tokenize failed: #{stderr}" unless status.success?

      data = JSON.parse(stdout)
      roles = Array.new(input.bytesize, nil)
      data.fetch("tokens").each do |token|
        (token["offset"]...(token["offset"] + token["length"])).each { |i| roles[i] = token["role"] }
      end
      roles
    end
  end

  def main(argv)
    options = {
      build_dir: File.expand_path("../../build/artifacts/languages", __dir__),
      semalume_bin: File.expand_path("../../semalume-rs/target/release/semalume-rs", __dir__),
      mapping: File.expand_path("../../themes/mapping/pygments-tokens.tsv", __dir__),
      alias: nil,
      cases: nil,
      out_dir: File.expand_path("../languages", __dir__),
    }
    OptionParser.new do |parser|
      parser.on("--language ID") { |value| options[:language] = value }
      parser.on("--alias NAME") { |value| options[:alias] = value }
      parser.on("--cases PATH") { |value| options[:cases] = value }
      parser.on("--build-dir DIR") { |value| options[:build_dir] = value }
      parser.on("--out-dir DIR") { |value| options[:out_dir] = value }
      parser.on("--semalume-bin PATH") { |value| options[:semalume_bin] = value }
      parser.on("--mapping PATH") { |value| options[:mapping] = value }
    end.parse!(argv)
    language = options[:language] || raise("--language ID is required")
    alias_name = options[:alias] || language
    cases_path = options[:cases] || File.join(options[:out_dir], language, "corpus", "cases.json")
    cases = JSON.parse(File.read(cases_path))
    # Pygments preprocesses input by normalizing CRLF/CR to LF; compare on the
    # same normalized text so offsets align.
    inputs = cases.map { |entry| entry["input"].to_s.gsub("\r\n", "\n").gsub("\r", "\n") }
    expected = pygments_roles(alias_name, inputs, options[:mapping])
    grammar = File.join(options[:build_dir], language, "#{language}.parg.json")
    classification = File.join(options[:build_dir], language, "#{language}.smls.json")

    total_mismatches = 0
    cases.each_with_index do |entry, index|
      actual = semalume_roles(options[:semalume_bin], grammar, classification, inputs[index])
      want = expected[index]
      mismatches = []
      if want.length == actual.length
        want.each_with_index do |role, offset|
          next if role == actual[offset]

          mismatches << [offset, inputs[index].byteslice(offset..).to_s, role, actual[offset]]
        end
      else
        mismatches << [0, "length mismatch #{want.length} vs #{actual.length}", nil, nil]
      end
      next if mismatches.empty?

      total_mismatches += mismatches.length
      puts "#{entry['name']}: #{mismatches.length} mismatching byte(s)"
      mismatches.first(5).each do |offset, text, role, got|
        puts "  offset #{offset} #{text.inspect[0, 24]}: pygments=#{role} semalume=#{got}"
      end
    end
    if total_mismatches.zero?
      puts "pygments parity: #{language} #{cases.size} case(s), 0 mismatching bytes"
      0
    else
      puts "pygments parity: #{language} #{cases.size} case(s), #{total_mismatches} mismatching byte(s)"
      1
    end
  end
end

exit(PygmentsParity.main(ARGV)) if $PROGRAM_NAME == __FILE__
