# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "tempfile"
require_relative "enrichment"

module NMC
  # Publish a complete small state file with one same-directory rename.
  module Files
    module_function

    # Return parsed JSON or propagate a missing/corrupt artifact error.
    def read(path)
      JSON.parse(File.binread(path))
    end

    # Replace path only after the full payload has been flushed. Exceptions
    # leave the previous file in place and remove the temporary file.
    def save(path, value)
      Tempfile.create(".nmc", File.dirname(path)) do |file|
        file.write(value.is_a?(String) ? value : JSON.pretty_generate(value) + "\n")
        file.flush
        file.fsync
        file.close
        File.rename(file.path, path)
      end
    end

    # Compare a file with its bound SHA-256 and refuse missing or changed bytes.
    def verify(path, digest)
      raise Error, "Modified or missing #{File.basename(path)}" unless File.file?(path) && Input.hash_file(path) == digest
    end
  end

  # CURRENT is the only acceptance point. All generations are immutable.
  class Catalog
    attr_reader :books, :workbook, :base, :accepted, :path, :version, :enrichments

    # Open and cross-check the selected generation or the blank design input.
    # Never treat a broken accepted catalog as a fresh empty one.
    def initialize(config)
      @root = config.catalog
      @head = File.join(@root, "CURRENT")
      @accepted = {}
      @books = {}
      @enrichments = {}
      @version = "template"
      @path = config.template
      @base = { "template" => Input.hash_file(@path) }
      if File.exist?(@head)
        selected = Files.read(@head)
        if selected.key?("template")
          raise Error, "Original baseline changed" unless selected == @base
        else
          @base = selected
          load_version
        end
      elsif Dir.glob(File.join(@root, "C-*/acceptance.json")).any?
        raise Error, "Missing CURRENT. Check the catalog before starting over."
      end
      @workbook = Workbook.new(@path)
      expected = books.flat_map do |book, evidence|
        evidence.fetch("body").filter_map do |entry|
          [entry["id"], entry["name"], entry["page"], book] if entry["id"]
        end
      end
      raise Error, "Workbook and identity mapping disagree" unless expected.sort == workbook.rows.sort
      enrichments.each do |book, evidence|
        workbook.verify_fields(Enrichment.values(evidence, books.fetch(book), workbook.rows, book))
      end
    end

    # Describe the accepted state independently of all pending work.
    def summary
      states = books.keys.to_h do |book|
        [book, enrichments.key?(book) ? "Identity and enrichment accepted, assessment waiting" :
               "Identity accepted, enrichment and assessment waiting"]
      end
      { "version" => version, "workbook" => path, "entries" => workbook.rows.size, "books" => states }
    end

    # Copy only verified candidate bytes into a new private generation.
    # Exceptions before the pointer rename leave the old set fully readable.
    def adopt(run, proposal, candidate_dir, hashes)
      candidate = run.fetch("candidate")
      book = run.fetch("book")
      stage2 = run["operation"] == "enrichment"
      if !stage2 && enrichments.key?(book)
        raise Error, "Accepted enrichment would be invalidated; source correction requires renewed Stage 2 review"
      end
      fields = stage2 ? Enrichment.values(proposal.evidence, books.fetch(book), workbook.rows, book) : {}
      next_enrichments = stage2 ? enrichments.merge(book => proposal.evidence) : enrichments
      Dir.mktmpdir(".prepare-", @root) do |temp|
        dir = File.join(temp, candidate)
        Dir.mkdir(dir)
        target = File.join(dir, "catalog.xlsx")
        FileUtils.copy_file(File.join(candidate_dir, "candidate.xlsx"), target)
        Files.verify(target, hashes.fetch("candidate.xlsx"))
        workbook.verify(target, proposal.rows, fields: fields)
        mapping = File.join(dir, "identities.json")
        if stage2
          FileUtils.copy_file(File.join(File.dirname(path), "identities.json"), mapping)
          Files.verify(mapping, Input.hash_file(File.join(File.dirname(path), "identities.json")))
        else
          Files.save(mapping, books.merge(book => proposal.evidence))
        end
        record = run.slice("run", "candidate", "book", "base", "operation").merge(
          "stage" => stage2 ? 2 : 1, "previous" => version, "reviewed" => hashes,
          "catalog.xlsx" => Input.hash_file(target), "identities.json" => Input.hash_file(mapping),
          "accepted_runs" => accepted.merge(run["run"] => candidate)
        )
        unless next_enrichments.empty?
          fields_path = File.join(dir, "field-evidence.json")
          Files.save(fields_path, next_enrichments)
          record["field-evidence.json"] = Input.hash_file(fields_path)
        end
        receipt = File.join(dir, "acceptance.json")
        Files.save(receipt, record)
        pointer = { "version" => candidate, "receipt" => Input.hash_file(receipt) }
        # The first acceptance can also be interrupted after directory
        # publication. Keep an explicit, verified pointer to the blank base.
        Files.save(@head, base) unless File.exist?(@head)
        raise Error, "Catalog advanced during acceptance" unless Files.read(@head) == base
        final = File.join(@root, candidate)
        if File.exist?(final)
          # A previous attempt may have stopped immediately before CURRENT.
          Dir.children(dir).sort.each do |name|
            Files.verify(File.join(final, name), Input.hash_file(File.join(dir, name)))
          end
        else
          File.rename(dir, final)
        end
        Files.save(@head, pointer)
      end
    end

    private

    # Verify the receipt and both artifacts of the selected immutable version.
    def load_version
      @version = base.fetch("version")
      raise Error, "Invalid catalog version" unless version.match?(/\AC-\d{4,}\z/)
      dir = File.join(@root, version)
      receipt = File.join(dir, "acceptance.json")
      Files.verify(receipt, base.fetch("receipt"))
      record = Files.read(receipt)
      raise Error, "Mismatched acceptance record" unless record.fetch("candidate") == version
      @accepted = record.fetch("accepted_runs")
      @path = File.join(dir, "catalog.xlsx")
      mapping = File.join(dir, "identities.json")
      Files.verify(path, record.fetch("catalog.xlsx"))
      Files.verify(mapping, record.fetch("identities.json"))
      @books = Files.read(mapping)
      fields_path = File.join(dir, "field-evidence.json")
      if record.key?("field-evidence.json")
        Files.verify(fields_path, record.fetch("field-evidence.json"))
        @enrichments = Files.read(fields_path)
        raise Error, "Invalid enrichment mapping" unless @enrichments.is_a?(Hash) && @enrichments.any?
      elsif record["stage"] == 2 || File.exist?(fields_path)
        raise Error, "Missing field evidence binding"
      end
    end
  end
end
