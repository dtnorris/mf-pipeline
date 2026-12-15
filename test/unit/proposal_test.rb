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

  # Match typographic variants for coverage while requiring an explicit
  # decision before assigning the published spelling to the catalog.
  def test_spelling_review
    input = source(["Unit A’s"], [{ "indexed" => "main", "name" => "Unit A's" }])
    pending = NMC::Proposal.new(input, [], nil)
    assert_equal 1, pending.evidence.dig("coverage", "lists", "main", "matched")
    assert_empty pending.rows
    decision = { "exception" => pending.issues.fetch(0)["exception"],
                 "decision" => "include", "reason" => "Verified the printed title" }
    confirmed = NMC::Proposal.new(input, [], nil, [[decision]])
    assert_equal "Unit A’s", confirmed.rows.fetch(0)[1]
    assert_empty pending.rows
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
end
