# frozen_string_literal: true

require "digest"
require "json"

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
      @previous = previous ? previous.fetch("body") : []
      @confirmed = {}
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

    # Waive only straight/right-curly apostrophe differences for a unique
    # normalized body title. Keep literal names and review ambiguous matches.
    def index_spelling_differs?(item, active)
      name = item.fetch("name")
      matches = item.fetch("matches")
      return false if matches.all? { |hit| hit["name"] == name }

      folded = name.tr("’", "'")
      return true if matches.any? { |hit| hit["name"].tr("’", "'") != folded }

      normalized = key(item)
      !active.one? { |entry| key(entry) == normalized }
    end

    # Record an explicit review item and all of its permissible resolutions.
    def issue(target, description, choices = [], candidates: nil)
      references = candidates || Array(target)
      locations = (@body + @indexes).select { |item| references.include?(item["ref"]) }.map do |item|
        item.slice("ref", "name", "page", "pdf", "index_page", "indexed", "ranges")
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
      # Reserve page-specific matches before assigning unconstrained occurrences.
      # Keep the original order and references in the report.
      paged, general = @indexes.partition { |item| item["page"] }
      (paged + general).each do |index|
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
        elsif @choices[ref] != "include" && index_spelling_differs?(item, active)
          issue(ref, "Index spelling differs. Verify title.", %w[include correct_boundary])
        end
      end
      @indexes.each do |index|
        next if index["match"] || index["excluded"]
        issue(index["ref"], "Index only. Check for a missing block or a non-entry.", %w[exclude])
      end
      active.group_by { |item| item.values_at("name", "page") }.each_value do |group|
        next if group.one? || !group.first["page"]
        refs = group.map { |item| item["ref"] }
        next if @choices[refs] == "retain_both"
        issue(refs, "Same name, book and page. Verify all or exclude one by entry.", %w[retain_both exclude])
      end
      check_boundaries(active)
      reuse_ids(active)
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
          if action == "confirm_id" || (action == "exclude" && target.is_a?(Array))
            fields << "entry"
            ref = Input.field(decision, "entry")
            unless problem["evidence"].any? { |item| item["ref"] == ref }
              raise Error, "Choose an entry from this exception"
            end
            if action == "confirm_id"
              raise Error, "Conflicting identity decisions" if @confirmed.key?(target)
              @confirmed[target] = ref
            end
            target = ref
          end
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
          @confirmed.delete_if { |_, ref| ref == target }
          @changes << { "entry" => target, "before" => before, "after" => entry.slice(*before.keys) }
        elsif action == "confirm_id"
          @changes << { "id" => problem["target"], "entry" => target, "decision" => action }
        else
          @changes << { "target" => target, "decision" => action }
        end
        raise Error, "Unexpected decision fields" unless (decision.keys - fields).empty?
        @choices[target] = action unless action == "confirm_id"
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
      sections = Extractor.sections(stats)
      kept = (Extractor.sections(slices(entry["ranges"])) - sections).empty?
      unless anchor && armor_offset(ranges) == anchor &&
             key("name" => title).downcase.include?(key("name" => name).downcase) &&
             stats.match?(Extractor::HEALTH) && kept && sections.any?(Extractor::SECTION) &&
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

    # Compare exact, separately framed source spans after editorial corrections.
    # Offsets alone can survive a swap of two equal-length profiles.
    def reuse_ids(active)
      @body.each { |entry| entry.delete("id") }
      active.each do |entry|
        spans = entry["ranges"].map { |start, finish| @source.text.byteslice(start...finish) }
        entry["profile_sha256"] = Digest::SHA256.hexdigest(JSON.generate(spans))
      end
      # Resolve inclusion before offering identity choices. Never infer a
      # unique locator just because one of two observations was excluded.
      current = @body.group_by { |entry| entry.values_at("name", "page") }
      ready = issues.empty?
      @previous.group_by { |entry| entry.values_at("name", "page") }.each do |locator, previous|
        observed = current.fetch(locator, [])
        candidates = observed.reject { |entry| entry["excluded"] }
        old = previous.select { |entry| entry["id"] }
        missing = []
        old.each do |item|
          entry = if previous.one? && observed.one?
                    candidates.first
                  else
                    match_profile(item, old, candidates)
                  end
          unless entry
            missing << item
            next
          end

          entry["id"] = item["id"]
          fields = %w[pdf ranges shared]
          if item.slice(*fields) != entry.slice(*fields)
            @changes << { "id" => item["id"], "accepted" => item.slice(*fields), "proposed" => entry.slice(*fields) }
          end
        end
        available = candidates.reject { |entry| entry["id"] }.map { |entry| entry["ref"] }
        missing.each do |item|
          if available.empty?
            issue(item["id"], "Previously accepted entry missing or moved. Reconcile the source.")
          elsif ready
            prompt = "Check accepted PDF #{item['pdf']} spans #{item['ranges']}. Choose entry #{available.join(' or ')}."
            issue(item["id"], prompt, %w[confirm_id], candidates: available)
          end
        end
      end
    end

    # Reuse a colliding ID only after explicit verification or a unique
    # match in both revisions. Legacy evidence has no profile digest.
    def match_profile(item, old, candidates)
      if (ref = @confirmed[item["id"]])
        return candidates.find { |entry| entry["ref"] == ref }
      end
      digest = item["profile_sha256"]
      return unless digest && old.one? { |entry| entry["profile_sha256"] == digest }

      matches = candidates.select { |entry| entry["profile_sha256"] == digest }
      matches.first if matches.one? && !@confirmed.value?(matches.first["ref"])
    end

    # Preserve existing rows. Allocate fresh IDs only after all issues clear.
    def assign
      @rows = @baseline.dup
      return unless issues.empty?

      next_id = @baseline.map { |row| row.first.delete_prefix("NPC-").to_i }.max || 0
      active = @body.reject { |item| item["excluded"] }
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
