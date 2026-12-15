# frozen_string_literal: true

# Rubyzip decodes every ZIP entry's local timestamp. A fixed POSIX zone
# avoids repeated time zone lookups on macOS during workbook tests.
ENV["TZ"] = "UTC0"

Dir[File.join(__dir__, "integration", "**", "*_test.rb")].sort.each { |file| require file }
