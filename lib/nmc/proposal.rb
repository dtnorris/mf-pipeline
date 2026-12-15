# frozen_string_literal: true

module NMC
  # Reconcile actual body observations with independent index rows. Replay
  # successive, validated editorial batches against the same source revision.
  class Proposal
    attr_reader :evidence, :rows, :issues, :changes

    # Derive proposed identities and staging evidence, or raise Error for
    # invalid decisions. Never mutate the accepted mapping or allocate on disk.
    def initialize(source, baseline, previous, batches = [])
      @source = source
      @baseline = baseline
      @previous = previous
      @body = Extractor.new(source.pages, source.indexes.map { |item| item["name"] }.uniq).entries
      @body.each_with_index do |entry, index|
        entry["ref"] = format("B-%04d", index + 1)
        entry["markers"] = source.pages.find { |page| page["pdf"] == entry["pdf"] }.except("text")
      end
      @indexes = source.indexes.each_with_index.map { |item, index| item.merge("ref" => format("I-%04d", index + 1)) }
      @choices = {}
      @changes = []
      reconcile
      batches.each do |batch|
        @changes = []
        apply(batch)
        reconcile
      end
      assign
      @evidence = { "source" => source.binding, "body" => @body, "indexes" => @indexes,
                    "issues" => issues, "decisions" => batches, "coverage" => coverage }
    end

    private

    # Compare whitespace and typographic apostrophes without changing names.
    def key(item)
      item.fetch("name").tr("’", "'").split.join(" ")
    end

    # Record an explicit review item and all of its permissible resolutions.
    def issue(target, description, choices = [])
      references = Array(target)
      locations = (@body + @indexes).select { |item| references.include?(item["ref"]) }.map do |item|
        item.slice("name", "page", "pdf", "index_page", "indexed", "ranges")
      end
      @issues << { "exception" => format("E-%03d", @issues.size + 1), "target" => target,
                   "problem" => description, "allowed" => choices, "evidence" => locations }
    end

    # Attach each index occurrence to at most one compatible body profile.
    # Return blockers for unmatched evidence, ambiguous entries and collisions.
    def reconcile
      @issues = []
      @body.each do |item|
        item["matches"] = []
        item["excluded"] = @choices[item["ref"]] == "exclude"
      end
      active = @body.reject { |item| item["excluded"] }
      @indexes.each do |index|
        index["excluded"] = @choices[index["ref"]] == "exclude"
        index["match"] = nil
        next if index["excluded"]

        match = active.find do |entry|
          key(entry) == key(index) && (!index["page"] || index["page"] == entry["page"]) &&
            entry["matches"].none? { |ref| ref["indexed"] == index["indexed"] }
        end
        next unless match

        index["match"] = match["ref"]
        match["matches"] << index.slice("ref", "indexed", "name")
      end
      issue("book", "No usable body entries. Check source and extraction.") if active.empty?
      active.each do |item|
        ref = item["ref"]
        if !item["page"]
          issue(ref, "No printed marker. Repair the source and restart.")
        elsif item["warning"] || item["name"].to_s.empty?
          issue(ref, item["warning"] || "Missing title", %w[correct_boundary exclude])
        elsif item["matches"].empty? && @choices[ref] != "include"
          issue(ref, "Body only. Verify independent usability.", %w[include exclude correct_boundary])
        elsif item["matches"].any? { |hit| hit["name"] != item["name"] } &&
              @choices[ref] != "include"
          issue(ref, "Index spelling differs. Verify title.", %w[include correct_boundary])
        end
      end
      @indexes.each do |index|
        next if index["match"] || index["excluded"]
        issue(index["ref"], "Index only. Check for a missing block or a non-entry.", %w[exclude])
      end
      active.group_by { |item| item.values_at("name", "page") }.each_value do |group|
        next if group.one?
        refs = group.map { |item| item["ref"] }
        issue(refs, "Same name, book and page. Verify separate profiles.", %w[retain_both]) unless @choices[refs] == "retain_both"
      end
      check_boundaries(active)
    end

    # Reject overlapping independent blocks and retained entries without
    # sufficient location evidence. Shared rules may serve multiple entries.
    def check_boundaries(active)
      intervals = active.flat_map do |item|
        item.fetch("ranges").map { |start, finish| [start, finish, item["ref"]] }
      end.sort
      intervals.each_cons(2) do |left, right|
        issue(right.last, "Overlapping profiles", %w[correct_boundary exclude]) if left[1] > right[0]
      end
    end

    # Validate one batch against the currently visible issues before replay.
    # Raise Error for duplicate, contradictory, stale or unrecognized decisions.
    def apply(batch)
      raise Error, "Supply a nonempty decisions list" unless batch.is_a?(Array) && batch.any?
      used = []
      batch.each do |decision|
        raise Error, "Invalid decision" unless decision.is_a?(Hash)
        action = Input.field(decision, "decision")
        Input.field(decision, "reason")
        fields = %w[decision reason]
        if decision.key?("exception")
          fields << "exception"
          problem = issues.find { |item| item["exception"] == decision["exception"] }
          raise Error, "Unknown or disallowed exception decision" unless problem && problem["allowed"].include?(action)
          target = problem["target"]
        else
          fields << "entry"
          target = Input.field(decision, "entry")
          raise Error, "An entry permits only correct_boundary" unless action == "correct_boundary"
        end
        raise Error, "Conflicting decisions" if used.intersect?(Array(target))
        used.concat(Array(target))
        if action == "correct_boundary"
          fields.concat(%w[ranges shared name])
          entry = @body.find { |item| item["ref"] == target && !item["excluded"] }
          raise Error, "Unknown or unpaginated entry" unless entry && entry["page"]
          before = entry.slice("name", "ranges", "shared", "warning")
          correct(entry, decision)
          @changes << { "entry" => target, "before" => before, "after" => entry.slice(*before.keys) }
        else
          @changes << { "target" => target, "decision" => action }
        end
        raise Error, "Unexpected decision fields" unless (decision.keys - fields).empty?
        @choices[target] = action
      end
    end

    # Require ordered, nonempty byte spans that do not split UTF-8.
    # Return the corresponding source text or raise Error.
    def slices(ranges)
      raise Error, "Expected byte ranges" unless ranges.is_a?(Array)
      last = 0
      ranges.map do |range|
        unless range.is_a?(Array) && range.size == 2 && range.all?(Integer) &&
               last <= range[0] && range[0] < range[1] && range[1] <= @source.text.bytesize
          raise Error, "Invalid byte range"
        end
        last = range[1]
        text = @source.text.byteslice(range[0]...last)
        raise Error, "Range splits UTF-8" unless text.valid_encoding?
        text
      end.join("\n")
    end

    # Accept a source-backed title or boundary correction. Preserve the
    # starting printed leaf and require the stat block inside the new spans.
    def correct(entry, decision)
      name = decision.key?("name") ? Input.field(decision, "name") : Input.field(entry, "name")
      ranges = decision.fetch("ranges")
      evidence = slices(ranges)
      shared = decision.fetch("shared", entry["shared"])
      slices(shared)
      page = @source.pages.find { |leaf| leaf["pdf"] == entry["pdf"] }
      unless ranges.any? && ranges.first.first.between?(page["printed_offset"], page["offset"] + page["text"].bytesize - 1)
        raise Error, "Correction must start on the verified printed page"
      end
      anchor = armor_offset(entry["ranges"])
      title, _, stats = evidence.partition(/Armor Class\s+\d/i)
      unless anchor && armor_offset(ranges) == anchor &&
             key("name" => title).downcase.include?(key("name" => name).downcase) &&
             stats.match?(Extractor::HEALTH) && stats.match?(/(?:actions|features|speed)\s+\S/im) &&
             stats.strip.match?(/[.!?]\z/) && evidence.scan(/Armor Class\s+\d/i).one?
        raise Error, "Correction must retain this profile's title, statistics and complete text"
      end
      entry.merge!("name" => name, "ranges" => ranges, "shared" => shared, "warning" => nil)
    end

    # Return the absolute location of this block's AC, or nil if absent.
    def armor_offset(ranges)
      ranges.each do |start, finish|
        offset = @source.text.byteslice(start...finish).byteindex(/Armor Class\s+\d/i)
        return start + offset if offset
      end
      nil
    end

    # Preserve opaque IDs by publication and locator, independent of row order.
    # Never drop a previously accepted profile or recycle its number.
    def assign
      @rows = @baseline.dup
      remaining = @previous ? @previous.fetch("body").select { |item| item["id"] } : []
      old_counts = remaining.map { |item| item.values_at("name", "page") }.tally
      next_id = @baseline.map { |row| row.first.delete_prefix("NPC-").to_i }.max || 0
      active = @body.reject { |item| item["excluded"] }
      new_counts = active.map { |item| item.values_at("name", "page") }.tally
      active.each do |entry|
        locator = entry.values_at("name", "page")
        ambiguous = old_counts.fetch(locator, 0) > 1 || new_counts[locator] > 1
        old = remaining.find do |item|
          item.values_at("name", "page") == locator && (!ambiguous || item["ranges"] == entry["ranges"])
        end
        next unless old

        entry["id"] = old["id"]
        fields = %w[pdf ranges shared]
        if old.slice(*fields) != entry.slice(*fields)
          @changes << { "id" => old["id"], "accepted" => old.slice(*fields), "proposed" => entry.slice(*fields) }
        end
        remaining.delete(old)
      end
      remaining.each { |old| issue(old["id"], "Previously accepted entry missing or moved. Reconcile the source.") }
      return unless issues.empty?

      active.sort_by { |entry| entry["ranges"].first.first }.each do |entry|
        next if entry["id"]
        entry["id"] = format("NPC-%05d", next_id += 1)
        rows << [entry["id"], entry["name"], entry["page"], @source.book]
      end
    end

    # Return per-index counts and unmatched evidence for the operator report.
    def coverage
      { "lists" => @indexes.group_by { |row| row["indexed"] }.transform_values do |items|
          { "total" => items.length, "matched" => items.count { |item| item["match"] } }
        end,
        "body" => @body.size,
        "body_only" => @body.select { |item| item["matches"].empty? && !item["excluded"] }.map { |item| item["ref"] },
        "index_only" => @indexes.reject { |item| item["match"] || item["excluded"] }.map { |item| item["ref"] },
        "excluded" => (@body + @indexes).select { |item| item["excluded"] }.map { |item| item["ref"] } }
    end
  end
end
