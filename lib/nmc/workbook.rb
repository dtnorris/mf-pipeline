# frozen_string_literal: true

require "nokogiri"
require "tempfile"
require "zip"
require_relative "error"
require_relative "field_preview"

module NMC
  # Read an NMC v0.2.1 package and append identities to a separate copy.
  # The template has thousands of styled, empty rows. A row with no values
  # is space for a future entry, even if it has cell elements.
  class Workbook
    SHEET = "xl/worksheets/sheet1.xml"
    COLUMNS = ("A".."AY").to_a.freeze
    HEADERS = [
      "NPC-ID", "Name", "Page", "Source Book", "Type", "Subtype / Tags", "CR",
      "Size", "Speed", "HP", "HD", "AC", nil, "Complexity", "Role", "Environment",
      "Theme", "Capabilities", "Category", "Creature Family", "Behavior", "Social",
      "Description", "Spellcasting", "5e Kind", nil, "Book Publisher",
      "# of Actions", "# of Bonus A's", "# of Reactions", "# of Legendary A's",
      "# of Legendary Resistances", "# of Lair A's", "# of Passives",
      "# of Resistances", "# of Immunities", "# of Vulnerabilities",
      "Damage Modifiers", "Condition Immunities", "STR", "DEX", "CON", "INT",
      "WIS", "CHA", "Walking Speed", "Flying Speed", "Swimming Speed",
      "Climbing Speed", "Burrowing Speed", "Hover"
    ].freeze

    # Four text values per occupied row, in worksheet order.
    attr_reader :rows

    # Load a snapshot from path. Reject invalid packages, noncanonical
    # headers, partial identities and duplicate IDs with NMC::Error.
    def initialize(path)
      Zip::File.open_buffer(File.binread(path)) do |zip|
        @parts = zip.to_h { |entry| [entry.name, entry.get_input_stream.read] }
      end
      check_package

      @strings = if @parts.key?("xl/sharedStrings.xml")
                   xml("xl/sharedStrings.xml").xpath("//xmlns:si").map { |item| text(item) }
                 end
      read_sheet
    rescue Zip::Error, Zlib::Error, Nokogiri::XML::SyntaxError, SystemCallError, KeyError
      raise Error, "Cannot read the NMC workbook"
    end

    # Create a new file containing the original rows followed by additions.
    # Return the path. Refuse invalid writes or overwrites with NMC::Error.
    def write(path, proposed, fields: {})
      expected = successor(proposed, fields)
      Tempfile.create("nmc", File.dirname(path)) do |file|
        file.close
        Zip::OutputStream.open(file.path) do |zip|
          expected.each do |name, bytes|
            zip.put_next_entry(Zip::Entry.new("", name, time: Zip::DOSTime.new(2000, 1, 1)))
            zip.write(bytes)
          end
        end
        verify(file.path, proposed, fields: fields)
        File.link(file.path, path)
      end
      path
    rescue Zip::Error, SystemCallError
      raise Error, "Cannot create candidate workbook at a new path"
    end

    # Reopen path and compare all package parts to the authorized append.
    # Return true or raise NMC::Error for any unauthorized value or layout.
    def verify(path, proposed, fields: {})
      saved = Workbook.new(path)
      unless saved.rows == proposed && saved.parts == successor(proposed, fields)
        raise Error, "Workbook differs from proposal"
      end

      saved.verify_fields(fields) unless fields.empty?
      true
    end

    # Reopen each authorized position and compare the actual cell type and
    # literal value, including truly blank formula/deferred positions.
    def verify_fields(fields)
      validate_fields(fields)
      document = xml(SHEET)
      document.xpath("/xmlns:worksheet/xmlns:sheetData/xmlns:row").each do |row|
        id = @row_ids[row["r"].to_i]
        next unless fields.key?(id)

        cells = populated_cells(row, row["r"].to_i)
        fields.fetch(id).each do |column, value|
          cell = cells[column]
          raise Error, "Incorrect typed value at #{id} #{column}" unless matches_value?(cell, value)
        end
      end
      true
    end

    protected

    # Original uncompressed package members for exact verification.
    attr_reader :parts

    private

    # Parse a required package member strictly, raising on invalid XML.
    def xml(name)
      Nokogiri::XML(@parts.fetch(name)) { |config| config.strict.nonet }
    end

    # Confirm Sheet1 points to the worksheet we will edit. Refuse missing
    # or redirected package members before considering the cell contents.
    def check_package
      xml("[Content_Types].xml")
      roots = xml("_rels/.rels").xpath("/xmlns:Relationships/xmlns:Relationship")
      book = roots.find { |item| item["Type"].to_s.end_with?("/officeDocument") }
      unless book && %w[xl/workbook.xml /xl/workbook.xml].include?(book["Target"])
        raise Error, "Missing workbook relationship"
      end

      sheets = xml("xl/workbook.xml").xpath("/xmlns:workbook/xmlns:sheets/xmlns:sheet[@name='Sheet1']")
      raise Error, "Expected exactly one Sheet1" unless sheets.one?

      links = xml("xl/_rels/workbook.xml.rels").xpath("/xmlns:Relationships/xmlns:Relationship")
      link = links.find { |item| item["Id"] == sheets.first["r:id"] }
      unless link && link["Type"].to_s.end_with?("/worksheet") &&
             ["worksheets/sheet1.xml", "/#{SHEET}"].include?(link["Target"])
        raise Error, "Unexpected Sheet1 worksheet part"
      end
    end

    # Join plain or rich text runs, excluding phonetic annotations.
    def text(item)
      item.xpath("./xmlns:t | ./xmlns:r/xmlns:t").map(&:text).join
    end

    # Read a literal string. Formula caches and numeric pages are invalid.
    def literal(cell)
      raise Error, "Formula in identity or header" if cell.at_xpath("./xmlns:f")

      case cell["t"]
      when "inlineStr"
        item = cell.at_xpath("./xmlns:is")
        return text(item) if item
      when "s"
        index = cell.at_xpath("./xmlns:v")&.text
        return @strings[index.to_i] if index&.match?(/\A\d{1,10}\z/) && @strings&.at(index.to_i)
      end
      raise Error, "Expected text at #{cell['r']}"
    end

    # Validate the header and extract A–D while checking reserved cells.
    # Raise NMC::Error on structural or identity conflicts.
    def read_sheet
      data = xml(SHEET).at_xpath("/xmlns:worksheet/xmlns:sheetData")
      raise Error, "No worksheet data" unless data

      @rows = []
      @row_ids = {}
      @last = 1
      previous = 0
      data.xpath("./xmlns:row").each do |row|
        number = row["r"].to_i
        raise Error, "Invalid row order" unless number > previous && (previous > 0 || number == 1)

        previous = number
        cells = populated_cells(row, number)
        if number == 1
          actual = COLUMNS.map { |column| literal(cells[column]) if cells[column] }
          raise Error, "Expected the v0.2.1 header in Sheet1!A1:AY1" unless actual == HEADERS
        elsif cells.any?
          raise Error, "M, T and Z must stay empty" if cells.keys.intersect?(%w[M T Z])

          @rows << %w[A B C D].map { |column| literal(cells.fetch(column)).freeze }.freeze
          @row_ids[number] = @rows.last.first
          @last = number
        end
      end
      raise Error, "Missing header" if previous.zero?

      validate(@rows)
      @rows.freeze
    end

    # Return populated cells by column. Fail on duplicate addresses,
    # cells outside their row, or populated columns beyond AY.
    def populated_cells(row, number)
      cells = {}
      row.xpath("./xmlns:c").each do |cell|
        address = cell["r"].to_s.match(/\A([A-Z]+)([1-9]\d*)\z/)
        unless address && address[2].to_i == number && !cells.key?(address[1])
          raise Error, "Invalid cell address"
        end
        cells[address[1]] = cell
      end
      cells.delete_if { |_, cell| cell.element_children.empty? }
      raise Error, "Unexpected column" unless (cells.keys - COLUMNS).empty?

      cells
    end

    # Require complete text identities with canonical, unique NPC-IDs.
    # Raise NMC::Error before generating an invalid workbook.
    def validate(records)
      records.each do |record|
        unless record.size == 4 && record.all? { |value| value.is_a?(String) && !value.strip.empty? }
          raise Error, "Expected four nonblank text values per identity"
        end
        raise Error, "Invalid NPC-ID" unless record.first.match?(/\ANPC-(?!0+\z)(?:\d{5}|[1-9]\d{5,})\z/)
      end
      raise Error, "Duplicate NPC-ID" unless records.map(&:first).uniq.size == records.size
    end

    # Return the expected package bytes for an append-only proposal.
    # Existing row order and content must match the bound baseline.
    def successor(proposed, fields)
      raise Error, "Existing identities changed" unless proposed.take(rows.size) == rows

      validate(proposed)
      unless fields.empty?
        raise Error, "Cannot combine identity and enrichment changes" unless proposed == rows
        return enriched_parts(fields)
      end
      return @parts if proposed == rows

      document = xml(SHEET)
      data = document.at_xpath("/xmlns:worksheet/xmlns:sheetData")
      indexed = data.xpath("./xmlns:row").to_h { |row| [row["r"].to_i, row] }
      proposed.drop(rows.size).each.with_index(@last + 1) do |identity, number|
        row = indexed[number] || data.add_child(%(<row r="#{number}"/>)).first
        populate(row, identity)
      end
      @parts.merge(SHEET => document.to_xml(save_with: Nokogiri::XML::Node::SaveOptions::AS_XML).b)
    end

    # Validate the complete Stage 2 allowlist and workbook primitives before
    # editing any XML. N/A is a text sentinel, never a number or Boolean.
    def validate_fields(fields)
      unless (fields.keys - rows.map(&:first)).empty?
        raise Error, "Unknown NPC in field values"
      end
      fields.each_value do |values|
        raise Error, "Incorrect Stage 2 columns" unless values.keys.sort == FieldPreview::COLUMNS.sort
        values.each do |column, value|
          valid = if column == "AG"
                    value.nil?
                  elsif value.nil?
                    %w[I J L AT AU AV AW AX].include?(column)
                  elsif value == "N/A"
                    true
                  elsif %w[X AY].include?(column)
                    value == true || value == false
                  elsif column == "G"
                    (value.is_a?(Integer) || value.is_a?(Float)) && value.finite? && value >= 0
                  elsif %w[E F H K Y AA AL AM].include?(column)
                    value.is_a?(String) && !value.strip.empty?
                  else
                    value.is_a?(Integer) && value >= 0
                  end
          raise Error, "Invalid Stage 2 value at #{column}" unless valid
        end
      end
    end

    # Compare serialized primitive types without evaluating formula caches.
    def matches_value?(cell, value)
      return cell.nil? if value.nil?
      return false unless cell && !cell.at_xpath("./xmlns:f")
      return cell["t"] == "b" && cell.at_xpath("./xmlns:v")&.text == (value ? "1" : "0") if value == true || value == false
      return literal(cell) == value if value.is_a?(String)

      [nil, "n"].include?(cell["t"]) && cell.at_xpath("./xmlns:v")&.text == value.to_s
    end

    # Apply only the selected IDs' Stage 2 fields to a fresh worksheet.
    # Preserve other package parts, cell styles, identity rows and columns.
    def enriched_parts(fields)
      validate_fields(fields)
      document = xml(SHEET)
      document.xpath("/xmlns:worksheet/xmlns:sheetData/xmlns:row").each do |row|
        id = @row_ids[row["r"].to_i]
        next unless fields.key?(id)

        fields.fetch(id).each { |column, value| set_field(row, column, value) }
      end
      @parts.merge(SHEET => document.to_xml(save_with: Nokogiri::XML::Node::SaveOptions::AS_XML).b)
    end

    # Replace a single allowed cell's value, keeping its style. Blank
    # outcomes have no payload. Insert new cells in worksheet column order.
    def set_field(row, column, value)
      ref = "#{column}#{row['r']}"
      cell = row.at_xpath("./xmlns:c[@r='#{ref}']")
      return if cell.nil? && value.nil?

      unless cell
        cell = row.document.create_element("c", r: ref)
        later = row.xpath("./xmlns:c").find do |item|
          COLUMNS.index(item["r"][/[A-Z]+/]).to_i > COLUMNS.index(column)
        end
        later ? later.add_previous_sibling(cell) : row.add_child(cell)
      end
      cell.children.remove
      cell.remove_attribute("t")
      case value
      when nil
        nil
      when String
        cell["t"] = "inlineStr"
        cell.add_child("<is><t/></is>")
        cell.at_xpath("./xmlns:is/xmlns:t").content = value
      when true, false
        cell["t"] = "b"
        cell.add_child("<v>#{value ? 1 : 0}</v>")
      else
        cell["t"] = "n"
        cell.add_child("<v>#{value}</v>")
      end
    end

    # Insert A–D into a blank row as text, keeping existing cell styles.
    # XML errors propagate and a failed candidate is never installed.
    def populate(row, identity)
      %w[A B C D].zip(identity).reverse_each do |column, value|
        ref = "#{column}#{row['r']}"
        cell = row.at_xpath("./xmlns:c[@r='#{ref}']") || row.document.create_element("c", r: ref)
        row.prepend_child(cell.unlink)
        cell["t"] = "inlineStr"
        cell.add_child("<is><t/></is>")
        cell.at_xpath("./xmlns:is/xmlns:t").content = value
      end
    end
  end
end
