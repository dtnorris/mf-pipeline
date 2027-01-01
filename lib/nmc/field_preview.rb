# frozen_string_literal: true

require "digest"
require "json"
require_relative "action_preview"
require_relative "action_timing_review"

module NMC
  # Read-only Stage 2 field outcomes for the accepted Flee-style stat-block
  # layout. A preview never authorizes workbook writes or acceptance.
  class FieldPreview
    COLUMNS = (%w[E F G H I J K L X Y] + ("AA".."AY").to_a).freeze
    SPEEDS = { "walk" => "AT", "fly" => "AU", "swim" => "AV", "climb" => "AW", "burrow" => "AX" }.freeze
    ABILITIES = %w[STR DEX CON INT WIS CHA].freeze
    TYPES = %w[Aberration Beast Celestial Construct Dragon Elemental Fey Fiend Giant Humanoid
               Monstrosity Ooze Plant Undead].freeze
    SIZE = /Tiny|Small|Medium|Large|Huge|Gargantuan/
    DAMAGE = %w[acid bludgeoning cold fire force lightning necrotic piercing poison psychic radiant slashing thunder].freeze
    CONDITIONS = %w[blinded charmed dazed deafened exhaustion flanked frightened grappled incapacitated invisible
                    paralyzed petrified poisoned prone restrained stunned unconscious].freeze
    DEFENSES = ["Damage Resistances", "Damage Immunities", "Damage Vulnerabilities", "Condition Immunities"].freeze
    METADATA = (DEFENSES + ["Saving Throws", "Skills", "Senses", "Languages", "Proficiency Bonus"]).freeze

    # Extract each supported field from independently verified profile spans.
    # Return explicit outcomes for all 35 positions, including deferred AG.
    def initialize(profile, library, reviewed_features: [])
      @identity = profile.fetch("identity")
      @library = library
      lines = profile.fetch("spans").join("\n").lines.map do |line|
        line.strip.sub(/\A#+\s+/, "")
      end.reject { |line| line.empty? || line.start_with?("<!--") }
      @text = lines.join(" ").gsub(/\s+/, " ").strip
      @fields = {}
      COLUMNS.each { |column| unknown(column, "Not established by supported source layout") }
      put("AG", nil, "deferred", "Lair discovery and counting deferred")
      %w[Y AA].zip(["5e Kind", "Publisher"]).each do |column, label|
        value = library[label]
        put(column, value, "library", label) if value.is_a?(String) && !value.empty?
      end
      anatomy
      statistics
      abilities_and_defenses
      @fields.merge!(ActionPreview.new(profile, library, reviewed_features: reviewed_features).result)
    end

    # Return versioned field outcomes with accepted locators and digest.
    # Source text is private review evidence, not a public test fixture.
    def result
      { "id" => @identity.fetch("id"), "name" => @identity.fetch("name"),
        "ranges" => @identity.fetch("ranges"), "profile_sha256" => @identity.fetch("profile_sha256"),
        "shared" => @identity.fetch("shared", []), "publisher_role" => @publisher_role,
        "fields" => @fields }
    end

    # Reconcile per-column counts without treating the preview as acceptance.
    # The caller supplies only profiles verified by AcceptedProfiles.
    def self.for_book(profiles, library, action_review: nil)
      review = ActionTimingReview.new(profiles, library, action_review) if action_review
      rows = profiles.map do |profile|
        records = review ? review.for_profile(profile.fetch("identity").fetch("id")) : []
        new(profile, library, reviewed_features: records).result
      end
      summary = COLUMNS.to_h do |column|
        [column, rows.map { |row| row.fetch("fields").fetch(column).fetch("status") }.tally]
      end
      unresolved = rows.flat_map do |row|
        row.fetch("fields").filter_map do |column, field|
          [column, field.fetch("reason"), row.fetch("id")] if field.fetch("status") == "unknown"
        end
      end
      groups = unresolved.group_by { |column, reason, _| [column, reason] }.map do |(column, reason), items|
        { "column" => column, "reason" => reason, "count" => items.size, "ids" => items.map(&:last) }
      end
      result = { "schema" => "nmc-field-preview/v1", "definition" => "NMCMCD/v1.1.0",
                 "positions" => rows.size * COLUMNS.size, "summary" => summary, "unknown_groups" => groups, "rows" => rows }
      result["action_timing_review"] = review.evidence if review
      result
    end

    private

    # Record an outcome, distinct from an unreviewed parser failure.
    def put(column, value, status, reason, source = nil)
      @fields[column] = { "value" => value, "status" => status, "reason" => reason, "source" => source }
    end

    # Unknowns are never silently converted to zero or absence.
    def unknown(column, reason, source = nil)
      put(column, nil, "unknown", reason, source)
    end

    # Record a directly published or normalized value.
    def published(column, value, source)
      put(column, value, "published", "Published field", source)
    end

    # Parse the contiguous core header through the ability heading; merged
    # Markdown lines and pipes do not change this semantic boundary.
    def statistics
      header = @text.match(/\bArmor Class\s+(.+?)\s+Hit Points\s+(.+?)\s+Speed\s+(.+?)(?=\s*\|?\s*STR\b)/i)
      return unless header

      armor, health, speed = header.captures
      if armor.match?(/\A\d+(?:\s*\([^()]+\))?\z/)
        published("L", armor.to_i, armor)
      elsif armor.match?(/\A\d+ plus PB\b/i)
        put("L", nil, "formula", "Nonconstant AC", armor)
      else
        unknown("L", "Unrecognized AC layout", armor)
      end
      hit_points(health)
      movement(speed.strip)
    end

    # Keep fixed and formula HP separate, retaining the complete printed dice.
    def hit_points(health)
      fixed = health.match(/\A(\d+)(?:\s*\((\d+d\d+(?:\s*[+−-]\s*\d+)?)\))?(?:\s+Souls\s+\d+\s*\([^()]+\))?\z/i)
      if fixed
        published("J", fixed[1].to_i, health)
        if fixed[2]
          published("K", fixed[2].tr("−", "-"), health)
        elsif @publisher_role == "Minion" && @library["Name"] == "Flee Mortals"
          put("K", "N/A", "not_applicable", "Publisher minion has no Hit Dice", health)
        else
          unknown("K", "Fixed HP without published Hit Dice", health)
        end
      elsif (variable = health.match(/number of\s+(d\d+)\s+Hit Dice equal to their\s+(caregiver's\s+)?level/i))
        put("J", nil, "formula", "Nonconstant HP", health)
        whose = variable[2] ? "caregiver" : "retainer"
        published("K", "1#{variable[1]} per #{whose} level", health)
      else
        unknown("J", "Unrecognized HP layout", health)
        unknown("K", "Unrecognized Hit Dice layout", health)
      end
    end

    # Parse only normal movement declarations. Recognized conditional forms
    # do not replace the primary speed; unresolved modes stay unknown.
    def movement(speed)
      speed = speed.sub(/\s*\|\s*\z/, "").strip
      conditional = speed.scan(/\(([^()]*)\)/).flatten
      primary = speed.gsub(/\s*\([^()]*\)/, "")
      parts = primary.split(",", -1).map(&:strip)
      parts = [""] if parts.empty?
      modes = {}
      parts.each do |part|
        match = part.match(/\A(?:(walk|fly|swim|climb|burrow)\s+)?(\d+)\s*ft\.?\z/i)
        unless match
          SPEEDS.each_value { |column| unknown(column, "Incomplete movement declaration", speed) }
          unknown("I", "Incomplete movement declaration", speed)
          unknown("AY", "Incomplete movement declaration", speed)
          return
        end
        mode = (match[1] || "walk").downcase
        if modes.key?(mode)
          SPEEDS.each_value { |column| unknown(column, "Repeated movement mode", speed) }
          unknown("I", "Repeated movement mode", speed)
          unknown("AY", "Repeated movement mode", speed)
          return
        end
        modes[mode] = match[2].to_i
      end
      unresolved = []
      evidence = [speed]
      variable_flight = false
      conditional.each do |clause|
        case clause
        when /\Ahover\z/i, /\A(?:fly\s+\d+\s*ft\.?\s+in .+|\d+\s+in .+)\z/i
          # Explicitly conditional alternate movement does not change primary.
        when /\Asee (.+)\z/i
          reference = referenced_rule(Regexp.last_match(1))
          resolution = movement_reference(reference, modes)
          if resolution
            evidence << resolution.fetch("source")
            variable_flight ||= resolution.fetch("formula")
          elsif clause.match?(/\b(?:Fly|Flight|Wings)\b/i)
            unresolved << "fly"
          else
            unresolved.concat(SPEEDS.keys)
          end
        else
          unresolved.concat(SPEEDS.keys)
        end
      end
      evidence = speed if evidence.one?
      SPEEDS.each do |mode, column|
        if unresolved.include?(mode)
          unknown(column, "Referenced or unclear movement rule", evidence)
        elsif mode == "fly" && variable_flight
          put(column, nil, "formula", "Nonconstant flying speed", evidence)
        elsif modes.key?(mode)
          published(column, modes.fetch(mode), evidence)
        else
          put(column, 0, "absence", "Mode omitted from complete movement declaration", evidence)
        end
      end
      walk, fly = %w[AT AU].map { |column| @fields.fetch(column).fetch("value") }
      if walk && fly
        put("I", [walk, fly].max, "derived", "Maximum normal walking/flying speed", evidence)
      elsif walk && @fields.fetch("AU").fetch("status") == "formula"
        put("I", nil, "formula", "Walking/flying maximum depends on flying formula", evidence)
      else
        unknown("I", "Walking/flying maximum unresolved", evidence)
      end
      if unresolved.any?
        unknown("AY", "Referenced or unclear movement rule", evidence)
      else
        published("AY", conditional.any? { |clause| clause.casecmp?("hover") }, evidence)
      end
    end

    # Locate an explicitly named in-block trait, never a linked sidebar.
    # Keep the immediately following text only until a named action section.
    def referenced_rule(name)
      body = @text[/\b#{Regexp.escape(name)}\.\s+(.+)/i, 1]
      body&.split(/\b(?:ACTIONS|BONUS ACTIONS|REACTIONS|FEATURES|VILLAIN ACTIONS|LEGENDARY ACTIONS|LAIR ACTIONS|UTILITY SPELLS)\b/, 2)&.first
    end

    # Recognize only the observed formula, conditional flight, and published
    # natural-state walking configuration. Other references remain unknown.
    def movement_reference(rule, modes)
      return unless rule

      first = rule.split(/(?<=\.)\s+/, 2).first
      return unless first

      if first.match?(/\A.+ has a flying speed of \d+\s*[×x]\s*PB feet\.\z/i) && !modes.key?("fly")
        return { "formula" => true, "source" => first }
      end
      if first.match?(/\A.+ gains a flying speed equal to (?:their|its) walking speed if .+\.\z/i) && !modes.key?("fly")
        return { "formula" => false, "source" => first }
      end
      # Natural-state limb count and per-leg speed corroborate the declared
      # walking speed; transforming later does not change the primary block.
      natural = rule[/\bIn (?:their|its) natural state, [^.]*?\b(one|two|three|four|five|six|seven|eight|nine|\d+) legs?\b[^.]*\./i]
      per_leg = rule[/\bLegs\.\s+Each leg gives .+? a cumulative walking speed of (\d+) feet\./i]
      return unless natural && per_leg

      words = %w[zero one two three four five six seven eight nine]
      legs = natural[/\b(one|two|three|four|five|six|seven|eight|nine|\d+) legs?\b/i, 1].downcase
      count = words.index(legs) || legs.to_i
      distance = per_leg[/\b(\d+) feet\./, 1].to_i
      return unless count.positive? && distance.positive? && modes["walk"] == count * distance

      { "formula" => false, "source" => [natural, per_leg] }
    end

    # Normalize explicit type, tags, size and challenge rating without using
    # inferred role, difficulty or family. Record publisher role in evidence.
    def anatomy
      header = @text.split(/\bArmor Class\b/i, 2).first
      role = header.match(/\bCR\s+(\d+(?:\/\d+)?)\s+([A-Za-z]+)/)
      if role
        rating = role[1].split("/").map(&:to_i)
        if rating.size == 1 || rating.last.positive?
          published("G", rating.size == 1 ? rating.first : rating.first.fdiv(rating.last), role[0])
        end
        @publisher_role = role[2]
      elsif (level_based = level_based_evidence(header))
        put("G", "N/A", "not_applicable", "Publisher level-based entry", level_based)
      end
      pattern = /\b(#{SIZE}(?: or #{SIZE})?)\s+(?:Swarm of #{SIZE}\s+)?(#{TYPES.join('|')})(?:s)?(?:\s*\(([^()]*)\))?\s*,/i
      match = header.match(pattern)
      return unless match

      published("H", match[1], match[0])
      published("E", TYPES.find { |type| type.casecmp?(match[2]) }, match[0])
      if match[3]
        published("F", match[3].split(",").map(&:strip).join("; "), match[0])
      else
        put("F", "None", "absence", "No explicit subtype tags", match[0])
      end
    end

    # Require an accepted publisher category and corroborating profile text.
    # A variable mentor/caregiver proficiency declaration can establish the
    # level-based entry even when the converted title loses its category label.
    def level_based_evidence(header)
      categories = @identity.fetch("matches", []).map { |item| item["indexed"] }.uniq
      return unless categories.one? && %w[companion retainer].include?(categories.first)

      category = categories.first
      return header if header.match?(/\b#{category}\b/i)

      owner = category == "companion" ? "caregiver" : "mentor"
      proficiency = @text[/\bProficiency Bonus\s+\(PB\)\s+equals the #{owner}'s bonus\b/i]
      return unless proficiency && @text.match?(/\bHit Points\b.*?number of\s+d\d+\s+Hit Dice equal to their\s+(?:caregiver's\s+)?level/i)

      [header, proficiency, "Accepted #{category} index"]
    end

    # Accept six marked ability-score pairs and read defenses only inside
    # the delimited statistics region, never from action or trait prose.
    def abilities_and_defenses
      start = @text.match(/\bSTR\b[\s|:-]*DEX\b[\s|:-]*CON\b[\s|:-]*INT\b[\s|:-]*WIS\b[\s|:-]*CHA\b/i)
      return unless start

      tail = @text[start.end(0)..]
      labels = METADATA.map { |label| Regexp.escape(label) }.join("|")
      score_text = tail.split(/\b(?:#{labels})\b/i, 2).first
      scores = score_text.scan(/(?<!\d)(\d+)\s*\(\s*[+−-]\s*\d+\s*\)/)
      if scores.size == ABILITIES.size
        ("AN".."AS").zip(scores).each { |column, score| published(column, score.first.to_i, score_text.strip) }
      end
      finish = tail.match(/\bProficiency Bonus\s+[+−-]?\d+\b/i)
      if !finish && @fields.fetch("G").fetch("status") == "not_applicable"
        # The publisher's level-based layout ends defenses before Senses.
        finish = tail.match(/\bSenses\s+/i)
      end
      # Missing stat boundaries mean absence cannot be established.
      return unless finish && scores.size == ABILITIES.size

      stats = tail[0...finish.begin(0)]
      defenses = DEFENSES.map do |label|
        raw = stats[/\b#{Regexp.escape(label)}\s+(.+?)(?=\s+\b(?:#{labels})\b|\z)/i, 1]
        descriptors(raw, label == "Condition Immunities" ? CONDITIONS : DAMAGE, label)
      end
      defense_fields(defenses)
    end

    # Parse explicit base and qualified parenthetical descriptor groups.
    # Only a recognized qualifier or verified in-block reference is accepted.
    def descriptors(raw, vocabulary, label)
      return { "raw" => nil, "items" => [], "keys" => [] } unless raw

      raw = raw.strip
      return { "raw" => raw, "items" => nil, "keys" => nil } if raw.empty?

      if label == "Damage Resistances"
        affinity = affinity_descriptors(raw, vocabulary)
        return affinity if affinity
      end

      items = []
      keys = []
      evidence = [raw]
      raw.split(";", -1).each do |group|
        group = group.strip
        return { "raw" => raw, "items" => nil, "keys" => nil } if group.empty?
        # A named condition followed by a reference and additional conditions.
        # Keep the explicit condition and corroborate the reference in-block.
        link = group.match(/\A(flanked)\s+\(see ([^()]+)\),\s*(.+)\z/i)
        if link && vocabulary == CONDITIONS
          rule = referenced_rule(link[2])
          grant = rule&.match(/\b[^.]*?immunity to the flanked condition[^.]*?\./i)&.[](0)
          loss = rule&.match(/\bIf [^.]*?lose immunity to the flanked condition\./i)&.[](0)
          return { "raw" => raw, "items" => nil, "keys" => nil } unless grant && loss

          remaining = descriptor_clause(link[3], vocabulary)
          return { "raw" => raw, "items" => nil, "keys" => nil } unless remaining

          items << "flanked (see #{link[2]})"
          keys << "flanked"
          evidence.concat([grant, loss])
          items.concat(remaining.fetch("items"))
          keys.concat(remaining.fetch("keys"))
          next
        end

        outer = group.match(/\A([^()]*)\(([^()]+)\)\z/)
        clauses = if outer
                    base = descriptor_clause(outer[1].strip, vocabulary)
                    qualified = descriptor_clause(outer[2].strip, vocabulary)
                    return { "raw" => raw, "items" => nil, "keys" => nil } unless base && qualified && qualified["qualified"]

                    [base, qualified]
                  else
                    [descriptor_clause(group, vocabulary)]
                  end
        return { "raw" => raw, "items" => nil, "keys" => nil } if clauses.any?(&:nil?)

        clauses.each do |clause|
          items.concat(clause.fetch("items"))
          keys.concat(clause.fetch("keys"))
        end
      end
      { "raw" => evidence.one? ? raw : evidence, "items" => items.uniq, "keys" => keys.uniq }
    end

    # Expand one explicit list and distribute a trailing qualifier to each
    # enumerated name. A bare None or empty base contributes no descriptors.
    def descriptor_clause(group, vocabulary)
      group = group.strip.downcase
      return { "items" => [], "keys" => [], "qualified" => false } if group.empty? || group == "none"

      tokens = vocabulary.join("|")
      match = group.match(/\A((?:#{tokens})(?:(?:,\s*(?:and\s+)?|\s+and\s+)(?:#{tokens}))*)(\s+.*)?\z/)
      return unless match

      qualifier = match[2].to_s
      return unless qualifier.empty? || qualifier.match?(/\A\s+(?:from|damage from|during|while|in|that|except)\b[^()]*\z/)

      names = match[1].split(/,\s*(?:and\s+)?|\s+and\s+/)
      { "items" => names.map { |name| name + qualifier }, "keys" => names,
        "qualified" => !qualifier.empty? }
    end

    # For an explicitly chosen single affinity, represent every enumerated
    # published descriptor with the mutual-exclusion qualifier. The count
    # describes catalog descriptors, not simultaneous active resistances.
    def affinity_descriptors(raw, vocabulary)
      return unless vocabulary == DAMAGE

      name = raw[/\Adetermined by .+?\b([A-Z][A-Za-z]+) trait\z/, 1]
      return unless name

      rule = referenced_rule(name)
      choice = rule&.match(/\A[^.]*?affinity for one of the fol(?:-\s*)?lowing damage types:\s*([^.]+)\.\s*The chosen type determines [^.]*?damage resistance[^.]*?\./i)
      return unless choice

      names = choice[1].downcase.split(/,\s*(?:or\s+)?|\s+or\s+/)
      return unless names.any? && names.all? { |type| vocabulary.include?(type) }

      { "raw" => [raw, choice[0]], "items" => names.uniq.map { |type| "#{type} (chosen affinity only)" },
        "keys" => names.uniq }
    end

    # Derive counts only from complete corresponding descriptors. Distinguish
    # known absence from unknown categories and preserve qualified source text.
    def defense_fields(defenses)
      resist, immune, vulnerable, conditions = defenses
      # The verified color v1.1 edition prints the same nonstandard label
      # under both distinct immunity headings. Retain the literal condition
      # label rather than assuming the publisher meant "poisoned".
      if @library["Name"] == "Flee Mortals" &&
         @library["edition"] == "Color v1.1, ISBN 978-1-7375124-5-5" &&
         immune["raw"] == "poison" && conditions["raw"] == "poison"
        conditions = conditions.merge(
          "items" => ["poison"], "keys" => ["poison"],
          "note" => "Published nonstandard condition label preserved verbatim; not normalized to poisoned"
        )
      end
      %w[AI AK].zip([resist, vulnerable]).each do |column, category|
        if category["keys"]
          put(column, category["keys"].size, "derived", "Distinct damage descriptors", category["raw"])
        else
          unknown(column, "Unresolved damage descriptors", category["raw"])
        end
      end
      if immune["keys"] && conditions["keys"]
        put("AJ", immune["keys"].size + conditions["keys"].size, "derived", "Damage plus condition immunities",
            [immune["raw"], conditions["raw"]])
      else
        unknown("AJ", "Unresolved immunity descriptors", [immune["raw"], conditions["raw"]])
      end
      categories = %w[Resistance Immunity Vulnerability].zip([resist, immune, vulnerable])
      rendered = categories.map do |name, category|
        items = category["items"]
        "#{name}: #{items.nil? ? 'Unknown' : items.empty? ? 'None' : items.join('; ')}"
      end.join(" | ")
      if categories.any? { |_, category| category["items"].nil? }
        put("AL", rendered, "unknown", "Unresolved damage descriptors", categories.map { |_, category| category["raw"] })
      else
        published("AL", rendered, categories.map { |_, category| category["raw"] })
      end
      if conditions["note"]
        put("AM", conditions.fetch("items").join("; "), "published", conditions.fetch("note"), conditions["raw"])
      elsif conditions["items"]
        published("AM", conditions["items"].empty? ? "None" : conditions["items"].join("; "), conditions["raw"])
      else
        unknown("AM", "Unresolved condition descriptors", conditions["raw"])
      end
    end
  end
end
