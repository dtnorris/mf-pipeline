# frozen_string_literal: true

require "digest"
require "json"
require_relative "error"

module NMC
  # Validate private owner-reviewed timing for otherwise unclassified features
  # against a verified edition and accepted profile hashes.
  class ActionTimingReview
    attr_reader :evidence

    # Bind exact review bytes and reject stale, malformed or duplicate records.
    # The action parser must consume each record at an ambiguous feature.
    def initialize(profiles, library, text)
      review = JSON.parse(text)
      unless review.is_a?(Hash) &&
             review.keys.sort == %w[book edition markdown_sha256 pdf_sha256 records reviewer schema] &&
             review.values_at("schema", "book", "edition", "markdown_sha256", "pdf_sha256") ==
               ["nmc-action-timing-review/v1", *library.values_at("Name", "edition", "sha256", "pdf_sha256")] &&
             text_field?(review["reviewer"]) && review["records"].is_a?(Array) && review["records"].any?
        raise Error, "Invalid or stale action timing review"
      end
      identities = profiles.to_h do |profile|
        entry = profile.fetch("identity")
        [entry.fetch("id"), entry.fetch("profile_sha256")]
      end
      @by_id = {}
      review.fetch("records").each do |record|
        validate(record, identities)
        records = (@by_id[record.fetch("id")] ||= [])
        raise Error, "Duplicate reviewed feature timing" if records.any? { |item| item["label"] == record["label"] }

        records << record
      end
      @evidence = { "sha256" => Digest::SHA256.hexdigest(text), "review" => text }
    end

    # Return all validated timing decisions for one accepted identity.
    def for_profile(id)
      @by_id.fetch(id, [])
    end

    private

    # Require a single nonblank line, including for the reviewer and reason.
    def text_field?(value)
      value.is_a?(String) && !value.empty? && value.strip == value && !value.match?(/[[:cntrl:]]/)
    end

    # Require the exact accepted profile digest, label, category and provenance.
    def validate(record, identities)
      unless record.is_a?(Hash) && record.keys.sort == %w[basis column id label locator profile_sha256 reason] &&
             record.values.all? { |value| text_field?(value) } &&
             identities[record["id"]] == record["profile_sha256"] &&
             %w[AB AC AD AH].include?(record["column"]) &&
             %w[publisher_rule owner_interpretation].include?(record["basis"])
        raise Error, "Invalid or stale reviewed feature timing"
      end
    end
  end
end
