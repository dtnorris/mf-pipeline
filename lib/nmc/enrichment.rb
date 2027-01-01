# frozen_string_literal: true

require "digest"
require "json"
require_relative "accepted_profiles"
require_relative "field_preview"

module NMC
  # A deterministic proposal anchored to accepted identities, never discovery.
  class Enrichment
    SCHEMA = "nmc-enrichment/v1"
    attr_reader :evidence, :rows, :issues

    # Recompute all fields from accepted source ranges. Unknown outcomes
    # block staging; a previously accepted review can be replayed verbatim.
    def initialize(catalog, source, action_review: nil)
      accepted = catalog.books.fetch(source.book) { raise Error, "Stage 1 is not accepted for #{source.book}" }
      @rows = catalog.workbook.rows
      profiles = AcceptedProfiles.new(source, accepted, rows)
      preview = FieldPreview.for_book(profiles.entries, source.binding.fetch("library"), action_review: action_review)
      @evidence = { "schema" => SCHEMA, "identity_sha256" => self.class.identity_hash(accepted),
                    "field_preview" => preview }
      @issues = preview.fetch("unknown_groups")
    end

    # Bind an entire accepted book record, including ranges, source and
    # decisions. JSON serialization uses the immutable mapping's key order.
    def self.identity_hash(accepted)
      Digest::SHA256.hexdigest(JSON.generate(accepted))
    end

    # Validate a complete evidence package against its accepted identity set
    # and return the typed cell values by ID. Raise Error on missing, unknown,
    # invalid or deliberately deferred outcomes presented as values.
    def self.values(evidence, accepted, rows, book)
      unless evidence.fetch("schema") == SCHEMA && evidence.fetch("identity_sha256") == identity_hash(accepted)
        raise Error, "Enrichment is not bound to accepted identities for #{book}"
      end
      preview = evidence.fetch("field_preview")
      expected = rows.select { |row| row[3] == book }.map(&:first)
      fields = preview.fetch("rows")
      unless preview.values_at("schema", "definition", "positions", "unknown_groups") ==
             ["nmc-field-preview/v1", "NMCMCD/v1.1.0", expected.size * FieldPreview::COLUMNS.size, []] &&
             fields.map { |row| row.fetch("id") } == expected
        raise Error, "Incomplete or unresolved enrichment for #{book}"
      end
      body = accepted.fetch("body").reject { |entry| entry["excluded"] }.to_h { |entry| [entry.fetch("id"), entry] }
      if (review = preview["action_timing_review"])
        raise Error, "Changed action timing evidence" unless Digest::SHA256.hexdigest(review.fetch("review")) == review.fetch("sha256")
      end
      result = fields.to_h do |row|
        entry = body.fetch(row.fetch("id"))
        unless row.values_at("name", "ranges", "profile_sha256", "shared") ==
               [*entry.values_at("name", "ranges", "profile_sha256"), entry.fetch("shared", [])]
          raise Error, "Enrichment profile binding changed for #{row['id']}"
        end
        outcomes = row.fetch("fields")
        raise Error, "Incorrect Stage 2 columns" unless outcomes.keys.sort == FieldPreview::COLUMNS.sort
        [row.fetch("id"), outcomes.to_h { |column, field| [column, outcome_value(column, field)] }]
      end
      summary = FieldPreview::COLUMNS.to_h do |column|
        [column, fields.map { |row| row.fetch("fields").fetch(column).fetch("status") }.tally]
      end
      raise Error, "Enrichment summary disagrees" unless summary == preview.fetch("summary")
      result
    end

    # Convert a qualified outcome to a typed workbook value. No unsupported
    # status or unexplained null may pass the acceptance boundary.
    def self.outcome_value(column, field)
      value = field.fetch("value")
      status = field.fetch("status")
      reason = field.fetch("reason")
      raise Error, "Missing field reason at #{column}" unless reason.is_a?(String) && !reason.empty?
      allowed = case status
                when "deferred" then column == "AG" && value.nil?
                when "formula" then %w[I J L AT AU AV AW AX].include?(column) && value.nil? && field.fetch("source")
                when "not_applicable" then column != "AG" && value == "N/A"
                when "published", "derived", "absence", "library"
                  column != "AG" && !value.nil? && value != "N/A"
                else false
                end
      raise Error, "Unqualified outcome at #{column}" unless allowed
      value
    end
  end
end
