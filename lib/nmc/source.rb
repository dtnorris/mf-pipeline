# frozen_string_literal: true

require_relative "extractor"

module NMC
  # Bind an exact exported Book Library row to the reader and private indexes.
  class Source
    Request = Data.define(:source_book, :start_page, :end_page)
    # PDF page labels can be cover numbers or viewer labels. Only an
    # explicit printed marker can supply a non-numeric page.
    PRINTED_LABEL = /^\s*(?:>\s*)*<!--\s*Printed\s+Page\s+([[:alnum:]-]+)\s*-->\s*$/i
    UNRESOLVED_LABELS = %w[unknown none tbd unpaginated missing unresolved].freeze

    attr_reader :binding, :pages, :indexes, :text, :book

    # Resolve one edition, including any filename discovery. Raise Error on
    # ambiguity, unverified pins, malformed indexes or missing page evidence.
    # Accepted-range consumers need verified bytes and binding, not discovery.
    def initialize(config, book, accepted_ranges: false)
      @book = book
      library = Input.read(config.path("library"))
      raise Error, "Expected a list of Book Library rows" unless library.is_a?(Array)
      matching = library.select { |item| Input.field(item, "Name") == book }
      raise Error, "Expected exactly one Book Library edition for #{book}" unless matching.one?

      @row = matching.first
      %w[Name edition file].each { |key| Input.field(@row, key) }
      @binding = { "library" => @row, "reader" => AFSourceMD::API_VERSION }
      root = File.realpath(config.path("source_root"))
      registry = config.path("registry")
      @binding["registry"] = Input.hash_file(registry)
      source = AFSourceMD::SourceResolver.new(source_root: root, registry_path: registry)
                                         .resolve(Request.new(book, nil, nil))
      raise Error, "Split publications require a single verified source" if source.strategy == "explicit_segment_mapping"
      unless File.realpath(source.path) == rooted(root, "file")
        raise Error, "Resolver and confirmed Book Library file disagree"
      end
      @binding.merge!("strategy" => source.strategy, "warnings" => source.warnings,
                      "marker_offset" => source.page_marker_offset)
      document = AFSourceMD::SourceDocument.new(source.path)
      @text = document.byteslice(0..)
      raise Error, "Invalid UTF-8 source" unless @text.valid_encoding?
      @binding["markdown"] = Digest::SHA256.hexdigest(@text)
      unless @binding["markdown"] == @row["sha256"]
        raise Error, "Confirm the Markdown edition and SHA-256 in the private Book Library export"
      end
      if @row.key?("pdf") || @row.key?("pdf_sha256")
        @binding["pdf"] = Input.hash_file(rooted(config.path("pdf_root"), "pdf"))
        raise Error, "PDF revision differs from the confirmed edition" unless @binding["pdf"] == @row["pdf_sha256"]
      end
      @pages = split_pages(source.page_marker_offset) unless accepted_ranges
      @indexes = read_indexes(File.dirname(config.path("library")))
    end

    private

    # Return a resolved input inside its configured root or refuse path escape.
    def rooted(root, key)
      path = File.realpath(Input.field(@row, key), root)
      raise Error, "Invalid #{key} path" unless path.start_with?(File.realpath(root) + "/")
      path
    end

    # Use the reader's marker grammar on its original bytes. Each PDF marker
    # resets the printed label, even when that leaf has no printed number.
    # Return page slices or raise Error on missing/ambiguous physical order.
    def split_pages(offset)
      pages = []
      cursor = 0
      labels = {}
      @text.each_line do |line|
        if (marker = AFSourceMD::SourceDocument::FALLBACK_PAGE_MARKER.match(line))
          raise Error, "Use explicit physical PDF Page markers" unless line.match?(/PDF\s+Page/i)
          pdf = marker[1].to_i
          if pdf < 1 || (!pages.empty? && pdf != pages.last["pdf"] + 1)
            raise Error, "Missing or unordered PDF page markers"
          end
          pages << { "pdf" => pdf, "page" => nil, "offset" => cursor, "pdf_marker" => line.strip }
        elsif (marker = AFSourceMD::SourceDocument::PRINTED_PAGE_MARKER.match(line) || PRINTED_LABEL.match(line))
          page = pages.last
          raise Error, "Printed marker has no unique PDF page" unless page && !page["page"]
          if !offset.zero? && !marker[1].match?(/\A\d+\z/)
            raise Error, "Cannot offset a non-numeric printed label"
          end
          label = offset.zero? ? marker[1] : (marker[1].to_i - offset).to_s
          if labels[label] || !label.match?(/\A[[:alnum:]]/) || UNRESOLVED_LABELS.include?(label.downcase)
            raise Error, "Ambiguous printed marker #{label}"
          end
          labels[label] = true
          page.merge!("page" => label, "printed_marker" => line.strip, "printed_offset" => cursor)
        end
        cursor += line.bytesize
      end
      raise Error, "Physical PDF markers required" if pages.empty?
      # Allow front matter, but never discard a recognizable unindexed block.
      if pages.first["offset"].positive?
        prefix = { "pdf" => nil, "page" => nil, "offset" => 0, "text" => @text.byteslice(0...pages.first["offset"]) }
        if Extractor.new([prefix], []).entries.any?
          raise Error, "Possible profile before the first PDF marker. Repair pagination and restart identify."
        end
      end
      if (declared = @text[/\A---\r?\n.*?^page_count: (\d+)\s*$/m, 1])
        raise Error, "Source page count disagrees with markers" unless declared.to_i == pages.size
      end
      pages.each_with_index do |page, index|
        finish = pages[index + 1]&.fetch("offset") || cursor
        page["text"] = @text.byteslice(page["offset"]...finish)
      end
    end

    # Load the independently transcribed index inventory. Check declared
    # per-list totals to prevent a missing or truncated list from disappearing.
    def read_indexes(root)
      counts = @row.fetch("indexes")
      raise Error, "Declare the available indexes" unless counts.is_a?(Hash)
      if counts.empty?
        Input.field(@row, "no_index_reason")
        raise Error, "Unexpected index file" if @row.key?("index")
        return []
      end
      bytes = File.binread(rooted(root, "index"))
      @binding["index"] = Digest::SHA256.hexdigest(bytes)
      rows = JSON.parse(bytes)
      raise Error, "Index must be a JSON array" unless rows.is_a?(Array)
      rows.each do |item|
        %w[name indexed].each { |key| Input.field(item, key) }
        raise Error, "Provide index source locations" if item["index_page"].to_s.strip.empty?
        raise Error, "Indexed printed pages must be text" if item.key?("page") && !item["page"].is_a?(String)
      end
      raise Error, "Index lists or totals disagree with the library" unless rows.map { |row| row["indexed"] }.tally == counts
      rows
    end
  end
end
