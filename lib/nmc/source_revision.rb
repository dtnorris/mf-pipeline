# frozen_string_literal: true

require_relative "accepted_profiles"

module NMC
  # Rebind accepted identities to a reviewed, length-preserving permutation
  # of the same edition. No extraction, editorial replay or ID allocation.
  class SourceRevision
    attr_reader :evidence, :rows, :issues, :changes

    # Verify a review against the immutable base and current source, and
    # produce a proposal compatible with the existing acceptance workflow.
    # Raise Error on changed inputs, unreviewed ranges or invalid evidence.
    def initialize(catalog, source, review_text)
      review = JSON.parse(review_text)
      previous = catalog.books.fetch(source.book) { raise Error, "Stage 1 is not accepted" }
      old_hash = previous.fetch("source").fetch("markdown")
      new_hash = source.binding.fetch("markdown")
      unless review.values_at("schema", "status", "base_catalog", "old_markdown_sha256", "new_markdown_sha256") ==
             ["mf-source-revision-review/v1", "unaccepted-candidate", catalog.version, old_hash, new_hash] &&
             old_hash != new_hash &&
             review.fetch("baseline_identities_sha256") == Input.hash_file(File.join(File.dirname(catalog.path), "identities.json"))
        raise Error, "Stale or invalid source revision review"
      end
      expected = JSON.parse(JSON.generate(previous.fetch("source")))
      expected["markdown"] = new_hash
      expected.fetch("library")["sha256"] = new_hash
      ignored = %w[registry strategy warnings]
      unless expected.except(*ignored) == source.binding.except(*ignored) &&
             review.fetch("pdf_sha256") == source.binding["pdf"]
        raise Error, "Edition or non-Markdown binding changed"
      end

      old_text, regions = original_bytes(source.text, review.fetch("pages"))
      raise Error, "Permutation does not reproduce accepted source" unless Digest::SHA256.hexdigest(old_text) == old_hash

      @evidence = JSON.parse(JSON.generate(previous))
      @rows = catalog.workbook.rows
      @issues = []
      records = review.fetch("profiles")
      by_id = records.to_h { |record| [record.fetch("id"), record] }
      raise Error, "Duplicate or empty profile review" unless by_id.any? && by_id.size == records.size

      @evidence.fetch("body").each do |entry|
        record = by_id.delete(entry["id"])
        revise(entry, record, regions, old_text, source.text)
      end
      raise Error, "Unknown reviewed profile" unless by_id.empty?

      @evidence["source"] = source.binding
      AcceptedProfiles.new(source, @evidence, rows)
      proof = { "sha256" => Digest::SHA256.hexdigest(review_text), "review" => review_text }
      @evidence["source_revisions"] = Array(previous["source_revisions"]) + [proof]
      @changes = [{ "source_revision_sha256" => proof.fetch("sha256") }] + records
    end

    private

    # Reverse each reviewed contiguous byte permutation. Require the same
    # page markers and nonoverlapping regions; return original UTF-8 bytes
    # and the bounds of each region keyed by its physical page.
    def original_bytes(text, pages)
      original = text.b.dup
      regions = {}
      pages.each do |page|
        pieces = page.fetch("permutation")
        unless pieces.is_a?(Array) && pieces.size >= 2 &&
               pieces.all? { |span| span.is_a?(Array) && span.size == 2 && span.all?(Integer) &&
                                    0 <= span[0] && span[0] < span[1] && span[1] <= text.bytesize }
          raise Error, "Invalid source permutation"
        end
        sorted = pieces.sort
        start = sorted.first.first
        finish = sorted.last.last
        pdf = page.fetch("pdf")
        unless pdf.is_a?(Integer) && pdf.positive? && !regions.key?(pdf) &&
               sorted.each_cons(2).all? { |left, right| left.last == right.first } &&
               regions.values.none? { |left, right| start < right && left < finish }
          raise Error, "Overlapping or incomplete source permutation"
        end
        # Only reorder content within the identified physical page.
        marker = "<!-- PDF Page #{pdf} -->"
        printed = "<!-- Printed Page #{page.fetch('printed')} -->"
        offset = text.byteindex(marker)
        label = offset && text.byteindex(printed, offset)
        following = offset && text.byteindex("<!-- PDF Page ", offset + marker.bytesize)
        unless label && label + printed.bytesize <= start && finish <= (following || text.bytesize) &&
               (!following || label < following)
          raise Error, "Permutation crosses a page boundary"
        end
        cursor = start
        pieces.each do |lo, hi|
          length = hi - lo
          original[lo...hi] = text.byteslice(cursor, length).b
          cursor += length
        end
        regions[pdf] = [start, finish]
      end
      original.force_encoding(Encoding::UTF_8)
      unless regions.any? && original.valid_encoding? && markers(original) == markers(text)
        raise Error, "Page markers or UTF-8 changed"
      end
      [original, regions]
    end

    # Return physical and printed marker byte offsets and text for comparison.
    def markers(text)
      cursor = 0
      text.lines.filter_map do |line|
        offset = cursor
        cursor += line.bytesize
        [offset, line] if line.match?(/<!--\s*(?:PDF|Printed)\s+Page\b/i)
      end
    end

    # Change only explicitly reviewed ranges and hashes. Require every
    # affected profile to be reviewed; preserve shared-rule bytes and original title lines (including CR/role).
    def revise(entry, record, regions, old_text, new_text)
      ranges = entry.fetch("ranges")
      affected = ranges.any? do |lo, hi|
        regions.values.any? { |left, right| lo < right && left < hi }
      end
      unless affected == !record.nil?
        raise Error, "Missing or unexpected affected profile review"
      end
      entry.fetch("shared").each do |lo, hi|
        raise Error, "Shared rules changed" unless old_text.byteslice(lo...hi) == new_text.byteslice(lo...hi)
      end
      return unless record

      unless !entry["excluded"] && entry.values_at("name", "pdf", "ranges", "profile_sha256") ==
             record.values_at("name", "pdf", "old_ranges", "old_profile_sha256")
        raise Error, "Stale reviewed profile"
      end
      left, right = regions.fetch(entry.fetch("pdf"))
      revised = record.fetch("new_ranges")
      unless revised.is_a?(Array) && revised.any? &&
             (ranges + revised).all? { |span| span.is_a?(Array) && span.size == 2 && span.all?(Integer) &&
                                             left <= span[0] && span[0] < span[1] && span[1] <= right } &&
             new_text.byteslice(revised.first[0]...revised.first[1]).lines.first ==
               old_text.byteslice(ranges.first[0]...ranges.first[1]).lines.first
        raise Error, "Revised profile leaves its reviewed region or changes title"
      end
      entry["ranges"], entry["profile_sha256"] = record.values_at("new_ranges", "new_profile_sha256")
    end
  end
end
