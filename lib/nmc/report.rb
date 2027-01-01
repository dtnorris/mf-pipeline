# frozen_string_literal: true

require_relative "field_preview"

module NMC
  # Produce a private review showing source locators and the exact row delta.
  module Report
    module_function

    # Render all extracted profiles, index dispositions, exceptions and edits
    # for a specific run revision. Missing evidence keys raise KeyError.
    def render(run, proposal, delta, prior)
      return enrichment(run, proposal.evidence, prior) if run["operation"] == "enrichment"

      evidence = proposal.evidence
      phase = run["operation"] == "source_revision" ? "Stage 1 source revision" : "Stage 1"
      lines = ["# #{run['candidate']} · #{run['book']} · #{phase}",
               "", "Run #{run['run']} against #{run['base'].fetch('version', 'template')}",
               "Earlier candidates: #{run['history'].join(', ')}",
               "Source SHA-256: #{evidence['source']['markdown']}",
               "Warnings: #{evidence['source']['warnings'].join(', ')}",
               "", "## Catalog changes", "",
               "Additions: #{delta.size}. No existing cells change. No removals.",
               "New A–D rows (ID, name, printed page, source book)", ""]
      delta.each { |row| lines << "- #{row.join(' · ')}" }
      lines.concat(["", "## Changes since previous proposal", ""])
      if prior
        lines << "Previous coverage: #{JSON.generate(prior.fetch('coverage'))}"
        previous = prior.fetch("body").to_h { |item| [item["ref"], item] }
        evidence["body"].each do |entry|
          old = previous.fetch(entry["ref"])
          next if old == entry
          fields = (old.keys | entry.keys).select { |key| old[key] != entry[key] }
          lines << "- #{entry['ref']} #{old.slice(*fields).to_json} → #{entry.slice(*fields).to_json}"
        end
      end
      proposal.changes.each { |item| lines << "- #{JSON.generate(item)}" }
      lines.concat(["", "## Coverage", "", JSON.generate(evidence["coverage"]),
                    "", "## Blocking exceptions", ""])
      proposal.issues.each do |issue|
        actions = issue["allowed"].join(", ")
        actions = "repair inputs and rerun identify" if actions.empty?
        lines << "- #{issue['exception']} · #{Array(issue['target']).join(', ')} · #{issue['problem']} Allowed: #{actions}."
      end
      lines.concat(["", "## Body evidence", "",
                    "Ranges count UTF-8 bytes from zero, excluding the end offset.", ""])
      evidence["body"].each do |item|
        state = item["excluded"] ? "excluded" : item.fetch("id", "staged")
        lines << "- #{item['ref']} #{state} · #{item['name']} · printed #{item['page'] || '?'}" \
                 " · PDF #{item['pdf']} · #{item['ranges']} · shared #{item['shared']}" \
                 " · #{item['matches'].map { |ref| ref['ref'] }.join(', ')} #{item['warning']}"
      end
      lines.concat(["", "## Index evidence", ""])
      evidence["indexes"].each do |item|
        state = item["excluded"] ? "excluded" : item.fetch("match") || "unmatched"
        lines << "- #{item['ref']} #{item['indexed']} · index p. #{item['index_page']} " \
                 "#{item['column']} #{item['row']} · #{item['name']} #{item['page']} → #{state}"
      end
      lines.concat(["", "## Editorial history", ""])
      evidence["decisions"].flatten.each { |item| lines << "- #{JSON.generate(item)}" }
      lines.map(&:rstrip).join("\n") + "\n"
    end
    # Render one row of typed candidate values per accepted identity and
    # grouped outcomes. The companion JSON retains all source/null evidence.
    def enrichment(run, evidence, prior)
      preview = evidence.fetch("field_preview")
      columns = FieldPreview::COLUMNS
      previous = Array(prior&.dig("field_preview", "rows")).to_h { |row| [row.fetch("id"), row.fetch("fields")] }
      lines = ["# #{run['candidate']} · #{run['book']} · Stage 2 enrichment", "",
               "Run #{run['run']} against #{run['base'].fetch('version')}",
               "Accepted identity evidence SHA-256: #{evidence.fetch('identity_sha256')}",
               "Source SHA-256: #{run.fetch('source').fetch('markdown')}",
               "Positions: #{preview.fetch('positions')}; AG intentionally deferred.",
               "No identity or out-of-scope cells change.", "",
               "## Field coverage", "", JSON.generate(preview.fetch("summary")),
               "", "## Candidate values", "", "Null denotes a qualified blank, not zero.",
               "Full status, reason and source evidence: evidence.json.", ""]
      preview.fetch("rows").each do |row|
        values = row.fetch("fields").transform_values { |field| field.fetch("value") }
        old = previous[row.fetch("id")]
        changed = columns.select { |column| !old || old.fetch(column) != row.fetch("fields").fetch(column) }
        lines << "- #{row['id']} · #{row['name']} · revised outcomes: #{changed.join(', ')} · #{JSON.generate(values.slice(*columns))}"
      end
      lines.join("\n") + "\n"
    end
  end
end
