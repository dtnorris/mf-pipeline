# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../lib/nmc/field_preview"

# Synthetic primary-stat and defense examples; no owned book text is included.
class FieldPreviewTest < Minitest::Test
  # Build the input shape already verified by AcceptedProfiles.
  def profile(text, indexed: "cr")
    { "identity" => { "id" => "NPC-00001", "name" => "Test creature", "ranges" => [[0, text.bytesize]],
                      "profile_sha256" => "fixture", "matches" => [{ "indexed" => indexed }] },
      "spans" => [text] }
  end

  # Supply common synthetic ability and footer declarations.
  def scores
    "STR DEX CON INT WIS CHA\n12 (+1) 10 (+0) 14 (+2) 8 (-1) 11 (+0) 9 (-1)"
  end

  # Extract the proposed fields of one synthetic profile.
  def fields(text, indexed: "cr", library: { "Name" => "Fixture", "Publisher" => "Example", "5e Kind" => "5.0" })
    NMC::FieldPreview.new(profile(text, indexed: indexed), library).result.fetch("fields")
  end

  # Merged stats, numeric fraction, normal fly/walk maximum and qualified defenses.
  def test_core_and_defenses
    text = <<~TEXT
      Test creature CR 1/4 Soldier
      Small Beast (test tag), Neutral
      Armor Class 13 Hit Points 15 (3d6 + 3) Speed 20 ft., fly 30 ft. (hover), swim 50 ft.
      #{scores}
      Damage Resistances cold; bludgeoning, piercing, and slashing from test attacks
      Damage Immunities poison
      Condition Immunities poisoned, prone
      Senses passive Perception 10
      Proficiency Bonus +2
      ACTIONS
      Trial. An example.
    TEXT
    result = fields(text)
    expected = { "E" => "Beast", "F" => "test tag", "G" => 0.25, "H" => "Small", "I" => 30,
                 "J" => 15, "K" => "3d6 + 3", "L" => 13, "Y" => "5.0", "AA" => "Example",
                 "AI" => 4, "AJ" => 3, "AK" => 0, "AM" => "poisoned; prone",
                 "AN" => 12, "AO" => 10, "AP" => 14, "AQ" => 8, "AR" => 11, "AS" => 9,
                 "AT" => 20, "AU" => 30, "AV" => 50, "AW" => 0, "AX" => 0, "AY" => true }
    assert_equal expected, result.slice(*expected.keys).transform_values { |field| field.fetch("value") }
    assert_equal "Resistance: cold; bludgeoning from test attacks; piercing from test attacks; slashing from test attacks | Immunity: poison | Vulnerability: None",
                 result.fetch("AL").fetch("value")
    assert_equal 35, result.size
    assert_equal "deferred", result.fetch("AG").fetch("status")
    assert_equal "pending", result.fetch("AE").fetch("status")
  end

  # Published variable formulas remain blank, with symbolic HD and N/A CR.
  def test_level_based_stats
    text = <<~TEXT
      Test creature
      Small Beast, Neutral Companion
      Armor Class 11 plus PB (natural armor)
      Hit Points 4 + six times caregiver's level (number of d6 Hit Dice equal to their caregiver's level)
      Speed 25 ft., swim 40 ft.
      #{scores}
      Senses passive Perception 10
      ACTIONS
      Trial. An example.
    TEXT
    result = fields(text, indexed: "companion")
    assert_equal "formula", result.fetch("J").fetch("status")
    assert_nil result.fetch("L").fetch("value")
    assert_equal "1d6 per caregiver level", result.fetch("K").fetch("value")
    assert_equal "N/A", result.fetch("G").fetch("value")
    assert_equal 25, result.fetch("I").fetch("value")
    assert_equal 0, result.fetch("AJ").fetch("value")
  end

  # Incomplete movement and ambiguous qualifiers never become exact counts.
  def test_incomplete_declarations
    text = <<~TEXT
      Test creature CR 0 Soldier
      Small Beast, Neutral
      Armor Class 10 Hit Points 5 Speed 20 ft., fly
      #{scores}
      Damage Immunities poison (except special condition)
      Senses passive Perception 10
      Proficiency Bonus +2
      ACTIONS
      Trial. An example.
    TEXT
    result = fields(text)
    assert_equal 0, result.fetch("G").fetch("value")
    assert_nil result.fetch("I").fetch("value")
    assert_equal "unknown", result.fetch("AY").fetch("status")
    assert_nil result.fetch("AJ").fetch("value")
    assert_equal "Resistance: None | Immunity: Unknown | Vulnerability: None", result.fetch("AL").fetch("value")
  end

  # Only the qualified Flee minion convention establishes no Hit Dice.
  def test_minion_and_missing_hp_dice
    text = "Test creature CR 1 Minion\nSmall Beast, Neutral\nArmor Class 10 Hit Points 5 Speed 25 ft.\n#{scores}\nSenses passive Perception 10\nProficiency Bonus +2"
    result = fields(text, library: { "Name" => "Flee Mortals" })
    assert_equal "N/A", result.fetch("K").fetch("value")
    assert_equal 5, result.fetch("J").fetch("value")
    assert_equal "unknown", fields(text).fetch("K").fetch("status")
  end

  # Conditional flying is not a normal speed; a referenced rule is unknown.
  def test_conditional_and_repeated_movement
    leading = "Test creature CR 1 Soldier\nSmall Beast, Neutral\nArmor Class 10 Hit Points 5 (1d8) Speed "
    trailing = "\n#{scores}\nSenses passive Perception 10\nProficiency Bonus +2"
    result = fields(leading + "25 ft. (fly 55 ft. in alternate form)" + trailing)
    assert_equal 25, result.fetch("I").fetch("value")
    assert_equal 0, result.fetch("AU").fetch("value")
    result = fields(leading + "25 ft. (see Flight rules)" + trailing)
    assert_nil result.fetch("I").fetch("value")
    assert_equal 25, result.fetch("AT").fetch("value")
    assert_equal "unknown", result.fetch("AU").fetch("status")
    result = fields(leading + "25 ft., walk 30 ft." + trailing)
    assert_nil result.fetch("I").fetch("value")
    assert_equal "Repeated movement mode", result.fetch("AT").fetch("reason")
  end

  # Unrecognized numeric layouts and incomplete stat boundaries fail closed.
  def test_unclear_core
    text = "Test creature CR 1 Soldier\nSmall Beast, Neutral\nArmor Class varies Hit Points varies Speed 25 ft. (see shifting rules)\n#{scores}"
    result = fields(text)
    assert_nil result.fetch("L").fetch("value")
    assert_nil result.fetch("J").fetch("value")
    assert_nil result.fetch("K").fetch("value")
    assert_nil result.fetch("I").fetch("value")
    assert_nil result.fetch("AM").fetch("value")
    assert_equal "unknown", result.fetch("AL").fetch("status")
  end

  # Partial damage categories preserve qualified evidence while exact counts
  # and combined immunity totals are withheld.
  def test_unknown_defense_groups
    text = "Test creature CR 1 Soldier\nSmall Beast, Neutral\nArmor Class 10 Hit Points 5 (1d8) Speed 20 ft.\n#{scores}\nDamage Resistances fire (alternate mode)\nCondition Immunities prone (conditional)\nSenses passive Perception 10\nProficiency Bonus +2"
    preview = NMC::FieldPreview.for_book([profile(text)], { "Publisher" => "Example" })
    assert_equal 35, preview.fetch("positions")
    result = preview.fetch("rows").first.fetch("fields")
    assert_nil result.fetch("AI").fetch("value")
    assert_nil result.fetch("AJ").fetch("value")
    assert_nil result.fetch("AM").fetch("value")
    assert_equal ["NPC-00001"], preview.fetch("unknown_groups").find { |group| group.fetch("column") == "AI" }.fetch("ids")
    assert_equal({ "unknown" => 1 }, preview.fetch("summary").fetch("AI"))
  end

  # The accepted index and mentor-bound formula can corroborate a lost label.
  def test_level_category_without_title
    text = <<~TEXT
      Test creature
      Small Beast, Neutral
      Armor Class 10 Hit Points Four times their level (number of d4 Hit Dice equal to their level) Speed 20 ft.
      #{scores}
      Senses passive Perception 10
      Proficiency Bonus (PB) equals the mentor's bonus
      FEATURES
      Trial. An example.
    TEXT
    result = fields(text, indexed: "retainer")
    assert_equal "N/A", result.fetch("G").fetch("value")
    assert_equal 0, result.fetch("AJ").fetch("value")
    assert_equal "1d4 per retainer level", result.fetch("K").fetch("value")
    assert_nil fields(text).fetch("G").fetch("value")
    assert_nil fields(text.sub("mentor", "caregiver"), indexed: "retainer").fetch("G").fetch("value")
  end

  # Resolve variable flight as a formula, not a failed extraction or zero;
  # a temporary flight grant is not part of the primary configuration.
  def test_referenced_flight_rules
    header = "Test creature CR 1 Soldier\nSmall Beast, Neutral\nArmor Class 12 Hit Points 5 (1d8) Speed 20 ft. (see Flight Rule)\n#{scores}\nSenses passive Perception 10\nProficiency Bonus +2\n"
    formula = fields(header + "Flight Rule. The creature has a flying speed of 5 × PB feet.\nACTIONS\nTrial. Test.")
    assert_equal "formula", formula.fetch("AU").fetch("status")
    assert_nil formula.fetch("AU").fetch("value")
    assert_equal "formula", formula.fetch("I").fetch("status")
    assert_equal false, formula.fetch("AY").fetch("value")
    assert_equal 0, formula.fetch("AV").fetch("value")
    conditional = fields(header + "Flight Rule. The creature gains a flying speed equal to its walking speed if it is awake.\nACTIONS\nTrial. Test.")
    assert_equal 20, conditional.fetch("I").fetch("value")
    assert_equal 0, conditional.fetch("AU").fetch("value")
    assert_equal false, conditional.fetch("AY").fetch("value")
  end

  # The natural-state declaration must numerically corroborate walking speed.
  def test_referenced_natural_movement_and_condition
    text = <<~TEXT
      Test creature CR 1 Soldier
      Small Beast, Neutral
      Armor Class 12 Hit Points 5 (1d8) Speed 30 ft. (see Changing Limbs)
      #{scores}
      Condition Immunities flanked (see Changing Limbs), poisoned
      Senses passive Perception 10
      Proficiency Bonus +2
      Changing Limbs. The creature may alter its limbs. In its natural state, it has one eye and three legs.
      Its eye grants immunity to the flanked condition. If it loses its eye, it will lose immunity to the flanked condition.
      Legs. Each leg gives the creature a cumulative walking speed of 10 feet.
      ACTIONS
      Trial. Test.
    TEXT
    result = fields(text)
    assert_equal 30, result.fetch("I").fetch("value")
    assert_equal 30, result.fetch("AT").fetch("value")
    assert_equal 0, result.fetch("AU").fetch("value")
    assert_equal false, result.fetch("AY").fetch("value")
    assert_equal 2, result.fetch("AJ").fetch("value")
    assert_equal "flanked (see Changing Limbs); poisoned", result.fetch("AM").fetch("value")
    assert_nil fields(text.sub("10 feet.", "12 feet.")).fetch("I").fetch("value")
    assert_nil fields(text.sub("lose immunity", "retain immunity")).fetch("AJ").fetch("value")
  end

  # Parenthetical alternates retain the qualifier on each published descriptor.
  def test_qualified_parenthetical_lists
    header = "Test creature CR 1 Soldier\nSmall Beast, Neutral\nArmor Class 12 Hit Points 5 (1d8) Speed 20 ft.\n#{scores}\n"
    tail = "\nSenses passive Perception 10\nProficiency Bonus +2\nACTIONS\nTrial. Test."
    result = fields(header + "Damage Resistances fire (cold and acid in alternate form)\nCondition Immunities (grappled, restrained in alternate form)" + tail)
    assert_equal 3, result.fetch("AI").fetch("value")
    assert_equal "Resistance: fire; cold in alternate form; acid in alternate form | Immunity: None | Vulnerability: None", result.fetch("AL").fetch("value")
    assert_equal 2, result.fetch("AJ").fetch("value")
    assert_equal "grappled in alternate form; restrained in alternate form", result.fetch("AM").fetch("value")
    assert_equal 2, fields(header + "Damage Resistances none (fire and cold while transformed)" + tail).fetch("AI").fetch("value")
    assert_nil fields(header + "Damage Resistances fire (cold)" + tail).fetch("AI").fetch("value")
  end

  # A mutually exclusive affinity still represents each named catalog type.
  def test_explicit_affinity_choice
    text = <<~TEXT
      Test creature CR 1 Soldier
      Small Beast, Neutral
      Armor Class 12 Hit Points 5 (1d8) Speed 20 ft.
      #{scores}
      Damage Resistances determined by the creature's Attunement trait
      Senses passive Perception 10
      Proficiency Bonus +2
      Attunement. The creature has an affinity for one of the following damage types: acid, fire, or cold. The chosen type determines its damage resistance.
      ACTIONS
      Trial. Test.
    TEXT
    result = fields(text)
    assert_equal 3, result.fetch("AI").fetch("value")
    assert_equal "Resistance: acid (chosen affinity only); fire (chosen affinity only); cold (chosen affinity only) | Immunity: None | Vulnerability: None", result.fetch("AL").fetch("value")
    assert_nil fields(text.sub("or cold", "or mystery")).fetch("AI").fetch("value")
    assert_nil fields(text.sub("damage resistance.", "attack type.")).fetch("AI").fetch("value")
  end

  # A damage type printed in a condition field is not silently corrected.
  def test_unrecognized_condition_label
    text = "Test creature CR 1 Soldier\nSmall Beast, Neutral\nArmor Class 12 Hit Points 5 (1d8) Speed 20 ft.\n#{scores}\nDamage Immunities poison\nCondition Immunities poison\nSenses passive Perception 10\nProficiency Bonus +2"
    result = fields(text)
    assert_nil result.fetch("AM").fetch("value")
    assert_nil result.fetch("AJ").fetch("value")
    assert_equal "poison", result.fetch("AM").fetch("source")
  end

  # Preserve the exact dual label only under the verified publisher edition.
  # Different books, editions or a condition-only occurrence remain unknown.
  def test_verified_dual_poison_label
    text = "Test creature CR 1 Soldier\nSmall Beast, Neutral\nArmor Class 12 Hit Points 5 (1d8) Speed 20 ft.\n#{scores}\nDamage Immunities poison\nCondition Immunities poison\nSenses passive Perception 10\nProficiency Bonus +2"
    library = { "Name" => "Flee Mortals", "edition" => "Color v1.1, ISBN 978-1-7375124-5-5" }
    result = fields(text, library: library)
    assert_equal "poison", result.fetch("AM").fetch("value")
    assert_equal "published", result.fetch("AM").fetch("status")
    assert_equal "poison", result.fetch("AM").fetch("source")
    assert_match(/preserved verbatim/, result.fetch("AM").fetch("reason"))
    assert_equal 2, result.fetch("AJ").fetch("value")
    assert_equal %w[poison poison], result.fetch("AJ").fetch("source")
    assert_equal "Resistance: None | Immunity: poison | Vulnerability: None", result.fetch("AL").fetch("value")

    assert_nil fields(text, library: library.merge("edition" => "Other")).fetch("AM").fetch("value")
    assert_nil fields(text, library: library.merge("Name" => "Other")).fetch("AJ").fetch("value")
    assert_nil fields(text.sub("Damage Immunities poison\n", ""), library: library).fetch("AM").fetch("value")
    assert_equal "poisoned", fields(text.sub("Condition Immunities poison", "Condition Immunities poisoned"),
                                    library: library).fetch("AM").fetch("value")
  end

  # Six separate labels and a Markdown table carry scores, not modifiers.
  def test_table_ability_layout
    text = <<~TEXT
      Test creature CR 1 Soldier
      Medium Beast, Neutral
      Armor Class 10 Hit Points 5 (1d8) Speed 0 ft., swim 30 ft.
      | STR | DEX CON | | INT | WIS | CHA |
      | --- | --- | --- | --- | --- | --- |
      | 12 (+1) | 10 (+0) | 14 (+2) | 8 (-1) | 11 (+0) | 9 (-1) |
      Senses passive Perception 10
      Proficiency Bonus +2
      ACTIONS
      Trial. An example.
    TEXT
    result = fields(text)
    assert_equal [12, 10, 14, 8, 11, 9], ("AN".."AS").map { |column| result.fetch(column).fetch("value") }
    assert_equal 0, result.fetch("I").fetch("value")
    assert_equal false, result.fetch("AY").fetch("value")
  end
end
