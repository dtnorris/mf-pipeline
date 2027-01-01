# frozen_string_literal: true

require "minitest/autorun"
require "minitest/mock"
require "open3"
require "tmpdir"
require "yaml"
require "json"
require "digest"
require_relative "template"
require_relative "../../lib/nmc/cli"

# Exercise the CLI against an isolated library and catalog for each test.
class CLITest < Minitest::Test
  BIN = File.expand_path("../../bin/nmc", __dir__)
  FIRST = "Volume A"
  SECOND = "Volume B"

  # Populate a public synthetic library. Propagate fixture and IO failures.
  def setup
    @root = Dir.mktmpdir("stage-one-")
    %w[work catalog sources].each { |name| Dir.mkdir(path(name)) }
    Template.write(path("blank.xlsx"))
    write("config.yml", {
      "work" => "work", "catalog" => "catalog", "library" => "library.yml",
      "template" => "blank.xlsx", "source_root" => "sources", "registry" => "registry.yml"
    })
    write("registry.yml", {
      "schema_version" => "adventurefinder-source-registry/v0.1",
      "sources" => { FIRST => { "file" => "a.md" }, SECOND => { "file" => "b.md" } }
    })
    @library = []
    add(FIRST, "a", page(7, "003", block("Profile A") + block("Profile B")), %w[A B])
    add(SECOND, "b", page(2, "1", block("Profile A")), ["A"])
  end

  # Remove only this test's files, including any interrupted candidate.
  def teardown
    FileUtils.remove_entry(@root)
  end

  # Return a path under the isolated fixture root.
  def path(*parts)
    File.join(@root, *parts)
  end

  # Write a data-only YAML fixture or let its filesystem error fail the test.
  def write(file, value)
    File.write(path(file), YAML.dump(value))
  end

  # Build one structural profile, without using a proprietary example.
  def block(title)
    "#{title}\nSmall Beast, Unaligned\nArmor Class 10\nHit Points 1\nSpeed 1 ft.\nACTIONS\nTest. Text.\n"
  end

  # Return a Markdown leaf with independent physical and optional print labels.
  def page(pdf, printed, text)
    marker = "<!-- Printed Page #{printed} -->\n" if printed
    "<!-- PDF Page #{pdf} -->\n#{marker}#{text}"
  end

  # Create or replace a source and its independently specified inventory.
  # Return the Markdown bytes so tests can derive exact correction offsets.
  def add(book, file, content, suffixes)
    File.write(path("sources", "#{file}.md"), content)
    index = suffixes.map { |title| { "indexed" => "list", "name" => "Profile #{title}", "index_page" => "i" } }
    File.write(path("#{file}.json"), JSON.generate(index))
    @library.reject! { |item| item["Name"] == book }
    @library << { "Name" => book, "Publisher" => "Fixture", "edition" => book,
                  "file" => "#{file}.md", "sha256" => Digest::SHA256.hexdigest(content),
                  "index" => "#{file}.json", "indexes" => { "list" => index.size } }
    write("library.yml", @library)
    content
  end

  # Run an argument list in process. Restore CLI settings even on failure.
  # Return output, diagnostics and status, propagating unexpected exceptions.
  def run_cli(args)
    previous_config = ENV["NMC_CONFIG"]
    mask = File.umask
    ENV["NMC_CONFIG"] = path("config.yml")
    status = nil
    output, errors = capture_io { status = NMC::CLI.run(args) }
    [output, errors, status]
  ensure
    ENV["NMC_CONFIG"] = previous_config
    File.umask(mask)
  end

  # Optionally exercise the executable. Check status and stderr in either
  # path and return the parsed JSON response, failing on malformed output.
  def cli(code, *args, external: false)
    args << "--json"
    if external
      env = { "NMC_CONFIG" => path("config.yml") }
      output, errors, process = Open3.capture3(env, RbConfig.ruby, BIN, *args)
      status = process.exitstatus
    else
      output, errors, status = run_cli(args)
    end
    assert_equal code, status, "#{args.inspect} #{output} #{errors}"
    assert_empty errors
    JSON.parse(output)
  end

  # Return the actual accepted rows. Fail if the set is not readable.
  def accepted
    NMC::Workbook.new(cli(0, "status").fetch("accepted").fetch("workbook")).rows
  end

  # Write all intended decisions to the operator-editable file for this run.
  def decisions(*entries, candidate: "C-0001")
    write("work/runs/R-0001/decisions.yml",
          { "run" => "R-0001", "candidate" => candidate, "decisions" => entries })
  end

  # Verify the public Stage 1 handoff to the read-only Stage 2 gate.
  # A successful preflight must neither rediscover profiles nor write files.
  def test_accepted_enrichment_preflight
    cli(4, "enrich", FIRST, "--dry-run")
    run = cli(2, "identify", FIRST)
    cli(0, "accept", run.fetch("candidate"))
    snapshot = Dir.glob(path("**", "*"), File::FNM_DOTMATCH).select { |file| File.file?(file) }
                  .to_h { |file| [file, Digest::SHA256.file(file).hexdigest] }

    NMC::Extractor.stub(:new, ->(*) { raise "Discovery called during enrichment" }) do
      result = cli(0, "enrich", FIRST, "--dry-run")
      assert_equal "DRY RUN", result.fetch("state")
      assert_equal 2, result.fetch("stage")
      assert_equal 2, result.fetch("verified_profiles")
      assert_equal run.fetch("candidate"), result.fetch("base")
      assert_equal result, cli(0, "enrich", FIRST, "--dry-run")
      preview = cli(0, "enrich", FIRST, "--dry-run", "--field-preview").fetch("field_preview")
      assert_equal 70, preview.fetch("positions")
      assert_equal 2, preview.fetch("summary").fetch("AG").fetch("deferred")
      assert_equal 2, preview.fetch("summary").fetch("X").fetch("pending")
      assert_equal %w[NPC-00001 NPC-00002], preview.fetch("rows").map { |row| row.fetch("id") }
    end
    after = Dir.glob(path("**", "*"), File::FNM_DOTMATCH).select { |file| File.file?(file) }
               .to_h { |file| [file, Digest::SHA256.file(file).hexdigest] }
    assert_equal snapshot, after
    cli(4, "enrich", FIRST)
    add(FIRST, "a", page(7, "003", block("Profile A").sub("Speed 1", "Speed 2") + block("Profile B")), %w[A B])
    cli(4, "enrich", FIRST, "--dry-run")
    assert_equal 2, accepted.size
  end

  # Prove uninterrupted correction, immutable revisions, repeat and reprint.
  def test_operator_journey
    text = add(FIRST, "a", page(7, "003", block("Profile A") + block("Profile B") + "trailing\n"), %w[A B])
    assert_equal 0, cli(0, "status").dig("accepted", "entries")
    assert_equal "DRY RUN", cli(0, "identify", FIRST, "--dry-run")["state"]
    assert_empty Dir.children(path("work"))
    assert_empty Dir.children(path("catalog"))
    run = cli(4, "identify", FIRST)
    assert_equal "C-0001", run["candidate"]
    snapshot = File.binread(path("work", run["workbook"]))
    review = cli(4, "review", "R-0001")
    assert_equal "B-0002", review.dig("issues", 0, "target")
    cli(4, "accept", "R-0001")
    cli(4, "accept", "C-0001")
    edit = { "exception" => "E-001", "decision" => "correct_boundary", "reason" => "Remove footer",
             "ranges" => [[text.byteindex("Profile B"), text.byteindex("trailing") - 1]] }
    decisions(edit, edit)
    cli(4, "review", "R-0001", "--apply-decisions")
    decisions(edit, candidate: "C-9999")
    cli(4, "review", "R-0001", "--apply-decisions")
    decisions(edit.merge("ranges" => [[1, 2]]))
    cli(4, "review", "R-0001", "--apply-decisions")
    pieces = ["Profile B", "Armor Class", "Hit Points"].map do |word|
      start = text.byterindex(word)
      [start, start + word.bytesize]
    end
    decisions(edit.merge("ranges" => pieces))
    cli(4, "review", "R-0001", "--apply-decisions")
    decisions(edit)
    revised = cli(2, "review", "R-0001", "--apply-decisions")
    assert_equal "C-0002", revised["candidate"]
    assert_equal ["C-0001"], cli(2, "review", "R-0001")["history"]
    assert_includes File.read(path("work", revised["report"])), "Remove footer"
    assert_equal snapshot, File.binread(path("work", run["workbook"]))
    cli(4, "accept", "C-0001")
    assert_equal "template", cli(0, "accept", "C-0002")["previous"]
    original = [["NPC-00001", "Profile A", "003", FIRST], ["NPC-00002", "Profile B", "003", FIRST]]
    assert_equal original, accepted
    cli(4, "accept", "C-0002")
    FileUtils.remove_entry(path("work", "runs"))
    assert_equal "NO CHANGES", cli(0, "identify", FIRST)["state"]
    File.open(path("registry.yml"), "a") { |file| file.puts "# unrelated change" }
    assert_equal "NO CHANGES", cli(0, "identify", FIRST)["state"]
    next_book = cli(2, "identify", SECOND)
    assert_equal "R-0002", next_book["run"]
    assert_equal "C-0003", next_book["candidate"]
    cli(0, "accept", "C-0003")
    assert_equal original + [["NPC-00003", "Profile A", "1", SECOND]], accepted
    assert_equal "NO CHANGES", cli(0, "identify", FIRST)["state"]
  end

  # Ensure the previous printed number cannot bleed onto an unlabelled leaf.
  def test_missing_printed_page
    add(FIRST, "a", page(7, "12", block("Profile A")) + page(8, nil, block("Profile B")), %w[A B])
    run = cli(4, "identify", FIRST)
    assert_equal 0, run["additions"]
    assert_match(/printed marker/, cli(4, "review", "R-0001").dig("issues", 0, "problem"))
    decisions({ "exception" => "E-001", "decision" => "exclude", "reason" => "No page" })
    cli(4, "review", "R-0001", "--apply-decisions")
    cli(4, "accept", "C-0001")
    assert_empty accepted
  end

  # A partial index cannot establish that unmarked opening text is harmless.
  def test_profile_before_first_pdf_marker
    leaf = page(7, "A-1", block("Profile B"))
    add(FIRST, "a", block("Profile A") + leaf, ["B"])
    assert_match(/before the first PDF/, cli(4, "identify", FIRST)["error"])
    assert_empty cli(0, "status")["pending"]

    add(FIRST, "a", "---\npage_count: 1\n---\nPréface\n" + leaf, ["B"])
    run = cli(2, "identify", FIRST)
    cli(0, "accept", run["candidate"])
    assert_equal [["NPC-00001", "Profile B", "A-1", FIRST]], accepted
  end

  # Reject unresolved labels even when the index and body otherwise agree.
  def test_placeholder_printed_labels
    %w[TBD Unpaginated].each do |label|
      add(FIRST, "a", page(7, label, block("Profile A")), ["A"])
      assert_match(/printed marker/, cli(4, "identify", FIRST)["error"])
    end
    assert_empty cli(0, "status")["pending"]
  end

  # Ignore neither unmatched side even when body and index totals agree.
  def test_reconciliation
    add(FIRST, "a", page(2, "1", block("Profile A") + block("Profile B")), %w[A C])
    run = cli(4, "identify", FIRST)
    assert_equal ["B-0002"], run.dig("coverage", "body_only")
    assert_equal ["I-0002"], run.dig("coverage", "index_only")
    decisions({ "exception" => "E-001", "decision" => "include", "reason" => "Full profile verified" },
              { "exception" => "E-002", "decision" => "exclude", "reason" => "Index cross-reference" })
    cli(2, "review", "R-0001", "--apply-decisions")
    cli(0, "accept", "C-0002")
    assert_equal ["Profile A", "Profile B"], accepted.map { |row| row[1] }
  end

  # A candidate can only advance its current, unmodified source and base.
  def test_tampering_and_stale_base
    # A nonzero review status proves bin/nmc forwards the CLI exit code.
    run = cli(2, "identify", FIRST, external: true)
    cli(2, "identify", SECOND)
    [run["workbook"], run["report"], "runs/R-0001/C-0001/evidence.json", run["decisions"]].each do |file|
      target = path("work", file)
      saved = File.binread(target)
      File.binwrite(target, saved + " ")
      cli(4, "accept", "C-0001")
      File.binwrite(target, saved)
    end
    markdown = path("sources/a.md")
    saved = File.read(markdown)
    File.write(markdown, saved + "changed")
    cli(4, "accept", "C-0001")
    File.write(markdown, saved)
    cli(0, "accept", "C-0002")
    assert_match(/Stale base/, cli(4, "accept", "C-0001")["error"])
    assert_equal [["NPC-00001", "Profile A", "1", SECOND]], accepted
    cli(2, "identify", FIRST)
    cli(0, "accept", "C-0003")
    assert_equal 3, accepted.size
  end

  # Inject a genuine process stop just before an atomic state-file rename.
  # Verify that a fresh reader sees the old set and the retry is complete.
  def test_interrupted_adoption
    hook = path("stop.rb")
    File.write(hook, <<~'RUBY_HOOK')
      class << File
        alias original_rename rename
        def rename(from, to)
          exit! 77 if File.basename(to) == "CURRENT" && File.read(from).include?('"receipt"')
          original_rename(from, to)
        end
      end
    RUBY_HOOK
    [FIRST, SECOND].each_with_index do |book, index|
      before = accepted
      id = cli(2, "identify", book).fetch("candidate")
      _, errors, process = Open3.capture3({ "NMC_CONFIG" => path("config.yml") },
                                         RbConfig.ruby, "-r#{hook}", BIN, "accept", id)
      assert_equal 77, process.exitstatus, errors
      assert_equal before, accepted
      cli(0, "accept", id)
      assert_equal index + 2, accepted.size
    end
    File.open(path("catalog/C-0002/identities.json"), "a") { |file| file.write(" ") }
    cli(4, "status")
  end

  # Stop after the run checkpoint. Return the CLI failure or fail the test.
  def interrupt_identify
    mkdir = Dir.method(:mkdir)
    fail_candidate = lambda do |dir, *args|
      raise Errno::ENOSPC if File.basename(dir).start_with?("C-")
      mkdir.call(dir, *args)
    end
    Dir.stub(:mkdir, fail_candidate) { cli(1, "identify", FIRST) }
  end

  # Resume a checkpoint exactly once, preserving consumed candidate numbers.
  def test_resume
    interrupt_identify
    assert_equal "INCOMPLETE", cli(0, "status").dig("pending", 0, "state")
    cli(3, "review", "R-0001")
    resumed = cli(2, "identify", FIRST, "--resume")
    assert_equal "R-0001", resumed["run"]
    assert_equal "C-0002", resumed["candidate"]
    cli(4, "identify", FIRST, "--resume")
    cli(0, "accept", resumed["candidate"])
    assert_equal 2, accepted.size
  end

  # Filter stale bases and changed sources before checking for ambiguity.
  def test_resume_compatible_runs
    interrupt_identify
    cli(0, "accept", cli(2, "identify", SECOND)["candidate"])
    interrupt_identify
    assert_equal "R-0003", cli(2, "identify", FIRST, "--resume")["run"]

    interrupt_identify
    add(FIRST, "a", page(7, "003", block("Profile A")), ["A"])
    cli(4, "identify", FIRST, "--resume")
    interrupt_identify
    interrupt_identify
    error = cli(4, "identify", FIRST, "--resume")["error"]
    assert_match(/R-0005.*R-0006/, error)
    refute_match(/R-0001|R-0004/, error)
  end

  # Require explicit resolution of duplicate locators before assigning IDs.
  def test_same_page_collision
    content = page(1, "1", block("Profile A") * 2)
    add(FIRST, "a", content, %w[A A])
    cli(4, "identify", FIRST)
    decisions({ "exception" => "E-001", "decision" => "retain_both", "reason" => "Separate profiles" })
    cli(2, "review", "R-0001", "--apply-decisions")
    cli(0, "accept", "C-0002")
    assert_equal %w[NPC-00001 NPC-00002], accepted.map(&:first)
    assert_equal "NO CHANGES", cli(0, "identify", FIRST)["state"]
  end

  # Filename discovery requires one unique, exact and hash-confirmed edition.
  def test_discovery_and_bad_inputs
    File.rename(path("sources/a.md"), path("sources/Volume_A_LLM_Edition.md"))
    @library.first["file"] = "Volume_A_LLM_Edition.md"
    write("registry.yml", { "schema_version" => "adventurefinder-source-registry/v0.1", "sources" => {} })
    write("library.yml", @library)
    cli(4, "identify", "volume A")
    assert_equal ["SOURCE_RESOLVED_BY_FILENAME"], cli(2, "identify", FIRST)["warnings"]
    write("library.yml", @library + [@library.first.dup])
    cli(4, "accept", "C-0001")
    @library.first.delete("sha256")
    write("library.yml", @library)
    cli(4, "identify", FIRST)
    assert_empty accepted
  end
  # Disposable proposals must never let an old command select a new book.
  def test_older_pending_numbers_survive_cleanup
    cli(2, "identify", FIRST)
    FileUtils.remove_entry(path("work/runs"))
    run = cli(2, "identify", SECOND)
    assert_equal %w[R-0002 C-0002], run.values_at("run", "candidate")
    cli(4, "accept", "C-0001")
    assert_empty accepted
  end

  # Fail only the final run pointer update. Earlier writes must succeed
  # so the retry exercises the same partially published revision.
  def test_interrupted_correction
    rename = File.method(:rename)
    fail_pointer = lambda do |from, to|
      raise Errno::ENOSPC if File.basename(to) == "run.json"
      rename.call(from, to)
    end
    add(FIRST, "a", page(1, "1", block("Profile A") + block("Profile B")), ["A"])
    cli(4, "identify", FIRST)
    decisions({ "exception" => "E-001", "decision" => "include", "reason" => "Verified independently" })
    editor = path("work/runs/R-0001/decisions.yml")
    before = File.read(editor)
    File.stub(:rename, fail_pointer) { cli(1, "review", "R-0001", "--apply-decisions") }
    assert_equal before, File.read(editor)
    cli(4, "accept", "C-0002")
    revised = cli(2, "review", "R-0001", "--apply-decisions")
    assert_equal "C-0003", revised["candidate"]
    assert_includes revised["decisions"], "C-0003"
    cli(0, "accept", "C-0003")
    assert_equal 2, accepted.size
  end

  # Simulate a coherent baseline saved in the opposite worksheet order.
  # Then regenerate the Markdown with a different order and one addition.
  def test_reorder_and_regeneration
    cli(2, "identify", FIRST)
    cli(0, "accept", "C-0001")
    original = accepted
    generation = path("catalog/C-0001")
    xlsx = File.join(generation, "catalog.xlsx")
    replacement = path("reordered.xlsx")
    NMC::Workbook.new(path("blank.xlsx")).write(replacement, original.reverse)
    File.rename(replacement, xlsx)
    receipt = File.join(generation, "acceptance.json")
    metadata = JSON.parse(File.read(receipt))
    metadata["catalog.xlsx"] = Digest::SHA256.file(xlsx).hexdigest
    File.write(receipt, JSON.generate(metadata))
    pointer = path("catalog/CURRENT")
    head = JSON.parse(File.read(pointer))
    head["receipt"] = Digest::SHA256.file(receipt).hexdigest
    File.write(pointer, JSON.generate(head))
    assert_equal "NO CHANGES", cli(0, "identify", FIRST)["state"]
    assert_equal original.reverse, accepted
    add(FIRST, "a", page(7, "003", block("Profile B") + block("Profile C") + block("Profile A")), %w[A B C])
    assert_equal 1, cli(2, "identify", FIRST)["additions"]
    cli(0, "accept", "C-0002")
    assert_equal original.reverse + [["NPC-00003", "Profile C", "003", FIRST]], accepted
    add(FIRST, "a", page(7, "003", block("Profile B")), ["B"])
    cli(4, "identify", FIRST)
    cli(4, "accept", "C-0003")
    assert_equal 3, accepted.size
  end

  # Check disjoint lists, a duplicate YAML key and a changed index revision.
  def test_index_bindings
    rows = [{ "name" => "Profile A", "indexed" => "list", "index_page" => 1 },
            { "name" => "Profile B", "indexed" => "other", "index_page" => 2 }]
    File.write(path("a.json"), JSON.generate(rows))
    cli(4, "identify", FIRST)
    @library.first["indexes"] = { "list" => 1, "other" => 1 }
    write("library.yml", @library)
    details = cli(2, "identify", FIRST)
    assert_equal 1, details.dig("coverage", "lists", "other", "matched")
    editor = path("work", details["decisions"])
    File.open(editor, "a") { |file| file.puts "candidate: C-0001" }
    cli(4, "review", "R-0001", "--apply-decisions")
    File.write(path("a.json"), JSON.generate(rows.reverse))
    assert_match(/Source inputs changed/, cli(4, "accept", "C-0001")["error"])
    assert_empty accepted
  end

  # Preserve printed labels verbatim while ignoring viewer-only labels.
  def test_printed_labels
    text = page(7, "iv", block("Profile A"))
    add(FIRST, "a", text, ["A"])
    cli(2, "identify", FIRST)
    cli(0, "accept", "C-0001")
    assert_equal "iv", accepted.first[2]
    add(SECOND, "b", text.sub("Printed Page iv", "PDF Page Label iv"), ["A"])
    cli(4, "identify", SECOND)
    cli(4, "accept", "C-0002")
    assert_equal 1, accepted.size
  end
end
