# frozen_string_literal: true

require "shellwords"
require_relative "accepted_profiles"
require_relative "field_preview"
require_relative "source_revision"
require_relative "enrichment"

module NMC
  # One locked writer stages independent proposals. The immutable catalog
  # supplies the ID history even after private working files are cleared.
  class Workflow
    # Bind the private roots and reload the actual accepted generation.
    def initialize(config)
      @config = config
      @catalog = Catalog.new(config)
      @runs = File.join(config.work, "runs")
    end

    # List pending reviews and recovery commands without touching the disk.
    def status
      pending = runs.filter_map do |run|
        next if @catalog.accepted.key?(run["run"])
        details = describe(run)
        details["next"] = "bin/nmc review #{run['run']}" if details["state"] == "BLOCKED" || details["state"] == "REVIEW REQUIRED"
        details
      end
      result("OK", "stage" => @catalog.enrichments.empty? ? 1 : 2, "pending" => pending)
    end

    # Resolve the title and freeze inputs before extraction. Resume only one
    # compatible incomplete run. Dry runs leave both counters untouched.
    def identify(book, resume: false, dry: false)
      source = Source.new(@config, book)
      previous = @catalog.books[book]
      if previous && previous.dig("source", "library", "edition") != source.binding.dig("library", "edition")
        raise Error, "Edition changed. Use a distinct Book Library name for a reprint."
      end
      inputs = { "book" => book, "base" => @catalog.base, "source" => source.binding }
      if resume
        compatible = runs.select { |item| !item["candidate"] && !item["operation"] && item.slice(*inputs.keys) == inputs }
        raise Error, "No compatible interrupted run. Restart identify." if compatible.empty?
        unless compatible.one?
          raise Error, "Multiple compatible interrupted runs: #{compatible.map { |item| item['run'] }.join(', ')}"
        end
        run = compatible.first
      end
      # Unrelated registry changes do not invalidate accepted editorial work.
      ignored = %w[registry strategy warnings]
      if previous && previous["source"].except(*ignored) == source.binding.except(*ignored)
        return result("NO CHANGES", "book" => book, "next" => "bin/nmc status")
      end
      guard_identity_change(book) unless dry
      if dry
        return result("DRY RUN", "book" => book, "pages" => source.pages.size,
                      "indexes" => source.binding["library"]["indexes"], "source" => source.binding)
      end
      unless resume
        run = inputs.merge("run" => next_id("R"),
                           "history" => [])
        FileUtils.mkdir_p(directory(run))
        Files.save(directory(run, "run.json"), run)
      end
      proposal = Proposal.new(source, @catalog.workbook.rows, previous)
      publish(run, proposal)
    end

    # Stage one explicit reviewed source revision without changing the
    # accepted generation. Revalidate its proof when accepting the candidate.
    def revise_source(book, review_path)
      guard_identity_change(book)
      source = Source.new(@config, book, accepted_ranges: true)
      proposal = SourceRevision.new(@catalog, source, File.read(review_path, encoding: "UTF-8"))
      run = { "operation" => "source_revision", "book" => book, "base" => @catalog.base,
              "source" => source.binding, "review_path" => File.expand_path(review_path),
              "run" => next_id("R"), "history" => [] }
      FileUtils.mkdir_p(directory(run))
      Files.save(directory(run, "run.json"), run)
      publish(run, proposal, @catalog.books.fetch(book))
    end

    # Verify accepted input for Stage 2 without discovery, ID allocation,
    # candidate creation or workbook changes. Return an input-only dry run.
    def enrichment_preflight(book, fields: false, action_review: nil)
      accepted = @catalog.books.fetch(book) { raise Error, "Stage 1 is not accepted for #{book}" }
      source = Source.new(@config, book, accepted_ranges: true)
      profiles = AcceptedProfiles.new(source, accepted, @catalog.workbook.rows)
      details = { "stage" => 2, "book" => book, "base" => @catalog.version,
                  "verified_profiles" => profiles.entries.size, "source" => source.binding,
                  "next" => "Run bin/nmc enrich #{Shellwords.escape(book)} after qualifying the preview" }
      if fields
        details["field_preview"] = FieldPreview.for_book(profiles.entries, source.binding.fetch("library"), action_review: action_review)
      end
      result("DRY RUN", details)
    end

    # Stage a fully qualified enrichment without allocating identities.
    # Return blocked grouped outcomes before allocating any candidate if the
    # source cannot establish every active field, or NO CHANGES on replay.
    def enrich(book, action_review: nil)
      prior = @catalog.enrichments[book]
      action_review ||= prior&.dig("field_preview", "action_timing_review", "review")
      source = Source.new(@config, book, accepted_ranges: true)
      proposal = Enrichment.new(@catalog, source, action_review: action_review)
      preview = proposal.evidence.fetch("field_preview")
      details = { "stage" => 2, "book" => book, "base" => @catalog.version,
                  "positions" => preview.fetch("positions"), "summary" => preview.fetch("summary") }
      if proposal.issues.any?
        return result("BLOCKED", details.merge("unknown_groups" => proposal.issues,
                                               "next" => "Resolve active field evidence and rerun enrich"))
      end
      Enrichment.values(proposal.evidence, @catalog.books.fetch(book), proposal.rows, book)
      return result("NO CHANGES", details) if prior == proposal.evidence

      run = { "operation" => "enrichment", "book" => book, "base" => @catalog.base,
              "source" => source.binding, "run" => next_id("R"), "history" => [] }
      FileUtils.mkdir_p(directory(run))
      Files.save(directory(run, "run.json"), run)
      publish(run, proposal, prior)
    end

    # Show the immutable current review or validate and append a new revision.
    # Reject the entire decisions file if any edit is stale or conflicting.
    def review(id, apply: false)
      run = runs.find { |item| item["run"] == id }
      raise Error, "Unknown run" unless run
      return result("INCOMPLETE", describe(run)) unless run["candidate"]
      evidence = checked_evidence(run)
      unless apply
        details = describe(run)
        if run["operation"] == "enrichment"
          preview = evidence.fetch("field_preview")
          return result(details["state"], details.merge("positions" => preview.fetch("positions"), "summary" => preview.fetch("summary")))
        end
        return result(details["state"], details.merge("coverage" => evidence["coverage"], "issues" => evidence["issues"]))
      end
      raise Error, "This operation does not accept editorial decisions" if run["operation"]
      source = current_source(run)
      replay(source, evidence, run)
      file = Input.read(editor_path(run))
      unless file.is_a?(Hash) && file.keys.sort == %w[candidate decisions run] &&
             file["run"] == id && file["candidate"] == run["candidate"]
        raise Error, "Invalid or stale decision references"
      end
      batch = file.fetch("decisions")
      raise Error, "Expected a list of editorial decisions" unless batch.is_a?(Array)
      revisions = evidence.fetch("decisions") + [batch]
      proposal = Proposal.new(source, @catalog.workbook.rows, @catalog.books[run["book"]], revisions)
      publish(run, proposal, evidence)
    end

    # Recompute evidence from current inputs before comparing saved bytes and
    # adopting one explicit candidate. Raise Error on any drift or open issue.
    def accept(id)
      run = runs.find { |item| item["candidate"] == id }
      raise Error, "Unknown or superseded candidate. Review the current proposal." unless run
      evidence = checked_evidence(run)
      source = current_source(run)
      raise Error, "Unapplied decisions. Review the run." if edited?(run)
      proposal = replay(source, evidence, run)
      raise Error, "Blocked candidate. Resolve exceptions first." if proposal.issues.any?
      @catalog.adopt(run, proposal, directory(run, id), run.fetch("hashes"))
      previous = @catalog.version
      @catalog = Catalog.new(@config)
      result("ACCEPTED", "stage" => run["operation"] == "enrichment" ? 2 : 1, "previous" => previous, "candidate" => id, "run" => run["run"], "book" => run["book"],
             "next" => "bin/nmc status")
    end

    private

    # Prevent Stage 1 from silently retaining enrichment against changed
    # boundaries. The previous generation stays usable; correction requires
    # a separately reviewed invalidation/re-enrichment workflow.
    def guard_identity_change(book)
      if @catalog.enrichments.key?(book)
        raise Error, "Accepted enrichment would be invalidated; source correction requires renewed Stage 2 review"
      end
    end

    # Add accepted status without confusing it with the pending stage result.
    def result(state, fields)
      { "state" => state, "stage" => 1, "accepted" => @catalog.summary }.merge(fields)
    end

    # Return sorted run metadata. Refuse substituted or malformed run IDs.
    def runs
      Dir.glob(File.join(@runs, "R-*/run.json")).sort.map do |path|
        run = Files.read(path)
        unless run["run"] == File.basename(File.dirname(path)) && run["run"].match?(/\AR-\d{4,}\z/) &&
               (!run["candidate"] || run["candidate"].match?(/\AC-\d{4,}\z/))
          raise Error, "Invalid run metadata"
        end
        run
      end
    end

    # Build a path under a checked run, using only internal artifact names.
    def directory(run, *parts)
      File.join(@runs, run.fetch("run"), *parts)
    end

    # Reserve numbers under the writer lock. Keep the high-water marks
    # outside disposable runs so old commands cannot refer to another book.
    def next_id(prefix)
      path = File.join(@config.catalog, "sequence.json")
      numbers = File.exist?(path) ? Files.read(path) : { "R" => 0, "C" => 0 }
      historical = prefix == "R" ? @catalog.accepted.keys : @catalog.accepted.values
      last = historical.map { |id| id.split("-").last.to_i }.max.to_i
      numbers[prefix] = [numbers.fetch(prefix), last].max + 1
      Files.save(path, numbers)
      format("%s-%04d", prefix, numbers[prefix])
    end

    # Check the bound base and exact edition before reprocessing decisions.
    def current_source(run)
      raise Error, "Run already accepted" if @catalog.accepted.key?(run["run"])
      raise Error, "Stale base. Rerun the operation against the current catalog." unless run["base"] == @catalog.base
      source = Source.new(@config, run["book"], accepted_ranges: %w[source_revision enrichment].include?(run["operation"]))
      raise Error, "Source inputs changed. Rerun the operation." unless source.binding == run.fetch("source")
      source
    end

    # Replay before interpreting exception numbers or authorizing a workbook.
    # Refuse changed extraction even when the input hashes still agree.
    def replay(source, evidence, run)
      proposal = if run["operation"] == "source_revision"
                   SourceRevision.new(@catalog, source, evidence.fetch("source_revisions").last.fetch("review"))
                 elsif run["operation"] == "enrichment"
                   Enrichment.new(@catalog, source, action_review: evidence.dig("field_preview", "action_timing_review", "review"))
                 else
                   Proposal.new(source, @catalog.workbook.rows, @catalog.books[source.book], evidence.fetch("decisions"))
                 end
      raise Error, "Evidence or coverage changed" unless proposal.evidence == evidence
      proposal
    end

    # Compare the immutable review, workbook and evidence with the recorded set.
    def checked_evidence(run)
      hashes = run.fetch("hashes")
      unless hashes.keys.sort == %w[candidate.xlsx evidence.json review.md]
        raise Error, "Missing candidate bindings"
      end
      hashes.each { |name, hash| Files.verify(directory(run, run["candidate"], name), hash) }
      Files.read(directory(run, run["candidate"], "evidence.json"))
    end

    # Publish a fresh editor with each revision. A failed correction leaves
    # both the original editor and the original candidate recoverable.
    def editor_path(run)
      return directory(run, "decisions.yml") if run["history"].empty?
      directory(run, run.fetch("candidate"), "decisions.yml")
    end

    # Check the entire editable file, including unprocessed operator changes.
    def edited?(run)
      return false if run["operation"] == "enrichment"

      path = editor_path(run)
      !File.file?(path) || Input.hash_file(path) != run["editor"]
    end

    # Write a separate candidate, then advance the run without changing its
    # accepted base. Only run.json makes a proposal eligible for acceptance.
    def publish(run, proposal, prior = nil)
      candidate = next_id("C")
      run["history"] << run["candidate"] if run["candidate"]
      run["candidate"] = candidate
      run["blocked"] = proposal.issues.any?
      delta = proposal.rows.drop(@catalog.workbook.rows.length)
      run["additions"] = delta.size
      dest = directory(run, candidate)
      Dir.mkdir(dest)
      if run["operation"] == "source_revision"
        FileUtils.copy_file(@catalog.path, File.join(dest, "candidate.xlsx"))
      elsif run["operation"] == "enrichment"
        fields = Enrichment.values(proposal.evidence, @catalog.books.fetch(run.fetch("book")), proposal.rows, run.fetch("book"))
        @catalog.workbook.write(File.join(dest, "candidate.xlsx"), proposal.rows, fields: fields)
      else
        @catalog.workbook.write(File.join(dest, "candidate.xlsx"), proposal.rows)
      end
      Files.save(File.join(dest, "evidence.json"), proposal.evidence)
      Files.save(File.join(dest, "review.md"), Report.render(run, proposal, delta, prior))
      run["hashes"] = %w[candidate.xlsx evidence.json review.md].to_h do |name|
        [name, Input.hash_file(File.join(dest, name))]
      end
      unless run["operation"] == "enrichment"
        editor = YAML.dump(run.slice("run", "candidate").merge("decisions" => []))
        run["editor"] = Digest::SHA256.hexdigest(editor)
        Files.save(editor_path(run), editor)
      end
      Files.save(directory(run, "run.json"), run)
      details = describe(run)
      action = "bin/nmc review #{run['run']}"
      if run["operation"] == "enrichment"
        preview = proposal.evidence.fetch("field_preview")
        return result(details["state"], details.merge("positions" => preview.fetch("positions"), "summary" => preview.fetch("summary"), "next" => action))
      end
      result(details["state"], details.merge("coverage" => proposal.evidence["coverage"],
                                             "exceptions" => proposal.issues.size, "next" => action))
    end

    # Render the correct action for stale, interrupted, edited and ready runs.
    def describe(run)
      id = run["run"]
      candidate = run["candidate"]
      details = run.slice("operation", "book", "run", "candidate", "history", "additions")
      details["base"] = run["base"].fetch("version", "template")
      details["warnings"] = run.dig("source", "warnings")
      details["stage"] = 2 if run["operation"] == "enrichment"
      identify = if run["operation"] == "enrichment"
                   "bin/nmc enrich #{Shellwords.escape(run['book'])} (supply the same reviewed timing input, if any)"
                 elsif run["operation"] == "source_revision"
                   "bin/nmc revise-source #{Shellwords.escape(run['book'])} #{Shellwords.escape(run.fetch('review_path'))}"
                 else
                   "bin/nmc identify #{Shellwords.escape(run['book'])}"
                 end
      if candidate
        folder = "runs/#{id}/#{candidate}"
        details.merge!("report" => "#{folder}/review.md", "workbook" => "#{folder}/candidate.xlsx")
        if run["operation"] == "enrichment"
          details["evidence"] = "#{folder}/evidence.json"
        else
          details["decisions"] = editor_path(run).delete_prefix(@config.work + "/")
        end
      end
      state, action = if @catalog.accepted.key?(id)
                        ["ACCEPTED", "bin/nmc status"]
                      elsif run["base"] != @catalog.base
                        ["STALE", identify]
                      elsif !candidate
                        ["INCOMPLETE", run["operation"] ? identify : "#{identify} --resume"]
                      elsif edited?(run)
                        ["REVIEW REQUIRED", "bin/nmc review #{id} --apply-decisions"]
                      elsif run["blocked"]
                        ["BLOCKED", "Check #{details['report']} and edit #{details['decisions']}"]
                      else
                        ["REVIEW REQUIRED", "After review: bin/nmc accept #{candidate}"]
                      end
      details.merge("state" => state, "next" => action)
    end
  end
end
