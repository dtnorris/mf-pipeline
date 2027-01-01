# frozen_string_literal: true

require "digest"
require "json"
require_relative "error"

module NMC
  # Bind enrichment to already accepted profile slices. This class performs
  # no discovery, reconciliation, shared-rule resolution or workbook writes.
  class AcceptedProfiles
    attr_reader :entries

    # Receive a verified Source, its accepted identity evidence, and the
    # current workbook's identity rows. Return validated entries in workbook
    # order; raise Error if source, mapping, ranges or hashes disagree.
    def initialize(source, accepted, rows)
      # Match the Stage 1 binding rule: unrelated registry changes and
      # resolver diagnostics do not change the confirmed edition.
      ignored = %w[registry strategy warnings]
      unless accepted.fetch("source").except(*ignored) == source.binding.except(*ignored) &&
             accepted.fetch("issues").empty?
        raise Error, "Accepted source binding or Stage 1 evidence changed"
      end
      text = source.text
      unless text.encoding == Encoding::UTF_8 && text.valid_encoding? &&
             Digest::SHA256.hexdigest(text) == source.binding.fetch("markdown")
        raise Error, "Accepted source bytes disagree"
      end

      active = accepted.fetch("body").reject { |entry| entry["excluded"] }
      identities = active.map { |entry| [entry.fetch("id"), entry.fetch("name"), entry.fetch("page"), source.book] }
      workbook = rows.select { |row| row[3] == source.book }
      unless identities.any? && identities.all? { |row| row.all?(String) } &&
             identities.sort == workbook.sort &&
             identities.map(&:first).uniq.size == identities.size
        raise Error, "Accepted profile identities disagree with workbook"
      end
      # Validate each entry before comparing ranges across different entries.
      by_id = active.to_h do |entry|
        pieces = verified_slices(text, entry)
        [entry.fetch("id"), { "identity" => entry, "spans" => pieces }]
      end
      spans = active.flat_map { |entry| entry.fetch("ranges") }
      unless spans.sort.each_cons(2).all? { |left, right| left[1] <= right[0] }
        raise Error, "Overlapping accepted profiles"
      end
      @entries = workbook.map { |row| by_id.fetch(row.first) }.freeze
    end

    private

    # Read ordered, nonempty half-open UTF-8 ranges directly from the accepted
    # source. Return separate strings, retaining the original hash framing.
    # Never incorporate a linked sidebar into the primary profile hash.
    def verified_slices(text, entry)
      ranges = entry.fetch("ranges")
      raise Error, "Missing accepted ranges" unless ranges.is_a?(Array) && ranges.any?

      previous = 0
      pieces = ranges.map do |range|
        unless range.is_a?(Array) && range.size == 2 && range.all?(Integer) &&
               previous <= range[0] && range[0] < range[1] && range[1] <= text.bytesize
          raise Error, "Invalid accepted byte range"
        end
        previous = range[1]
        piece = text.byteslice(range[0]...range[1])
        raise Error, "Accepted range splits UTF-8" unless piece.valid_encoding?

        piece
      end
      unless Digest::SHA256.hexdigest(JSON.generate(pieces)) == entry["profile_sha256"]
        raise Error, "Accepted profile hash disagrees for #{entry['id']}"
      end

      pieces.freeze
    end
  end
end
