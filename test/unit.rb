# frozen_string_literal: true

Dir[File.join(__dir__, "unit", "**", "*_test.rb")].sort.each { |file| require file }
