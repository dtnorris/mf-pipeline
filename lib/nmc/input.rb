# frozen_string_literal: true

require "yaml"
require "digest"
require "json"
require "pathname"

module NMC
  # Read private configuration without silently accepting duplicate YAML keys.
  module Input
    module_function

    # Read a data-only YAML file. Raise Error for ambiguous or invalid input.
    def read(path)
      text = File.read(path, encoding: "UTF-8")
      tree = Psych.parse_stream(text)
      raise Error, "Expected one YAML document in #{File.basename(path)}" unless tree.children.one?
      tree.each do |node|
        next unless node.mapping?

        keys = node.children.each_slice(2).map { |key, _| key.value if key.scalar? }
        unless keys.all? && keys.uniq == keys
          raise Error, "Duplicate or invalid key in #{File.basename(path)}"
        end
      end
      YAML.safe_load(text, aliases: false)
    rescue Psych::Exception
      raise Error, "Invalid YAML in #{File.basename(path)}"
    end

    # Return a SHA-256 revision. Missing files raise a filesystem error.
    def hash_file(path)
      Digest::SHA256.file(path).hexdigest
    end

    # Require a nonblank, single-line field and return it, or raise Error.
    def field(row, key)
      raise Error, "Expected a mapping containing #{key}" unless row.is_a?(Hash)
      value = row.fetch(key, nil)
      unless value.is_a?(String) && !value.empty? && value.strip == value && !value.match?(/[[:cntrl:]]/)
        raise Error, "Missing or invalid text field #{key}"
      end
      value
    end
  end

  # Resolve configured paths relative to a private file, never the shell cwd.
  class Config
    attr_reader :work, :catalog, :template

    # Bind paths without creating state. Reject overlapping storage roots.
    def initialize(file)
      @dir = File.dirname(File.realpath(file))
      @config = Input.read(file)
      raise Error, "Expected a configuration mapping" unless @config.is_a?(Hash)

      @template = path("template")
      @work = File.realpath(path("work"))
      @catalog = File.realpath(path("catalog"))
      code = File.realpath("../..", __dir__)
      [@work, @catalog, code, File.realpath(path("source_root"))].combination(2) do |one, two|
        if [one, two].any? { |dir| [@work, @catalog].include?(dir) } &&
           (one == two || one.start_with?("#{two}/") || two.start_with?("#{one}/"))
          raise Error, "Keep work, catalog, sources and code in separate directories"
        end
      end
    end

    # Resolve a required path setting, raising Error for missing values.
    def path(key)
      File.expand_path(Input.field(@config, key), @dir)
    end
  end
end
