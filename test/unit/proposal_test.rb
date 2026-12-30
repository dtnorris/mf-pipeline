# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../lib/nmc/error"
require_relative "../../lib/nmc/input"
require_relative "../../lib/nmc/extractor"
require_relative "../../lib/nmc/proposal"

# Exercise editorial and identity rules using source bytes and index rows.
class ProposalTest < Minitest::Test
  # Supply the reader's data directly, without paths or a private registry.
  Source = Data.define(:book, :pages, :indexes, :binding, :text)

  # Build one printed page and its index inventory in memory.
  def source(titles, indexes, prefix: "")
    text = prefix + titles.map do |title|
      "#{title}\nSmall Beast, Unaligned\nArmor Class 10\nHit Points 1\nACTIONS\nOption. Text.\n"
    end.join
    page = { "pdf" => 9, "page" => "003", "offset" => 0, "printed_offset" => 0, "text" => text }
    Source.new("Volume A", [page], indexes, {}, text)
  end

  # One occurrence per list may support the same entry. A duplicate
  # within one list requires review and holds back the entire book.
  def test_index_multiplicity
    main = { "indexed" => "main", "name" => "Unit A" }
    other = main.merge("indexed" => "other")
    clean = NMC::Proposal.new(source(["Unit A"], [main, other]), [], nil)
    assert_equal [["NPC-00001", "Unit A", "003", "Volume A"]], clean.rows
    assert_equal %w[B-0001 B-0001], clean.evidence["indexes"].map { |item| item["match"] }

    extra = NMC::Proposal.new(source(["Unit A"], [main, other, main]), [], nil)
    assert_equal ["I-0003"], extra.evidence.dig("coverage", "index_only")
    assert_empty extra.rows
  end

  # A unique title may differ only in apostrophe style. Preserve both
  # observed names and use the body spelling for the catalog.
  def test_apostrophe_variants_preserve_original_names
    ["Unit A’s", "Unit A's"].permutation.each do |body, index|
      input = source([body], [{ "indexed" => "main", "name" => index }])
      proposal = NMC::Proposal.new(input, [], nil)
      assert_empty proposal.issues
      assert_equal [["NPC-00001", body, "003", "Volume A"]], proposal.rows
      assert_equal body, proposal.evidence["body"].first["name"]
      assert_equal index, proposal.evidence["indexes"].first["name"]
      assert_equal "B-0001", proposal.evidence["indexes"].first["match"]
    end
  end

  # The whitespace matcher still needs explicit review for a literal
  # difference beyond apostrophe style.
  def test_spelling_review
    input = source(["Unit A’s"], [{ "indexed" => "main", "name" => "Unit  A's" }])
    pending = NMC::Proposal.new(input, [], nil)
    assert_equal 1, pending.evidence.dig("coverage", "lists", "main", "matched")
    assert_equal "Index spelling differs. Verify title.", pending.issues.fetch(0)["problem"]
    assert_empty pending.rows
    decision = { "exception" => pending.issues.fetch(0)["exception"],
                 "decision" => "include", "reason" => "Verified the printed title" }
    confirmed = NMC::Proposal.new(input, [], nil, [[decision]])
    assert_equal "Unit A’s", confirmed.rows.fetch(0)[1]
    assert_empty pending.rows
  end

  # Do not widen the existing matcher to apostrophe removal, another
  # punctuation character, case changes, or substantive spelling changes.
  def test_other_name_differences_remain_unmatched
    ["Unit As", "Unit Aʼs", "Unit A-s", "unit A's", "Unit A't"].each do |index|
      proposal = NMC::Proposal.new(source(["Unit A's"], [{ "indexed" => "main", "name" => index }]), [], nil)
      assert_equal ["B-0001"], proposal.evidence.dig("coverage", "body_only")
      assert_equal ["I-0001"], proposal.evidence.dig("coverage", "index_only")
      assert_empty proposal.rows
    end
  end

  # When two body titles share a normalized key, a typographic mismatch
  # still requires review rather than silently blessing the index pairing.
  def test_ambiguous_apostrophe_variants_require_review
    titles = ["Unit A's", "Unit A’s"]
    indexes = titles.reverse.map { |name| { "indexed" => "main", "name" => name } }
    proposal = NMC::Proposal.new(source(titles, indexes), [], nil)
    assert_equal titles, proposal.evidence["body"].map { |entry| entry["name"] }
    assert_equal %w[B-0001 B-0002], proposal.issues.map { |issue| issue["target"] }
    assert_equal ["Index spelling differs. Verify title."], proposal.issues.map { |issue| issue["problem"] }.uniq
    assert_empty proposal.rows
  end

  # An apostrophe-equivalent index does not waive an independent
  # continuation warning on the body profile.
  def test_apostrophe_variant_preserves_boundary_review
    indexes = [{ "indexed" => "main", "name" => "Unit A’s" },
               { "indexed" => "main", "name" => "Unit B" }]
    first = source(["Unit A's"], []).text
    second = source(["Unit B"], []).text
    input = leaves([first, "©\n## REACTIONS\nAnother option.\n" + second], indexes)
    proposal = NMC::Proposal.new(input, [], nil)
    assert_equal %w[B-0001 B-0002], proposal.evidence["indexes"].map { |entry| entry["match"] }
    assert_equal ["B-0001"], proposal.issues.map { |issue| issue["target"] }
    assert_match(/Possible continuation/, proposal.issues.fetch(0)["problem"])
    assert_empty proposal.rows
  end

  # An editorial decision to retain both profiles cannot establish which
  # old ID belongs to which block after their locators have moved.
  def test_shifted_collisions_cannot_inherit_ids_by_order
    titles = ["Unit A", "Unit A"]
    indexes = titles.map { |title| { "indexed" => "main", "name" => title } }
    batches = [[{ "exception" => "E-001", "decision" => "retain_both", "reason" => "Distinct blocks" }]]
    accepted = NMC::Proposal.new(source(titles, indexes), [], nil, batches)
    assert_equal %w[NPC-00001 NPC-00002], accepted.rows.map(&:first)

    shifted = source(titles, indexes, prefix: "New heading\n")
    replay = NMC::Proposal.new(shifted, accepted.rows, accepted.evidence, batches)
    assert_equal %w[NPC-00001 NPC-00002], replay.issues.map { |issue| issue["target"] }
    assert replay.evidence["body"].none? { |entry| entry.key?("id") }
    assert_equal accepted.rows, replay.rows
  end

  # Build consecutive leaves with absolute byte offsets, including wrapped
  # action text. Return an in-memory source for boundary and matching tests.
  def leaves(texts, indexes)
    text = +""
    pages = texts.each_with_index.map do |leaf, index|
      offset = text.bytesize
      text << leaf
      { "pdf" => 9 + index, "page" => (index + 3).to_s, "offset" => offset,
        "printed_offset" => offset, "text" => leaf }
    end
    Source.new("Volume A", pages, indexes, {}, text)
  end

  # A generic occurrence must leave the page-specific match available,
  # whichever order the independent inventory uses.
  def test_page_specific_index_has_priority
    generic = { "indexed" => "main", "name" => "Unit A" }
    specific = generic.merge("page" => "3")
    text = source(["Unit A"], []).text
    [generic, specific].permutation.each do |indexes|
      proposal = NMC::Proposal.new(leaves([text, text], indexes), [], nil)
      assert_empty proposal.issues
      assert_equal %w[3 4], proposal.rows.map { |row| row[2] }
      assert_equal indexes.map { |row| row["page"] ? "B-0001" : "B-0002" },
                   proposal.evidence["indexes"].map { |row| row["match"] }
    end
  end

  # Two same-size profiles trading places must never exchange persistent IDs.
  # When a profile changes, require an explicit link to the old identifier.
  def test_same_range_collision_after_regeneration
    indexes = Array.new(2, { "indexed" => "main", "name" => "Unit A" })
    first = source(["Unit A"], []).text
    second = first.sub("Points 1", "Points 9")
    retain = [{ "exception" => "E-001", "decision" => "retain_both", "reason" => "Separate profiles" }]
    original = NMC::Proposal.new(leaves([first + second], indexes), [], nil, [retain])
    swapped = leaves([second + first], indexes)
    revised = NMC::Proposal.new(swapped, original.rows, original.evidence, [retain])
    assert_empty revised.issues
    assert_equal original.rows, revised.rows
    assert_equal %w[NPC-00002 NPC-00001], revised.evidence["body"].map { |entry| entry["id"] }

    changed = leaves([second + first.sub("Points 1", "Points 2")], indexes)
    pending = NMC::Proposal.new(changed, original.rows, original.evidence, [retain])
    assert_equal ["NPC-00001"], pending.issues.map { |issue| issue["target"] }
    issue = pending.issues.first
    confirm = { "exception" => issue["exception"], "entry" => "B-0002",
                "decision" => "confirm_id", "reason" => "Checked the original page" }
    assert_raises(NMC::Error) do
      NMC::Proposal.new(changed, original.rows, original.evidence, [retain, [confirm.merge("entry" => "B-0001")]])
    end
    resolved = NMC::Proposal.new(changed, original.rows, original.evidence, [retain, [confirm]])
    assert_empty resolved.issues
    assert_equal %w[NPC-00002 NPC-00001], resolved.evidence["body"].map { |entry| entry["id"] }
  end

  # Legacy evidence lacks a digest. Only a one-to-one operator mapping
  # can establish continuity, including when both blocks look identical.
  def test_confirm_legacy_collision_ids
    input = source(["Unit A", "Unit A"], Array.new(2, { "indexed" => "main", "name" => "Unit A" }))
    retain = [{ "exception" => "E-001", "decision" => "retain_both", "reason" => "Separate profiles" }]
    original = NMC::Proposal.new(input, [], nil, [retain])
    original.evidence["body"].each { |entry| entry.delete("profile_sha256") }
    replay = lambda do |*decisions|
      NMC::Proposal.new(input, original.rows, original.evidence, [retain, decisions])
    end
    first = { "exception" => "E-001", "decision" => "confirm_id", "entry" => "B-0002", "reason" => "Verified" }
    second = first.merge("exception" => "E-002", "entry" => "B-0001")
    assert_raises(NMC::Error) { replay.call(first, second.merge("entry" => "B-0002")) }
    assert_raises(NMC::Error) { replay.call(first, second.merge("exception" => "E-001")) }
    assert_equal ["NPC-00002"], replay.call(first).issues.map { |issue| issue["target"] }
    confirmed = replay.call(first, second)
    assert_empty confirmed.issues
    assert_equal %w[NPC-00002 NPC-00001], confirmed.evidence["body"].map { |entry| entry["id"] }
  end

  # Excluding one duplicate must not exclude the entire group or silently
  # discard the second index occurrence.
  def test_exclude_named_collision_member
    input = source(["Unit A", "Unit A"], Array.new(2, { "indexed" => "main", "name" => "Unit A" }))
    choice = { "exception" => "E-001", "decision" => "exclude", "reason" => "Duplicate scan" }
    [choice, choice.merge("entry" => "B-9999")].each do |invalid|
      assert_raises(NMC::Error) { NMC::Proposal.new(input, [], nil, [[invalid]]) }
    end
    remove = [choice.merge("entry" => "B-0001")]
    pending = NMC::Proposal.new(input, [], nil, [remove])
    assert_equal ["I-0002"], pending.evidence.dig("coverage", "index_only")
    assert_empty pending.rows
    resolved = NMC::Proposal.new(input, [], nil, [remove, [choice]])
    assert_equal %w[B-0001 I-0002], resolved.evidence.dig("coverage", "excluded")
    assert_equal ["B-0002", nil], resolved.evidence["indexes"].map { |item| item["match"] }
    assert_equal 1, resolved.rows.size
  end

  # Speed and punctuation do not establish a complete action section.
  # Keep the original section when removing an unrelated footer.
  def test_correction_must_preserve_sections
    index = [{ "indexed" => "main", "name" => "Unit A" }]
    text = source(["Unit A"], []).text.sub("ACTIONS", "Speed 1 ft.\n## ACTIONS") + "REACTIONS\nMore.\n"
    input = leaves([text + "footer\n"], index)
    decision = { "exception" => "E-001", "decision" => "correct_boundary", "reason" => "Remove footer" }
    ["## ACTIONS", "Option.", "REACTIONS"].each do |stop|
      bad = decision.merge("ranges" => [[0, text.byteindex(stop)]])
      assert_raises(NMC::Error) { NMC::Proposal.new(input, [], nil, [[bad]]) }
    end
    good = decision.merge("ranges" => [[0, text.bytesize]])
    assert_empty NMC::Proposal.new(input, [], nil, [[good]]).issues
  end

  # A finished sentence on one page can still be followed by a continuation.
  # Confirm a disjoint correction without moving the following profile.
  def test_next_page_reactions
    indexes = %w[A B].map { |suffix| { "indexed" => "main", "name" => "Unit #{suffix}" } }
    first = source(["Unit A"], []).text
    second = source(["Unit B"], []).text
    lead = "©\n## REACTIONS\nAnother option.\n"
    input = leaves([first, lead + second], indexes)
    staged = NMC::Proposal.new(input, [], nil)
    assert_empty staged.rows
    assert_equal ["B-0001"], staged.issues.map { |issue| issue["target"] }
    assert_match(/PDF 10/, staged.issues.first["problem"])
    ranges = [[0, first.bytesize], [input.text.byteindex("##"), first.bytesize + lead.bytesize]]
    fix = { "exception" => "E-001", "decision" => "correct_boundary", "reason" => "Include reactions",
            "ranges" => ranges }
    corrected = NMC::Proposal.new(input, [], nil, [[fix]])
    assert_empty corrected.issues
    assert_equal ranges, corrected.evidence["body"].first["ranges"]
    assert_equal %w[3 4], corrected.rows.map { |row| row[2] }
  end
end
