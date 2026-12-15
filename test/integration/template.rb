# frozen_string_literal: true

require "zip"

# Minimal independent spreadsheet fixture for the public Stage 1 tests.
module Template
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

  # Write and return the XLSX path, optionally yielding parts for negative
  # fixtures. ZIP or file errors propagate to the test.
  def self.write(path)
    main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    rel = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    package = "http://schemas.openxmlformats.org/package/2006"
    mime = "application/vnd.openxmlformats-officedocument.spreadsheetml"
    cells = ("A".."AY").zip(HEADERS).map do |column, title|
      %(<c r="#{column}1" t="inlineStr"><is><t>#{title}</t></is></c>) if title
    end.join
    parts = {}
    parts["[Content_Types].xml"] = <<~XML
      <Types xmlns="#{package}/content-types">
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
        <Override PartName="/xl/workbook.xml" ContentType="#{mime}.sheet.main+xml"/>
        <Override PartName="/xl/worksheets/sheet1.xml" ContentType="#{mime}.worksheet+xml"/>
      </Types>
    XML
    parts["_rels/.rels"] = <<~XML
      <Relationships xmlns="#{package}/relationships">
        <Relationship Id="rId1" Type="#{rel}/officeDocument" Target="xl/workbook.xml"/>
      </Relationships>
    XML
    parts["xl/workbook.xml"] = <<~XML
      <workbook xmlns="#{main}" xmlns:r="#{rel}">
        <sheets><sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets>
      </workbook>
    XML
    parts["xl/_rels/workbook.xml.rels"] = <<~XML
      <Relationships xmlns="#{package}/relationships">
        <Relationship Id="rId1" Type="#{rel}/worksheet" Target="worksheets/sheet1.xml"/>
      </Relationships>
    XML
    parts["xl/worksheets/sheet1.xml"] = <<~XML
      <worksheet xmlns="#{main}"><sheetData>
        <row r="1">#{cells}</row>
        <row r="2"><c r="A2"/><c r="B2"/><c r="C2"/><c r="D2"/></row>
      </sheetData></worksheet>
    XML
    yield parts if block_given?
    Zip::OutputStream.open(path) do |zip|
      parts.each do |name, xml|
        zip.put_next_entry(name)
        zip.write(xml)
      end
    end
    path
  end
end
