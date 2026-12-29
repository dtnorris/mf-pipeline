# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../lib/nmc/extractor"

# Synthetic structural fixtures for source coordinates and ambiguity handling.
class ExtractorTest < Minitest::Test
  # Return a sample string with independent title and statistics.
  def block(title)
    <<~MARKDOWN.chomp
      #{title}
      Small Beast, Unaligned
      Armor Class 12
      Hit Points 10
      Speed 20 ft.
      ACTIONS
      Option. Sample text.
    MARKDOWN
  end

  # Run the extractor on a single page starting at a nonzero byte offset.
  def extract(text, names = [], page: "07", printed_offset: 10)
    leaf = { "pdf" => 9, "page" => page, "text" => text, "offset" => 10,
             "printed_offset" => printed_offset }
    NMC::Extractor.new([leaf], names).entries
  end

  # Return the original byte slices addressed by the requested evidence spans.
  def slices(text, spans)
    spans.map { |start, finish| text.byteslice((start - 10)...(finish - 10)) }
  end

  # Verify byte offsets, printed labels and two profiles beside unrelated prose.
  def test_two_blocks_and_a_sidebar
    first = block("Unit À").sub("Unaligned", "Unaligned Unit B")
    second = block("Unit B").sub("Hit Points 10", "Hit Points Five times level")
                            .sub("ACTIONS", "FEATURES")
    text = ["©", first, "Optional Magic Items", "Other text.", second, "07"].join("\r\n")
    profiles = extract(text, ["Unit À", "Unit B", "Absent"])
    assert_equal ["Unit À", "Unit B"], profiles.map { |item| item["name"] }
    assert_equal [first, second], profiles.flat_map { |item| slices(text, item["ranges"]) }
    profiles.each do |profile|
      assert_equal ["07", 9, nil], profile.values_at("page", "pdf", "warning")
    end
  end

  # Both profiles retain their exact bytes, including CR and XP, without
  # leaking the next title or its metadata into the preceding action.
  def test_native_stat_headers
    marker = "<!-- NATIVE REGION id=1 role=stat-block layout=stacked -->"
    first = block("Unit À\nCR 1/2 Support\n100 XP")
    second = block("Unit B\nCR 12 Minion\n2,500 XP")
    text = [marker, first, "<!-- /NATIVE REGION -->", marker.sub("id=1", "id=2"), second,
            "<!-- /NATIVE REGION -->"].join("\n")
    profiles = extract(text, ["Unit À", "Unit B"])
    assert_equal ["Unit À", "Unit B"], profiles.map { |entry| entry["name"] }
    assert_equal [first, second], profiles.flat_map { |entry| slices(text, entry["ranges"]) }
    assert_empty profiles.filter_map { |entry| entry["warning"] }
  end

  # Invalid evidence must leave title review in place even with an index hit.
  def test_native_header_requires_local_support
    marker = "<!-- NATIVE REGION id=1 role=stat-block layout=side-by-side -->"
    text = [marker, block("Unit A\nCR 1 Support\n200 XP"), "<!-- /NATIVE REGION -->"].join("\n")
    [text.delete_prefix(marker), text.sub("Support", ""), text.sub("200 XP", "unknown XP"),
     text.sub("Unit A", "Unit B"), text.sub("layout=", "review=required layout="),
     text.sub("CR 1", "<!-- /NATIVE REGION -->\n#{marker}\nCR 1")].each do |invalid|
      assert_match(/Missing title/, extract(invalid, ["Unit A"]).fetch(0)["warning"])
    end
  end

  # A complete marked list retains its original bytes and needs no full stop.
  # The final frequency row may wrap across lines, omit "each", or carry an
  # explicit parenthetical spell level, and earlier rows may precede it.
  def test_marked_utility_ending
    rows = [
      "1/day each: detect thoughts A , disguise self A , sending A",
      "At will: light +",
      "3/day: animal friendship A",
      "1/day: scrying +",
      "1/day: escape (at 5th level) +",
      "1/day each: detect magic A ,\ndisguise self A",
      "At will: light A\n3/day each: animal messenger A ,\nspeak with animals A"
    ]
    rows.each do |row|
      text = [block("Unit A"), "UTILITY SPELLS", row].join("\n")
      entry = extract(text).fetch(0)
      assert_nil entry["warning"]
      assert_equal [text], slices(text, entry["ranges"])
    end
  end

  # Keep review for incomplete rows, ordinary prose and unrelated sections.
  # A wrapped row must not absorb unknown parentheticals or later sections.
  def test_uncertain_utility_ending
    row = "1/day each: light A , sending A"
    list = "UTILITY SPELLS\n#{row}"
    [row, list.chop, "#{list},", list.sub("light A", "light"), "UTILITY SPELLS\nText A",
     "UTILITY SPELLS\nREACTIONS\n#{row}",
     "UTILITY SPELLS\n1/day: light (unknown) A"].each do |tail|
      entry = extract("#{block('Unit A')}\n#{tail}").fetch(0)
      assert_match(/Possible continuation/, entry["warning"])
    end
  end

  # Pipeline lines are always stripped, so contract the predicate directly:
  # an empty frequency row must never count as a complete list.
  def test_empty_utility_row_never_completes
    extractor = NMC::Extractor.new([], [])
    refute extractor.send(:marked_utility_ending, ["UTILITY SPELLS", "1/day: "])
    refute extractor.send(:marked_utility_ending, ["UTILITY SPELLS", "1/day: ", "Unrelated prose."])
  end

  # A completed utility list ends the profile: unrelated prose after it is
  # dropped from the evidence and no continuation review remains.
  def test_trailing_prose_after_utility_list_trimmed
    base = block("Unit A")
    text = [base, "UTILITY SPELLS", "1/day: light A", "Unrelated prose."].join("\n")
    entry = extract(text).fetch(0)
    assert_nil entry["warning"]
    assert_equal [[base, "UTILITY SPELLS", "1/day: light A"].join("\n")], slices(text, entry["ranges"])
  end

  # Preserve resumed features after shared rules, but trim prose within
  # the final part when that part contains the completed utility list.
  def test_trailing_parts_after_a_completed_list
    whole = block("Unit A Companion") + "\nUTILITY SPELLS\n1/day: light A"
    rules = "Shared Rules: Unit A\nSeparate rule."
    resumed = "1st Level: Example.\nMore text."
    text = [whole, rules, resumed, "07"].join("\n")
    entry = extract(text).fetch(0)
    assert_nil entry["warning"]
    assert_equal [whole, resumed], slices(text, entry["ranges"])
    assert_equal [rules], slices(text, entry["shared"])

    base = block("Unit A Companion")
    kept = "1st Level: Example.\nUTILITY SPELLS\n1/day: light A"
    text = [base, rules, "1st Level: Example.\nUTILITY SPELLS\n1/day: light A\nUnrelated prose.", "07"].join("\n")
    entry = extract(text).fetch(0)
    assert_nil entry["warning"]
    assert_equal [base, kept], slices(text, entry["ranges"])
    assert_equal [rules], slices(text, entry["shared"])
  end

  # A utility list followed by a real section is not a profile ending.
  def test_utility_list_before_resumed_features
    base = block("Unit A") + "\nUTILITY SPELLS\n1/day: light A"
    ["1st Level: Example.\nIncomplete feature", "VILLAIN ACTIONS\nIncomplete action"].each do |tail|
      text = "#{base}\n#{tail}"
      entry = extract(text).fetch(0)
      assert_match(/Possible continuation/, entry["warning"])
      assert_equal [text], slices(text, entry["ranges"])
    end
  end

  # Keep both pieces when a separate, named rule interrupts the profile.
  def test_companion_continuation
    first = block("Unit A Companion")
    rules = "Shared Rules: Unit A\nSeparate rule."
    last = "1st Level: Example.\nREACTIONS\nAnother option."
    text = [first, rules, "Chapter 4: Appendix", "<!-- image -->", last, "07"].join("\n")
    entry = extract(text).fetch(0)
    assert_equal [first, last], slices(text, entry["ranges"])
    assert_equal [rules], slices(text, entry["shared"])
    assert_nil entry["warning"]
  end

  # Do not trim a sentence when conversion merged it with a sidebar title.
  def test_merged_sidebar_requires_a_decision
    text = block("Unit B Companion") + "\nText here Shared Rules: Unit B\nMore."
    entry = extract(text).first
    assert_match(/Shared heading/, entry["warning"])
    assert_equal [text], slices(text, entry["ranges"])
  end

  # Check that a body header can be wrapped and a lair link needs a subject.
  def test_named_reference_and_wrapped_title
    rules = "Lair Actions\nIn this area, a unit c can take lair actions."
    text = [rules, block("Unit\nC CR 1"), block("Unit D")].join("\n")
    linked, other = extract(text, ["Unit C"])
    assert_equal "Unit C", linked["name"]
    assert_equal [rules], slices(text, linked["shared"])
    assert_empty other["shared"]
  end

  # An index and narrative mention alone must create no entries.
  def test_no_stats_no_candidate
    assert_empty extract("Unit A\nThe Armor Class of an example can vary.", ["Unit A"])
    assert_empty extract(" \n\n", ["Unit A"])
  end

  # Never borrow a printed page from a later marker or from a PDF coordinate.
  def test_missing_or_misplaced_printed_marker
    assert_nil extract(block("Unit E"), page: nil).first["page"]
    assert_nil extract(block("Unit E"), printed_offset: 33).first["page"]
  end

  # Orphan fields, duplicate anchors and cut-off actions all need review.
  def test_malformed_anchors_are_staged
    assert_match(/Missing Hit Points/, extract("Armor Class 6").first["warning"])
    assert_match(/Missing Armor Class/, extract("Hit Points 6").first["warning"])
    assert_match(/Possible continuation/, extract(block("Unit F").chop).first["warning"])
    duplicate = extract("Armor Class 6\nArmor Class 4\nHit Points 8")
    assert_equal 2, duplicate.size
    assert duplicate.all? { |entry| entry["warning"] }
    assert_operator duplicate.first["ranges"].last.last, :<=, duplicate.last["ranges"].first.first
  end

  # Joined headers and displaced action sections cannot pass silently.
  def test_ambiguous_headers
    assert_match(/merged titles/, extract(block("Note Unit F"), ["Unit F"]).first["warning"])
    extra = block("Unit G") + "\nACTIONS\nAnother option."
    assert_match(/action boundaries/, extract(extra).first["warning"])
  end
end
