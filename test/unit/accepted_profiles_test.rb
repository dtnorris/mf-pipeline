# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../lib/nmc/accepted_profiles"

# Check the accepted-range binding independently of source discovery and ZIP IO.
class AcceptedProfilesTest < Minitest::Test
  Source = Data.define(:book, :text, :binding)
  ID = "NPC-00001"

  # Build discontiguous Unicode spans and an unrelated linked locator.
  def setup
    left = "Aé"
    right = "B"
    gap = "linked"
    text = left + gap + right
    @source = Source.new("Fixture", text, { "markdown" => Digest::SHA256.hexdigest(text) })
    @entry = {
      "id" => ID, "name" => "Fixture profile", "page" => "1",
      "ranges" => [[0, left.bytesize], [left.bytesize + gap.bytesize, text.bytesize]],
      "shared" => [[left.bytesize, left.bytesize + gap.bytesize]],
      "profile_sha256" => Digest::SHA256.hexdigest(JSON.generate([left, right]))
    }
    @accepted = { "source" => @source.binding, "issues" => [], "body" => [@entry] }
    @rows = [[ID, "Fixture profile", "1", "Fixture"], ["NPC-00002", "Other profile", "1", "Other"]]
  end

  # Return verified profiles from the synthetic accepted mapping.
  def verify
    NMC::AcceptedProfiles.new(@source, @accepted, @rows).entries
  end

  # A linked range is not part of the hash or returned primary text.
  def test_discontiguous_utf8
    assert_equal ["Aé", "B"], verify.first.fetch("spans")
    assert_equal @entry, verify.first.fetch("identity")
    assert_equal 1, verify.size
  end

  # The half-open offsets must not divide a character or exceed source bytes.
  def test_bad_ranges
    [[[0, 2]], [[0, 999]], [[3, 3]], [[3, 4], [0, 3]], []].each do |ranges|
      @entry["ranges"] = ranges
      assert_raises(NMC::Error) { verify }
    end
  end

  # An absent or changed digest never gets silently regenerated.
  def test_bad_hash
    @entry["profile_sha256"] = "0" * 64
    assert_raises(NMC::Error) { verify }
    @entry.delete("profile_sha256")
    assert_raises(NMC::Error) { verify }
  end

  # A valid digest for a different accepted source does not establish binding.
  def test_source_binding
    @accepted["source"] = { "markdown" => "0" * 64 }
    assert_raises(NMC::Error) { verify }
  end

  # The supplied source bytes must agree even if the binding object matches.
  def test_source_bytes
    @source = Source.new("Fixture", "different text", @source.binding)
    assert_raises(NMC::Error) { verify }
  end

  # Unrelated registry metadata may change without invalidating accepted bytes.
  def test_unrelated_registry_change
    @accepted["source"] = @source.binding.merge("registry" => "previous")
    assert_equal 1, verify.size
  end

  # Two valid hashes cannot authorize overlapping independent profiles.
  def test_overlapping_profiles
    @accepted["body"] << @entry.merge("id" => "NPC-00003", "name" => "Third profile")
    @rows << ["NPC-00003", "Third profile", "1", "Fixture"]
    assert_raises(NMC::Error) { verify }
  end

  # An identity mismatch and unresolved Stage 1 evidence block enrichment.
  def test_identity_and_issues
    @entry["page"] = "2"
    assert_raises(NMC::Error) { verify }
    @entry["page"] = "1"
    @accepted["issues"] << "unresolved"
    assert_raises(NMC::Error) { verify }
  end
end
