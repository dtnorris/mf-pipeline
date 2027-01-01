# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "tempfile"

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
    attr_reader :books, :workbook, :base, :accepted, :path, :version

    # Open and cross-check the selected generation or the blank design input.
    # Never treat a broken accepted catalog as a fresh empty one.
    def initialize(config)
      @root = config.catalog
      @head = File.join(@root, "CURRENT")
      @accepted = {}
      @books = {}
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
    end

    # Describe the accepted state independently of all pending work.
    def summary
      { "version" => version, "workbook" => path, "entries" => workbook.rows.size,
        "books" => books.keys.to_h { |book| [book, "Identity accepted, enrichment and assessment waiting"] } }
    end

    # Copy only verified candidate bytes into a new private generation.
    # Exceptions before the pointer rename leave the old set fully readable.
    def adopt(run, proposal, candidate_dir, hashes)
      candidate = run.fetch("candidate")
      Dir.mktmpdir(".prepare-", @root) do |temp|
        dir = File.join(temp, candidate)
        Dir.mkdir(dir)
        target = File.join(dir, "catalog.xlsx")
        FileUtils.copy_file(File.join(candidate_dir, "candidate.xlsx"), target)
        Files.verify(target, hashes.fetch("candidate.xlsx"))
        workbook.verify(target, proposal.rows)
        mapping = File.join(dir, "identities.json")
        Files.save(mapping, books.merge(run.fetch("book") => proposal.evidence))
        record = run.slice("run", "candidate", "book", "base", "operation").merge(
          "stage" => 1, "previous" => version, "reviewed" => hashes,
          "catalog.xlsx" => Input.hash_file(target), "identities.json" => Input.hash_file(mapping),
          "accepted_runs" => accepted.merge(run["run"] => candidate)
        )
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
          %w[catalog.xlsx identities.json acceptance.json].each do |name|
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
    end
  end
end
