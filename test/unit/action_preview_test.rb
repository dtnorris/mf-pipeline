# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../lib/nmc/action_preview"

# Synthetic action-economy and spellcasting cases for read-only enrichment.
class ActionPreviewTest < Minitest::Test
  LIBRARY = { "Name" => "Flee Mortals", "edition" => "Color v1.1, ISBN 978-1-7375124-5-5" }.freeze

  # Supply a complete layout anchor with one synthetic stat block body.
  def preview(body, library: LIBRARY, name: "Test sentinel")
    profile = { "identity" => { "name" => name }, "spans" => [
      "Armor Class 12\nSenses passive Perception 10\nProficiency Bonus +2\n#{body}"
    ] }
    NMC::ActionPreview.new(profile, library).result
  end

  # Check numeric and Boolean outcomes separately from private evidence.
  def values(result)
    result.transform_values { |field| field.fetch("value") }
  end

  # Normal active categories, multiattack exclusion, deduplication and the
  # explicit in-block villain mapping; lair and mythic options are omitted.
  def test_action_economy
    result = preview(<<~TEXT)
      Keen Sight. The sentinel sees well.
      Legendary Resistance (2/Day). The sentinel succeeds instead.
      ACTIONS
      Multiattack. The sentinel makes two Jab attacks.
      Jab. The sentinel attacks with a stick.
      Jab. The sentinel attacks with a stick.
      BONUS ACTION
      Shift. The sentinel moves.
      REACTION
      Parry. The sentinel blocks an attack.
      LEGENDARY ACTIONS
      Shift. The sentinel moves.
      VILLAIN ACTIONS
      The sentinel has two villain actions.
      Action 1: Advance! The sentinel moves.
      Action 2: Retreat, Quickly. The sentinel moves away.
      LAIR ACTIONS
      Trap. The sentinel activates a trap.
      MYTHIC ACTIONS
      Pulse. The sentinel emits a pulse.
    TEXT
    assert_equal({ "X" => false, "AB" => 1, "AC" => 1, "AD" => 1,
                   "AE" => 3, "AF" => 2, "AH" => 2 }, values(result))
    assert_equal ["LEGENDARY ACTIONS", "VILLAIN ACTIONS", "VILLAIN ACTIONS"],
                 result.fetch("AE").fetch("source").map { |entry| entry.fetch("heading") }
  end

  # Named spell actions, traits, and explicit independent utility timings.
  def test_utility_spells
    text = <<~TEXT
      Spellcasting. The sentinel can cast a spell.
      ACTIONS
      Arc (Cantrip). The sentinel emits light.
      Spark. Melee Spell Attack: +2 to hit.
      UTILITY SPELLS
      The sentinel can cast the following spells:
      At will: test glimmer A , test shift B ,
      test signal R
      1/day each: test glimmer A , test ritual +
    TEXT
    result = preview(text)
    assert_equal({ "X" => true, "AB" => 3, "AC" => 1, "AD" => 1,
                   "AE" => 0, "AF" => 0, "AH" => 1 }, values(result))
    assert_includes result.fetch("X").fetch("source").last.fetch("source"), "test ritual +"
    invalid = preview(text.sub("test signal R", "test signal"))
    assert_equal true, invalid.fetch("X").fetch("value")
    %w[AB AC AD].each { |column| assert_nil invalid.fetch(column).fetch("value") }
    other = preview(text, library: { "Name" => "Fixture" })
    assert_nil other.fetch("AB").fetch("value")
  end

  # A spell-like effect and an ally's spell are not the NPC's spellcasting.
  def test_spells_not_granted
    result = preview(<<~TEXT)
      Aura. An ally can cast a spell.
      ACTIONS
      Spark. Melee Spell Attack: +2 to hit.
    TEXT
    assert_equal false, result.fetch("X").fetch("value")
  end

  # Level-gated entries use stated economy, not the mentor's actions.
  def test_level_features
    result = preview(<<~TEXT)
      Signature Attack (Jab). The sentinel attacks.
      FEATURES
      3rd Level: Leap (3/Day). As a bonus action, the sentinel moves.
      5th Level: Block (3/Day). When attacked, the sentinel can use their reaction to block.
      7th Level: Sweep (1/Day). As an action, the sentinel attacks. Each ally can use a reaction.
    TEXT
    assert_equal({ "X" => false, "AB" => 2, "AC" => 1, "AD" => 1,
                   "AE" => 0, "AF" => 0, "AH" => 0 }, values(result))
    assert_includes result.fetch("AC").fetch("source").first.fetch("label"), "3rd Level"
    unknown = preview("FEATURES\n3rd Level: Strike (3/Day). The sentinel attacks.")
    %w[AB AC AD AH].each { |column| assert_nil unknown.fetch(column).fetch("value") }
  end

  # Wrapped title qualifiers and false mechanical equivalence.
  def test_wrapped_title_and_nonlegendary_resistance
    result = preview(<<~TEXT)
      Resolve (3/Day). The sentinel succeeds instead of failing a save.
      REACTIONS
      Guard (Recharges after a Short or Long
      Rest). The sentinel protects an ally.
    TEXT
    assert_equal 1, result.fetch("AD").fetch("value")
    assert_equal 0, result.fetch("AF").fetch("value")
    assert_equal 1, result.fetch("AH").fetch("value")
    ambiguous = preview("Legendary Resistance. The sentinel succeeds instead.")
    assert_nil ambiguous.fetch("AF").fetch("value")
  end

  # Repeated or nonterminal sections can contain another creature's rules.
  def test_interleaved_and_incomplete
    repeated = preview("ACTIONS\nJab. The sentinel attacks.\nACTIONS\nStab. The sentinel attacks.")
    assert_equal [nil], values(repeated).values.uniq
    interleaved = preview("UTILITY SPELLS\nThe sentinel can cast the following spells:\nAt will: test A\nACTIONS\nJab. The sentinel attacks.")
    assert_equal [nil], values(interleaved).values.uniq
    assert_equal [nil], values(preview("")).values.uniq
    empty = preview("VILLAIN ACTIONS\nThe sentinel has two villain actions.")
    assert_nil empty.fetch("AE").fetch("value")
  end
  # Complete lowercase conjunction titles and asterisk-marked powers must
  # not turn a documented option into an empty section or a spell.
  def test_conjunctions_and_power_markers
    result = preview(<<~TEXT)
      ACTIONS
      One and a Half (2/Day). The sentinel strikes.
      BONUS ACTIONS
      Step and Turn. The sentinel moves.
      REACTIONS
      *Test Ward (2nd-Order Power). The sentinel shields itself.
      VILLAIN ACTIONS
      The sentinel has one villain action.
      Action 1: I Am Wind and Rain. The sentinel moves.
    TEXT
    assert_equal({ "X" => false, "AB" => 1, "AC" => 1, "AD" => 1,
                   "AE" => 1, "AF" => 0, "AH" => 0 }, values(result))
    assert_equal "*Test Ward (2nd-Order Power).",
                 result.fetch("AD").fetch("source").first.fetch("label")
  end

  # A repeated bare name completing a prior clause is not a new option.
  # A real option declared in both sections remains an option in each.
  def test_wrapped_reference_and_separate_option
    text = <<~TEXT
      ACTIONS
      Echo. The sentinel emits a sound.
      BONUS ACTIONS
      Call. The sentinel calls creatures affected by
      Echo.
    TEXT
    result = preview(text)
    assert_equal 1, result.fetch("AC").fetch("value")
    assert_equal ["Call"], result.fetch("AC").fetch("source").map { |entry| entry.fetch("name") }
    separate = preview(text + "Echo. The sentinel emits a sound.\n")
    assert_equal 2, separate.fetch("AC").fetch("value")
    malformed = preview("ACTIONS\nOne and a Half the sentinel strikes.")
    assert_nil malformed.fetch("AB").fetch("value")
  end

  # A capitalized location after a wrapped locative phrase is prose, not
  # an additional trait or action, even if another sentence follows.
  def test_wrapped_location_continuations
    result = preview(<<~TEXT)
      Far Sight. The sentinel can see into the
      Crystal Hall.
      ACTIONS
      Passage. The sentinel moves to the
      Crystal Hall. It returns at dawn.
      Jab. The sentinel attacks.
    TEXT
    assert_equal({ "X" => false, "AB" => 2, "AC" => 0, "AD" => 0,
                   "AE" => 0, "AF" => 0, "AH" => 1 }, values(result))
    traits = result.fetch("AH").fetch("source")
    assert_equal ["Far Sight"], traits.map { |entry| entry.fetch("name") }
    assert_includes traits.first.fetch("body"), "into the Crystal Hall."
    actions = result.fetch("AB").fetch("source")
    assert_equal ["Passage", "Jab"], actions.map { |entry| entry.fetch("name") }
    assert_includes actions.first.fetch("body"), "to the Crystal Hall. It returns at dawn."
  end

  # Complete sentences and explicitly qualified option labels remain
  # independent options; a section boundary clears continuation context.
  def test_location_name_as_real_option
    result = preview(<<~TEXT)
      ACTIONS
      Flight. The sentinel moves to the tower.
      Crystal Hall. The sentinel projects a shape.
      Shift. The sentinel moves to the
      Gate (1/Day). The sentinel opens a portal.
      REACTIONS
      Parry. The sentinel blocks an attack.
    TEXT
    assert_equal 4, result.fetch("AB").fetch("value")
    assert_equal 1, result.fetch("AD").fetch("value")
    assert_equal ["Flight", "Crystal Hall", "Shift", "Gate"],
                 result.fetch("AB").fetch("source").map { |entry| entry.fetch("name") }
  end

end
