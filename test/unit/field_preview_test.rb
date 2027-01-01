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
