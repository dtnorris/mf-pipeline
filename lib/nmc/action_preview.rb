# frozen_string_literal: true

require_relative "error"

module NMC
  # Read-only option evidence from the accepted primary stat-block spans.
  # Layout support is bounded; ambiguous source yields unknown, not zero.
  class ActionPreview
    COLUMNS = %w[X AB AC AD AE AF AH].freeze
    SECTIONS = {
      "ACTIONS" => "AB", "BONUS ACTIONS" => "AC", "BONUS ACTION" => "AC",
      "REACTIONS" => "AD", "REACTION" => "AD", "LEGENDARY ACTIONS" => "AE",
      "VILLAIN ACTIONS" => "AE", "FEATURES" => "features",
      "LAIR ACTIONS" => "deferred", "UTILITY SPELLS" => "utility",
      "MYTHIC ACTIONS" => "other", "TRAITS" => "AH"
    }.freeze
    LINKED_SPELL_TIMES = { "A" => "AB", "B" => "AC", "R" => "AD", "+" => nil }.freeze
    SMALL_WORDS = /of|the|a|an|and|or|to|from|in|on|with|for|at|by|as|into|out|up|down|over|under|without|is|not/
    TITLE_WORD = /[[:upper:]][[:alpha:]’'\-]*/
    # Require a complete title terminator; otherwise a shorter alternative
    # such as "a" can incorrectly match the start of "and".
    TITLE = /\A(?:(?:\d+(?:st|nd|rd|th) Level|Action \d+):\s+)?\*?(#{TITLE_WORD}(?:[ ,]+(?:#{TITLE_WORD}|#{SMALL_WORDS}\b))*[!?]*)(?:\s*\([^()]*\))*\s*(?:\.(?=\s|\z)|(?<=[!?])(?=\s|\z))\s*/
    GRANT = /\b(?:can |may )?(?:use|uses) (?:a|their|its|his|her) reaction\b/i

    # Accept primary spans, library binding, accepted identity and validated
    # feature-timing decisions. Unused decisions raise Error.
    def initialize(profile, library, reviewed_features: [])
      @library = library
      @identity = profile.fetch("identity")
      @lines = profile.fetch("spans").join("\n").lines.map do |line|
        line.strip.sub(/\A#+\s+/, "").delete("\u00ad")
      end.reject { |line| line.empty? || line.start_with?("<!--") }
      @entries = []
      @sections = []
      @headings = []
      @utility = []
      @villain_intro = []
      @unknown = {}
      @reviewed_features = reviewed_features.dup
    end

    # Return seven typed field outcomes and their private source evidence.
    def result
      return blocked("Action layout lacks a complete stat metadata anchor") unless parse
      return blocked("Repeated or interleaved action sections") if @headings.uniq.size != @headings.size
      active_sections = @sections.reject { |section| %w[deferred other].include?(section) }
      return blocked("Utility spell section is not terminal") if active_sections.include?("utility") && active_sections.last != "utility"

      options = Hash.new { |hash, key| hash[key] = [] }
      spells = []
      resistances = []
      @entries.reject! do |entry|
        entry["body"].empty? && @entries.any? { |other| other["name"] == entry["name"] &&
                                        other["section"] == entry["section"] && !other["body"].empty? }
      end
      @entries.each do |entry|
        category = entry.fetch("section")
        next if %w[deferred other].include?(category)

        title = entry.fetch("name")
        next if title.casecmp?("Multiattack")
        if entry["body"].empty?
          mark_unknown([category, "X"], "Named entry lacks rules text", entry)
        end

        spells << entry if spell_grant?(entry)
        resistances << entry if title.casecmp?("Legendary Resistance")
        category = trait_category(entry) if %w[AH features].include?(category)
        options[category] << entry if category
      end
      raise Error, "Unused reviewed feature timing" unless @reviewed_features.empty?

      utility_spells(options, spells)
      results = %w[AB AC AD AE AH].to_h do |column|
        entries = options[column].uniq { |entry| entry.fetch("name").downcase }
        reason = if entries.any? { |entry| entry.key?("timing_review") }
                   "Distinct options including reviewed feature timing"
                 else
                   "Distinct published options"
                 end
        [column, @unknown[column] || field(entries.size, "derived", reason, entries)]
      end
      results["X"] = if spells.any?
                       field(true, "published", "Explicit spell designation or grant", spells)
                     elsif @unknown["X"]
                       @unknown.fetch("X")
                     else
                       field(false, "published", "No explicit spell grant in supported layout", [])
                     end
      results["AF"] = resistance_count(resistances)
      results
    end

    private

    # Match complete line-start named entries, including wrapped qualifiers.
    # A bare prose continuation is never promoted to a section heading.
    def parse
      index = @lines.rindex { |line| line.match?(/\bProficiency Bonus\b/) }
      index ||= @lines.rindex { |line| line.start_with?("Languages ") }
      return false unless index && @lines.any? { |line| line.include?("Armor Class") } &&
                          @lines.any? { |line| line.include?("Senses") }

      section = "AH"
      heading = "Traits"
      current = nil
      lines = @lines.drop(index + 1)
      until lines.empty?
        line = lines.shift
        if SECTIONS.key?(line)
          section = SECTIONS.fetch(line)
          heading = line
          @sections << section
          @headings << line.sub(/\A(BONUS ACTION|REACTION)S?\z/, '\1')
          current = nil
          next
        end
        if section == "utility"
          @utility << line
          next
        end
        next if %w[deferred other].include?(section)
        next if line.match?(/\A(?:CHAPTER \d+:|\d+\z)/)

        # The printed title qualifier can wrap to the next native line.
        while line.count("(") > line.count(")") && lines.first && !SECTIONS.key?(lines.first)
          line += " " + lines.shift
        end
        match = line.match(TITLE)
        # A wrapped reference or place name completing an incomplete
        # sentence is not a second option in this section.
        if match && continuation_reference?(match, line, current, lines)
          current["body"] += " " + line
        elsif match
          current = { "section" => section, "heading" => heading, "name" => match[1],
                      "label" => match[0].strip, "body" => line[match.end(0)..] }
          @entries << current
        elsif current
          current["body"] += " " + line
        elsif heading == "VILLAIN ACTIONS"
          @villain_intro << line
        elsif section != "AE" && section != "AH"
          columns = section == "features" ? %w[AB AC AD AH X] : [section, "X"]
          mark_unknown(columns, "Unparsed action-section opening", line)
        end
      end
      # The stated option count corroborates numbered Villain Action entries;
      # it is not a per-round budget. Never substitute it for missing titles.
      if @headings.include?("VILLAIN ACTIONS")
        declared = @villain_intro.join(" ")[/\bhas (one|two|three|four|five|\d+) villain actions?\b/i, 1]
        expected = declared && (%w[zero one two three four five].index(declared.downcase) || declared.to_i)
        numbers = @entries.filter_map do |entry|
          entry["label"][/\AAction (\d+):/, 1]&.to_i if entry["heading"] == "VILLAIN ACTIONS"
        end
        unless expected && numbers.sort == (1..expected).to_a
          mark_unknown(["AE"], "Incomplete numbered Villain Action options", [@villain_intro, numbers])
        end
      elsif @sections.include?("AE") && @entries.none? { |entry| entry["section"] == "AE" }
        mark_unknown(["AE"], "No named legendary option parsed", [])
      end
      %w[AB AC AD].each do |column|
        if @sections.include?(column) && @entries.none? { |entry| entry["section"] == column }
          mark_unknown([column, "X"], "Declared section has no parsed options", column)
        end
      end
      return false if @entries.empty? && @sections.empty?

      true
    end

    # A plain name after "to the" or "into the" completes an unfinished
    # locative phrase, even when another sentence follows its first period.
    # Otherwise preserve the narrower previously declared option-reference
    # rule. Do not swallow qualified or explicitly numbered option labels.
    def continuation_reference?(match, line, current, lines)
      return false unless current
      return true if match[0].strip == "#{match[1]}." &&
                     current["body"].match?(/\b(?:to|into) the\z/i)

      match.end(0) == line.length &&
        current["body"].match?(/\b(?:by|uses?|using|with|from|of|to|and|or)\z/i) &&
        @entries.any? { |entry| entry["name"] == match[1] && !entry["body"].empty? } &&
        (lines.empty? || SECTIONS.key?(lines.first) || lines.first.match?(TITLE))
    end

    # Explicit published spell levels or a self-subject casting grant are
    # positive evidence. A spell attack alone or an ally's spell is not.
    def spell_grant?(entry)
      return true if entry.fetch("name").match?(/\A(?:Innate )?Spellcasting\z/i) ||
                     entry.fetch("label").match?(/\b(?:Cantrip|\d+(?:st|nd|rd|th)[- ]Level Spell)\b/i)

      name = @identity.fetch("name")
      owner = name.split.last.to_s.downcase
      entry.fetch("body").match?(/\A(?:The #{Regexp.escape(owner)}|#{Regexp.escape(name)}) (?:can cast|casts)\b/i)
    end

    # Classify explicitly granted trait/feature options, not effects granted
    # to allies. Unclassified level-gated features stay unresolved.
    def trait_category(entry)
      title, body = entry.values_at("name", "body")
      return "AB" if title == "Signature Attack"

      return "AC" if body.match?(/\AAs a bonus action\b/i)
      return "AD" if body.match?(/\AAs a reaction\b/i)
      return "AB" if body.match?(/\AAs an action\b|\AThe \S+ takes the Attack action\b/i)

      # A conditional entry-specific reaction/bonus action with a clear
      # self subject. Do not count reactions granted to other targets.
      name = @identity.fetch("name")
      words = name.split
      owner = words.last == "Companion" ? words[-2].to_s.downcase : words.last.to_s.downcase
      subject = /(?:the (?:#{Regexp.escape(owner)}|retainer|companion)|#{Regexp.escape(name)})/
      if body.match?(/\b#{subject}\s+#{GRANT.source}/i)
        return "AD"
      end
      if body.match?(/\b#{subject}\s+can\b[^.]*? as a bonus action\b/i) ||
         body.match?(/\A(?:If|When) #{subject}\b[^.]*?, (?:they|it|he|she) can\b[^.]*? as a bonus action\b/i)
        return "AC"
      end
      if entry["section"] == "features"
        return "AH" if body.match?(/\AWhen\b|\bno action required\b/i) && !body.match?(GRANT)
        return "AH" if body.match?(/\AWhen\b/i) && body.match?(/\b(?:each (?:ally|creature)|the target)\b/i)

        reviewed = reviewed_timing(entry)
        return reviewed if reviewed

        mark_unknown(%w[AB AC AD AH], "Unclassified level-gated feature", entry)
        return nil
      end
      if body.match?(GRANT) && !body.match?(/\b(?:another creature|the target|each ally|each creature)\b[^.]*?#{GRANT.source}/i)
        mark_unknown(%w[AD AH], "Unresolved reaction actor in trait", entry)
      end
      "AH"
    end

    # Consume an exact reviewed label only at the otherwise-unclassified
    # feature fallback. Explicit published timing always takes precedence.
    def reviewed_timing(entry)
      record = @reviewed_features.find { |item| item.fetch("label") == entry.fetch("label") }
      return unless record

      @reviewed_features.delete(record)
      entry["timing_review"] = record
      record.fetch("column")
    end

    # Parse the publisher's explicit casting-time symbols, not spell names
    # from an external rulebook. Longer casting is retained, not counted.
    def utility_spells(options, spells)
      return unless @sections.include?("utility")

      text = @utility.join(" ")
      unless @library["Name"] == "Flee Mortals" &&
             @library["edition"] == "Color v1.1, ISBN 978-1-7375124-5-5" &&
             text.match?(/\bcan cast the following spells\b/i)
        mark_unknown(%w[X AB AC AD], "Unverified utility spell grammar", text)
        return
      end
      spells << { "section" => "UTILITY SPELLS", "source" => text }
      groups = text.split(/(At will|\d+\/day(?: each)?):\s*/i)
      if groups.size < 3
        mark_unknown(%w[AB AC AD], "Missing utility casting-time list", text)
        return
      end
      groups.drop(1).each_slice(2) do |frequency, group|
        unless group
          mark_unknown(%w[AB AC AD], "Missing utility spell list", frequency)
          next
        end
        group.split(",").each do |item|
          match = item.strip.match(/\A([[:lower:]][[:lower:]'’ -]*(?:\s*\([^()]+\))?)\s+([ABR+])\z/)
          unless match
            mark_unknown(%w[AB AC AD], "Unresolved utility casting-time marker", item)
            next
          end
          category = LINKED_SPELL_TIMES.fetch(match[2])
          options[category] << { "name" => match[1].strip, "section" => "UTILITY SPELLS",
                                 "label" => item.strip, "body" => "#{frequency}: #{group}" } if category
        end
      end
    end

    # Legendary resistance uses are independent from villain actions.
    def resistance_count(entries)
      return field(0, "absence", "No designated legendary resistance", []) if entries.empty?
      if entries.one? && (match = entries.first.fetch("label").match(/\((\d+)\/Day\)/i))
        return field(match[1].to_i, "published", "Primary legendary resistance allowance", entries)
      end

      field(nil, "unknown", "Unresolved legendary resistance allowance", entries)
    end

    # Uniform evidence shape matches existing core preview outcomes.
    def field(value, status, reason, source)
      { "value" => value, "status" => status, "reason" => reason, "source" => source }
    end

    # Unknown is explicit and localized to affected counts where possible.
    def mark_unknown(columns, reason, source)
      (columns & COLUMNS).each { |column| @unknown[column] = field(nil, "unknown", reason, source) }
    end

    # Structural ambiguity affects all seven action outcomes, not core fields.
    def blocked(reason)
      raise Error, "Reviewed feature timing cannot be applied to a blocked layout" unless @reviewed_features.empty?

      COLUMNS.to_h { |column| [column, field(nil, "unknown", reason, @sections)] }
    end
  end
end
