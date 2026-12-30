#!/usr/bin/env ruby
# frozen_string_literal: true

# Self-test for the shared fail-closed embed/delegate/literate closure helper.

require "fileutils"
require "json"
require "tmpdir"
require_relative "lib/language_closure"

FAILURES = []

def test(name)
  yield
  puts "ok - #{name}"
rescue StandardError => error
  puts "FAIL - #{name}: #{error.class}: #{error.message}"
  FAILURES << name
end

def check(condition, message)
  raise message unless condition
end

def write(root, id, smls)
  dir = File.join(root, "languages", id)
  FileUtils.mkdir_p(dir)
  File.write(File.join(dir, "#{id}.smls"), smls)
  dir
end

test "source dependencies cover embeds and delegate composition" do
  Dir.mktmpdir do |root|
    write(root, "base", "semalume_semantics \"1.0\" language base {\n  grammar \"base.parg\" entry \"main\"\n}\n")
    write(root, "child", "semalume_semantics \"1.0\" language child {\n  grammar \"child.parg\" entry \"main\"\n  embed SCRIPT_BODY with grammar \"../base/base.parg\" entry \"main\"\n}\n")
    write(root, "mixed", "semalume_semantics \"1.0\" language mixed {\n  grammar \"mixed.parg\" entry \"main\"\n  delegate root \"../child/child.parg\" entry \"main\" language \"../base/base.parg\" entry \"main\" needle \"other\"\n}\n")
    check(LanguageClosure.source_dependency_ids(root, "mixed") == %w[child base],
          "delegate root/language ids extracted")
    check(LanguageClosure.source_closure(root, %w[mixed]) == %w[base child mixed],
          "transitive source closure is sorted and complete")
  end
end

test "source dependencies cover literate composition" do
  Dir.mktmpdir do |root|
    write(root, "base_lang", "semalume_semantics \"1.0\" language base_lang {\n  grammar \"base_lang.parg\" entry \"main\"\n}\n")
    write(root, "tex_lang", "semalume_semantics \"1.0\" language tex_lang {\n  grammar \"tex_lang.parg\" entry \"main\"\n}\n")
    write(root, "literate_lang", "semalume_semantics \"1.0\" language literate_lang {\n  grammar \"literate_lang.parg\" entry \"main\"\n  literate base \"../base_lang/base_lang.parg\" entry \"main\" tex \"../tex_lang/tex_lang.parg\" entry \"main\" style \"latex\"\n}\n")
    check(LanguageClosure.source_dependency_ids(root, "literate_lang") == %w[base_lang tex_lang],
          "literate base/tex ids extracted")
    check(LanguageClosure.source_closure(root, %w[literate_lang]) == %w[base_lang literate_lang tex_lang],
          "literate dependencies are part of the closure")
  end
end

test "source closure fails closed on missing dependencies" do
  Dir.mktmpdir do |root|
    write(root, "orphan", "semalume_semantics \"1.0\" language orphan {\n  grammar \"orphan.parg\" entry \"main\"\n  embed BODY with grammar \"../ghost/ghost.parg\" entry \"main\"\n}\n")
    begin
      LanguageClosure.source_closure(root, %w[orphan])
      raise "missing dependency language must raise"
    rescue RuntimeError => error
      check(error.message.include?("ghost"), "error names the missing language: #{error.message}")
    end
  end
end

test "compiled dependencies cover delegating and literate kinds" do
  delegating = { "embedded" => [{ "language" => "a" }],
                 "delegate" => { "kind" => "delegating",
                                 "root" => { "language" => "root_lang" },
                                 "language" => { "language" => "needle_lang" } } }
  check(LanguageClosure.compiled_dependency_ids(delegating).sort == %w[a needle_lang root_lang],
        "delegating refs extracted")
  literate = { "delegate" => { "kind" => "literate",
                               "base" => { "language" => "base_lang" },
                               "tex" => { "language" => "tex_lang" } } }
  check(LanguageClosure.compiled_dependency_ids(literate).sort == %w[base_lang tex_lang],
        "literate refs extracted")
  begin
    LanguageClosure.compiled_dependency_ids({ "delegate" => { "kind" => "mystery" } })
    raise "unknown delegate kind must raise"
  rescue RuntimeError => error
    check(error.message.include?("mystery"), "unknown kind reported: #{error.message}")
  end
end

test "compiled closure raises when an artifact is missing" do
  loader = lambda do |id|
    raise "missing #{id}" if id == "ghost"

    { "embedded" => [{ "language" => id == "start" ? "ghost" : "start" }] }
  end
  begin
    LanguageClosure.compiled_closure("start", loader)
    raise "missing compiled artifact must raise"
  rescue RuntimeError => error
    check(error.message.include?("ghost"), "error names the missing artifact: #{error.message}")
  end
end

puts "language closure tests: #{FAILURES.empty? ? 'all passed' : "#{FAILURES.length} failed"}"
exit(FAILURES.empty? ? 0 : 1)
