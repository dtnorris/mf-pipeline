# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../../lib/nmc/workbook"
require_relative "template"

# Exercise the package boundary independently of source resolution and review.
class WorkbookTest < Minitest::Test
  SHEET = "xl/worksheets/sheet1.xml"
  FIRST = ["NPC-00001", "A & B <1>", "iv", "Volume A"].freeze
  SECOND = ["NPC-100000", "=1+1", "002", "Volume B"].freeze

  # Prepare temporary input and output paths, propagating filesystem errors.
  def setup
    @root = Dir.mktmpdir
    @source = Template.write(File.join(@root, "source.xlsx"))
    @candidate = File.join(@root, "candidate.xlsx")
  end

  # Remove only this test's private directory, propagating filesystem errors.
  def teardown
    FileUtils.remove_entry(@root)
  end

  # Return worksheet XML for independent assertions. Invalid ZIPs fail the test.
  def worksheet(path)
    Zip::File.open(path) { |zip| Nokogiri::XML(zip.read(SHEET)).remove_namespaces! }
  end

  # Check styled and newly allocated rows, text safety and deterministic output.
  def test_only_four_text_cells_per_new_row
    base = NMC::Workbook.new(@source)
    assert_empty base.rows
    base.write(@candidate, [FIRST, SECOND])
    assert_equal [FIRST, SECOND], NMC::Workbook.new(@candidate).rows
    assert_empty NMC::Workbook.new(@source).rows
    sheet = worksheet(@candidate)
    assert_empty sheet.xpath("//f")
    assert_equal %w[A2 B2 C2 D2 A3 B3 C3 D3],
                 sheet.xpath("//row[@r!='1']/c[@t='inlineStr']/@r").map(&:text)
    assert_equal 8, sheet.xpath("//row[@r!='1']/c").size
    repeat = base.write(File.join(@root, "repeat.xlsx"), [FIRST, SECOND])
    assert_equal File.binread(@candidate), File.binread(repeat)
  end

  # Ensure a changed header, a filled spacer or an extra header stops ingestion.
  def test_header_positions
    %w[M Z AZ].each do |column|
      extra = %(<c r="#{column}1"><v>1</v></c>)
      Template.write(@source) { |parts| parts[SHEET].sub!("</row>", "#{extra}</row>") }
      assert_raises(NMC::Error) { NMC::Workbook.new(@source) }
    end
    Template.write(@source) { |parts| parts[SHEET].sub!("Source Book", "Book") }
    assert_raises(NMC::Error) { NMC::Workbook.new(@source) }
  end

  # Verify that a plausible header in a different sheet cannot stand in
  # for the intended target. Malformed workbooks must also fail closed.
  def test_workbook_binding
    Template.write(@source) do |parts|
      parts["xl/_rels/workbook.xml.rels"].sub!("sheet1.xml", "other.xml")
    end
    assert_raises(NMC::Error) { NMC::Workbook.new(@source) }
    File.binwrite(@source, "bad file")
    assert_raises(NMC::Error) { NMC::Workbook.new(@source) }
  end

  # Reject partial IDs, duplicate IDs, numeric pages and destructive edits.
  def test_invalid_or_destructive_writes
    base = NMC::Workbook.new(@source)
    [FIRST + ["x"], ["NPC-1", "x", "2", "y"], ["NPC-00002", "x", 12, "y"],
     ["NPC-00002", "x", " ", "y"], FIRST].each do |bad|
      assert_raises(NMC::Error) { base.write(@candidate, [FIRST, bad]) }
      refute File.exist?(@candidate)
    end
    assert_raises(NMC::Error) { base.write(@source, [FIRST]) }
    base.write(@candidate, [FIRST])
    saved = NMC::Workbook.new(@candidate)
    target = File.join(@root, "next.xlsx")
    assert_raises(NMC::Error) { saved.write(target, []) }
    assert_raises(NMC::Error) { saved.write(target, [SECOND]) }
    assert_equal [FIRST], NMC::Workbook.new(@candidate).rows
  end

  # Reordered identities and existing facts survive an append. Changing a
  # value outside A–D must still invalidate the otherwise valid successor.
  def test_preservation_and_verification
    NMC::Workbook.new(@source).write(@candidate, [SECOND, FIRST])
    Zip::File.open(@candidate) do |zip|
      source = zip.read(SHEET)
      source.sub!(%r{(<row r="2">.*?)</row>}m, '\1<c r="G2"><v>0.5</v></c></row>')
      zip.get_output_stream(SHEET) { |stream| stream.write(source) }
    end
    base = NMC::Workbook.new(@candidate)
    records = [SECOND, FIRST, ["NPC-100001", "Extra", "5", "Volume C"]]
    target = base.write(File.join(@root, "next.xlsx"), records)
    assert_equal "0.5", worksheet(target).at_xpath("//c[@r='G2']/v").text
    assert base.verify(target, records)
    Zip::File.open(target) do |zip|
      edited = zip.read(SHEET).sub("<v>0.5</v>", "<v>1</v>")
      zip.get_output_stream(SHEET) { |stream| stream.write(edited) }
    end
    assert_equal records, NMC::Workbook.new(target).rows
    assert_raises(NMC::Error) { base.verify(target, records) }
  end

  # Write actual numeric and Boolean cells, text sentinels and qualified
  # blanks. Reject wrong types and edits outside the selected positions.
  def test_typed_enrichment_values
    NMC::Workbook.new(@source).write(@candidate, [FIRST, SECOND])
    base = NMC::Workbook.new(@candidate)
    values = NMC::FieldPreview::COLUMNS.to_h { |column| [column, 0] }
    %w[E F H K Y AA AL AM].each { |column| values[column] = "None" }
    values.merge!("G" => 0.125, "I" => nil, "J" => nil, "L" => nil, "AG" => nil,
                  "K" => "N/A", "X" => false, "AY" => true)
    target = File.join(@root, "enriched.xlsx")
    fields = { FIRST.first => values }
    ["0.125", true, -1, Float::INFINITY].each do |bad|
      assert_raises(NMC::Error) { base.write(target, base.rows, fields: { FIRST.first => values.merge("G" => bad) }) }
    end
    assert_raises(NMC::Error) { base.write(target, base.rows, fields: { FIRST.first => values.merge("O" => "Role") }) }
    assert_raises(NMC::Error) { base.write(target, base.rows, fields: { FIRST.first => values.merge("AG" => 0) }) }
    base.write(target, base.rows, fields: fields)
    sheet = worksheet(target)
    assert_equal "0.125", sheet.at_xpath("//c[@r='G2']/v").text
    assert_equal "n", sheet.at_xpath("//c[@r='G2']")["t"]
    assert_equal "b", sheet.at_xpath("//c[@r='X2']")["t"]
    assert_equal "0", sheet.at_xpath("//c[@r='X2']/v").text
    assert_equal "1", sheet.at_xpath("//c[@r='AY2']/v").text
    assert_equal "N/A", sheet.at_xpath("//c[@r='K2']/is/t").text
    assert_nil sheet.at_xpath("//c[@r='AG2']/*")
    assert_nil sheet.at_xpath("//c[@r='J2']/*")
    assert_nil sheet.at_xpath("//c[@r='O2']/*")
    assert_nil sheet.at_xpath("//c[@r='G3']/*")
    assert base.verify(target, base.rows, fields: fields)
    # Modify a non-Stage-2 cell without changing any identity or typed field.
    original = File.binread(target)
    Zip::File.open(target) do |zip|
      edited = zip.read(SHEET).sub(%r{(<row r="2">.*?)</row>}m, '\1<c r="O2" t="inlineStr"><is><t>Role</t></is></c></row>')
      zip.get_output_stream(SHEET) { |stream| stream.write(edited) }
    end
    assert_raises(NMC::Error) { base.verify(target, base.rows, fields: fields) }
    File.binwrite(target, original)
    Zip::File.open(target) do |zip|
      edited = zip.read(SHEET).sub("<v>0.125</v>", "<v>1</v>")
      zip.get_output_stream(SHEET) { |stream| stream.write(edited) }
    end
    assert_raises(NMC::Error) { base.verify(target, base.rows, fields: fields) }
  end

end
