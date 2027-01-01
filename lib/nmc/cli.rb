# frozen_string_literal: true

require_relative "error"
require_relative "input"
require_relative "source"
require_relative "extractor"
require_relative "workbook"
require_relative "proposal"
require_relative "report"
require_relative "catalog"
require_relative "workflow"

module NMC
  # Noninteractive command dispatch and process exit status.
  module CLI
    module_function

    USAGE = "bin/nmc status | identify BOOK [--resume] [--dry-run] | " \
            "review R-0001 [--apply-decisions] | accept C-0001 | revise-source BOOK REVIEW_JSON | enrich BOOK [--action-review REVIEW_JSON] | enrich BOOK --dry-run [--field-preview [--action-review REVIEW_JSON]] [--json] [--verbose]"
    CODES = { "OK" => 0, "ACCEPTED" => 0, "NO CHANGES" => 0, "DRY RUN" => 0,
              "REVIEW REQUIRED" => 2, "INCOMPLETE" => 3, "BLOCKED" => 4, "STALE" => 4, "FAILED" => 1 }.freeze

    # Return an exit code and emit exactly one result, including on failure.
    def run(argv)
      args = argv.dup
      json = args.delete("--json")
      verbose = args.delete("--verbose")
      return show({ "state" => "OK", "usage" => USAGE }, json) if args == ["--help"]

      config = Config.new(ENV.fetch("NMC_CONFIG") { raise Error, "Set NMC_CONFIG to a private YAML file" })
      write = %w[accept revise-source].include?(args.first) || (%w[identify enrich].include?(args.first) && !args.include?("--dry-run")) ||
              args.include?("--apply-decisions")
      outcome = if write
                  File.umask(0o077)
                  File.open(File.join(config.catalog, ".nmc.lock"), "a") do |file|
                    raise Error, "Catalog busy. Retry." unless file.flock(File::LOCK_EX | File::LOCK_NB)
                    dispatch(config, args)
                  end
                else
                  dispatch(config, args)
                end
      outcome["work"] = config.work if verbose
      show(outcome, json)
    rescue Error, KeyError, JSON::ParserError => error
      show({ "state" => "BLOCKED", "error" => error.message }, json)
    rescue StandardError, LoadError => error
      state = defined?(AFSourceMD::Error) && error.is_a?(AFSourceMD::Error) ? "BLOCKED" : "FAILED"
      show({ "state" => state, "error" => error.message }, json)
    end

    # Match only complete supported commands. No implicit candidate selection.
    def dispatch(config, args)
      workflow = Workflow.new(config)
      case args
      in ["status"]
        workflow.status
      in ["review", /\AR-\d{4,}\z/ => id]
        workflow.review(id)
      in ["review", /\AR-\d{4,}\z/ => id, "--apply-decisions"]
        reader
        workflow.review(id, apply: true)
      in ["accept", /\AC-\d{4,}\z/ => id]
        reader
        workflow.accept(id)
      in ["revise-source", String => book, String => review]
        reader
        workflow.revise_source(book, review)
      in ["enrich", String => book]
        reader
        workflow.enrich(book)
      in ["enrich", String => book, "--action-review", String => review]
        reader
        workflow.enrich(book, action_review: File.read(review, encoding: "UTF-8"))
      in ["enrich", String => book, "--dry-run"]
        reader
        workflow.enrichment_preflight(book)
      in ["enrich", String => book, "--dry-run", "--field-preview"]
        reader
        workflow.enrichment_preflight(book, fields: true)
      in ["enrich", String => book, "--dry-run", "--field-preview", "--action-review", String => review]
        reader
        workflow.enrichment_preflight(book, fields: true, action_review: File.read(review, encoding: "UTF-8"))
      in ["identify", String => book, *flags] if (flags - %w[--resume --dry-run]).empty? && flags.uniq == flags
        reader
        workflow.identify(book, resume: flags.include?("--resume"), dry: flags.include?("--dry-run"))
      else
        raise Error, USAGE
      end
    end

    # Load only the selected public source code. Never register an edition.
    def reader
      root = ENV["AF_SOURCE_MD_ROOT"]
      raise Error, "Set AF_SOURCE_MD_ROOT to the public reader checkout" unless root && Pathname.new(root).absolute?
      require File.join(root, "lib", "af_source_md")
      raise Error, "Expected af-source-md/v0.1" unless AFSourceMD::API_VERSION == "af-source-md/v0.1"
    end

    # Print accepted state separately from pending work. Automated callers
    # get one JSON object with the same facts and no diagnostic preamble.
    def show(outcome, json)
      if json
        puts JSON.generate(outcome)
      else
        puts outcome["state"]
        if (catalog = outcome["accepted"])
          puts "Accepted    #{catalog['version']} · #{catalog['entries']} entries"
          puts "Workbook    #{catalog['workbook']}"
          catalog["books"].each { |title, stage| puts "  #{title} · #{stage}" }
        end
        outcome.except("accepted", "pending", "issues", "state", "next").each do |key, value|
          next if value == []
          puts "#{key.capitalize.ljust(12)} #{value.is_a?(String) ? value : JSON.generate(value)}"
        end
        Array(outcome["pending"]).each do |run|
          puts "#{run['run']} #{run['candidate']} · #{run['book']} · #{run['state']}"
          puts "  #{run['next']}"
        end
        Array(outcome["issues"]).each do |item|
          puts "#{item['exception']} #{Array(item['target']).join(', ')} · #{item['problem']}"
          item["evidence"].each do |entry|
            location = entry["pdf"] ? "PDF #{entry['pdf']}, printed #{entry['page'] || '?'}" : "index #{entry['index_page']}"
            puts "  #{entry['name']} · #{location}"
          end
          puts "  #{item['allowed'].join(', ')}" if item["allowed"].any?
        end
        puts "Next        #{outcome['next']}" if outcome["next"]
      end
      CODES.fetch(outcome["state"])
    end
  end
end
