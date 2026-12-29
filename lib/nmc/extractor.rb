# frozen_string_literal: true

module NMC
  # Find candidate profiles in page-marked Markdown. Only body evidence
  # starts a profile. Index names help read wrapped or merged titles.
  class Extractor
    # Clean text for matching and its half-open span in the original bytes.
    Line = Data.define(:text, :start, :finish, :native_region)
    NATIVE_STAT = /\A<!-- NATIVE REGION id=\d+ role=stat-block .* -->\z/
    CR_ROLE = %r{\ACR\s+\d+(?:/\d+)?\s+\p{L}.*\z}i
    XP = /\A(?:\d+|\d{1,3}(?:,\d{3})+)\s+XP\z/i
    # Permit short, interleaved captions in a converted header. A distant
    # stat line must trigger review instead of inheriting an earlier title.
    HEADER_WINDOW = 15
    SIZE = /\A(?:Tiny|Small|Medium|Large|Huge|Gargantuan)\s+(?:or \w+ )?\p{Lu}[^.,]*,/
    ARMOR = /\AArmor Class\s+\d/i
    HEALTH = /\bHit Points\s+(?:\d|\w+ times\b)/i
    SECTION = /\A(?:Actions|Features)\z/i
    ACTION_SECTION = /\A(?:(?:Bonus |Legendary )?Actions|Features|Reactions)\z/i
    RESUME = Regexp.union(ACTION_SECTION, /\A\d+(?:st|nd|rd|th) Level:/i)
    RULE = /(?:\p{Lu}[\p{L}’-]+ ){1,3}\p{Lu}[\p{L}’-]+:(?: (.+))?\z/
    SIDEBAR = /\A(?:[\p{L}'’-]+ )*(?:Magic Items|Tactics)\z/
    HEADING = /\A\p{Lu}[\p{L}'’-]+(?: (?:\p{Lu}[\p{L}'’-]+|and|of|the|in)){1,6}\z/

    # Bind ordered page hashes and indexed title strings. No files are read.
    def initialize(pages, names)
      @pages = pages
      @names = names
    end

    # Return proposed identities, evidence ranges and unresolved warnings in
    # body order. Missing page hash fields raise KeyError.
    def entries
      shared = Hash.new { |links, name| links[name] = [] }
      profiles = []
      @pages.each do |page|
        lines = source_lines(page)
        starts = headers(lines)
        # A full stop on the preceding leaf does not rule out another section.
        if profiles.any? && profiles.last["pdf"] == page["pdf"] - 1
          prefix = lines.take(starts.empty? ? lines.size : starts.first.first)
          section = prefix.find { |line| line.text.match?(ACTION_SECTION) }
          if section
            warning = "Possible continuation on PDF #{page['pdf']} at byte #{section.start}"
            profiles.last["warning"] = [profiles.last["warning"], warning].compact.join("; ")
          end
        end
        sidebars = find_links(lines, starts, shared)
        starts.each_with_index do |(start, name, warnings), index|
          stop = starts[index + 1]&.first || lines.length
          ranges = boundaries(lines[start...stop], sidebars, warnings)
          label = page.fetch("page")
          label = nil if lines[start].start < (page["printed_offset"] || 0)
          profiles << { "name" => name, "page" => label, "pdf" => page.fetch("pdf"),
                        "ranges" => ranges, "warning" => (warnings.join("; ") unless warnings.empty?) }
        end
      end
      profiles.each { |profile| profile["shared"] = shared[profile["name"].downcase].dup }
    end

    # Return normalized section headings with at least one line of content.
    # A corrected profile must still contain an Actions or Features section.
    def self.sections(text)
      lines = text.each_line.map { |line| line.strip.sub(/\A#+\s+/, "") }
                  .reject { |line| line.empty? || line.start_with?("<!--") }
      lines.each_cons(2).filter_map do |heading, following|
        heading.downcase if heading.match?(ACTION_SECTION) && !following.match?(ACTION_SECTION)
      end
    end

    private

    # Read a page into Lines, ignoring conversion markers, folios and running
    # heads. Missing text or the absolute byte offset raises KeyError.
    def source_lines(page)
      cursor = page.fetch("offset")
      source = page.fetch("text")
      native_region = nil
      review = source.include?("review=required")
      source.each_line.filter_map do |raw|
        first = cursor
        cursor += raw.bytesize
        text = raw.strip.sub(/\A#+\s+/, "")
        if text.start_with?("<!--")
          # Use the marker byte offset, since region IDs can repeat across pages.
          native_region = !review && text.match?(NATIVE_STAT) ? first : nil
          next
        end
        next if text.empty? || text == page["page"]
        next if text.match?(/\AChapter \d+:/i) || text.match?(/\A[A-Z][A-Z ,'-]+!\z/)

        Line.new(text, first, first + raw.chomp.bytesize, native_region)
      end
    end

    # Find size/type headers and orphaned AC or HP lines. A lone anchor
    # still starts an exception, never a silently skipped entry.
    def headers(lines)
      starts = []
      pending = nil
      lines.each_with_index do |line, index|
        size = line.text.match?(SIZE)
        unless size
          hp = line.text.match?(/\AHit Points /i) && line.text.match?(HEALTH)
          next unless hp || line.text.match?(ARMOR)
          next if hp && index.positive? && lines[index - 1].text.match?(ARMOR)

          nearby = pending && index - pending <= HEADER_WINDOW
          pending = nil
          next if nearby
        end
        pending = index if size
        start, name, warnings = title(lines, index)
        if starts.any? && start <= starts.last.first
          start, name, warnings = index, "", ["Overlapping headers"]
        end
        warnings << "Missing size/type header" unless size
        starts << [start, name, warnings]
      end
      starts
    end

    # Native bbox places CR/role and XP between the indexed title and size.
    # Keep both metadata lines in the evidence. Never borrow a neighboring
    # region's name or apply the extended lookup to orphaned AC/HP anchors.
    def native_title(lines, index)
      region = lines[index].native_region
      return unless region && index >= 3 && lines[index].text.match?(SIZE)

      name, role, xp = lines[index - 3, 3]
      return unless name.native_region == region && @names.include?(name.text)
      return unless role.text.match?(CR_ROLE) && xp.text.match?(XP)

      [index - 3, name.text, []]
    end

    # Resolve a native header or the one or two lines above a legacy anchor.
    # Report joined headings and missing titles for explicit review.
    def title(lines, index)
      return [index, "", ["Missing title"]] if index.zero?

      native = native_title(lines, index)
      return native if native

      name = lines[index - 1].text.sub(/\s+CR \d.*\z/, "")
      if index >= 2
        joined = "#{lines[index - 2].text} #{name}"
        return [index - 2, joined, []] if @names.include?(joined)
      end
      return [index - 1, name, []] if @names.include?(name)
      if !name.match?(/\A\p{Lu}[^.]{0,100}\z/) || name.match?(ARMOR) || name.match?(SIZE)
        return [index, "", ["Missing title"]]
      end

      suffix = @names.select { |candidate| name.end_with?(" #{candidate}") }.max_by(&:length)
      if suffix
        return [index - 1, suffix, []] if name == "#{suffix} #{suffix}"

        return [index - 1, suffix, ["Possible merged titles"]]
      end
      if name.end_with?(" Retainer") && @names.include?(name.delete_suffix(" Retainer"))
        return [index - 1, name.delete_suffix(" Retainer"), ["Possible role in title"]]
      end

      [index - 1, name, []]
    end

    # Record only explicit lair references and named companion sidebars.
    # Return the corresponding spans to omit from this page's body blocks.
    def find_links(lines, starts, shared)
      sidebars = []
      lines.each_with_index do |line, index|
        if line.text == "Lair Actions"
          intro = lines[index + 1]
          name = intro&.text&.[](/\ban? (.+?) can take lair\b/i, 1)
          shared[name.downcase] << [line.start, intro.finish] if name
        elsif (heading = line.text.match(RULE))
          subject = heading[1] || lines[index + 1]&.text
          name = "#{subject} Companion"
          next unless @names.include?(name) || starts.any? { |_, title, _| title == name }

          if heading.begin(0).positive?
            owner = starts.reverse.find { |start, _, _| start < index }
            owner.last << "Shared heading inside a sentence" if owner
            next
          end
          stop = starts.find { |start, _, _| start > index }&.first || lines.length
          sidebar = lines[index...stop].take_while { |part| !part.text.match?(RESUME) }
          next if sidebar.empty?

          span = [line.start, sidebar.last.finish]
          shared[name.downcase] << span
          sidebars << span
        end
      end
      sidebars
    end

    # A completed utility list can end a profile without punctuation. The
    # final frequency row may wrap across lines, omit "each", or carry an
    # explicit parenthetical spell level. Return the line index that
    # completes the list, or nil for an empty or unmarked tail.
    def marked_utility_ending(lines)
      heading = lines.rindex("UTILITY SPELLS")
      return unless heading
      return if lines.drop(heading + 1).any? { |line| line.match?(RESUME) || line.casecmp?("VILLAIN ACTIONS") }

      frequency = %r{\A(?:At will|[1-9]\d*/day(?: each)?): }
      tail = lines.drop(heading + 1)
      start = tail.rindex { |line| line.match?(frequency) }
      return unless start

      spell = /\A[a-z][a-z'’-]*(?: [a-z][a-z'’-]*)*(?: \(at [1-9]\d*(?:st|nd|rd|th) level\))? [A+]\z/
      (start...tail.length).filter_map do |index|
        row = tail[start..index].join(" ").sub(frequency, "")
        completed = !row.strip.empty? && row.split(",", -1).all? { |item| item.strip.match?(spell) }
        heading + 1 + index if completed
      end.last
    end

    # Trim prose only inside the final span. A later discontiguous span may
    # contain features following shared rules and must never be discarded.
    def trim_trailing_prose(parts)
      lines = parts.flatten.map(&:text)
      completion = marked_utility_ending(lines)
      return unless completion && completion < lines.length - 1

      preceding = lines.length - parts.last.length
      return if completion < preceding

      parts[-1] = parts.last.take(completion - preceding + 1)
    end

    # Split interrupted profiles around companion rules. Treat a trailing
    # tactics or equipment section as separate prose after the last action.
    # Return byte ranges and append warnings for unclear boundaries.
    def boundaries(body, sidebars, warnings)
      parts = [[]]
      body.each_with_index do |line, index|
        if index.positive? && sidebars.any? { |start, stop| line.start.between?(start, stop - 1) }
          parts << [] unless parts.last.empty?
          next
        end
        if index.positive? && line.text.match?(SIDEBAR)
          break unless body.drop(index).any? { |rest| rest.text.match?(RESUME) }

          warnings << "Interleaved sidebar"
        end
        parts.last << line
      end
      parts.pop if parts.last.empty?
      trim_trailing_prose(parts)
      lines = parts.flatten.map(&:text)
      warnings << "Missing Armor Class" unless lines.any?(ARMOR)
      warnings << "Missing Hit Points" unless lines.any?(HEALTH)
      warnings << "Check action boundaries" unless lines.grep(SECTION).size == 1
      unless lines.last.match?(/[.!?]\z/) || marked_utility_ending(lines) == lines.length - 1
        warnings << "Possible continuation"
      end
      actions = lines.drop_while { |text| !text.match?(SECTION) }
      if actions.grep(HEADING).any? { |text| !text.match?(RESUME) && text != text.upcase }
        warnings << "Possible embedded heading"
      end
      parts.map { |part| [part.first.start, part.last.finish] }
    end
  end
end
