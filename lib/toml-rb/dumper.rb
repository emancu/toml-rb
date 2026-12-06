# frozen_string_literal: true

require "date"

module TomlRB
  class Dumper
    MAX_NESTING = 100

    # TOML basic strings only allow these short escapes; every other control
    # character must be written as \uXXXX (TOML 1.0.0 spec).
    BASIC_ESCAPES = {
      "\\" => "\\\\",
      "\"" => "\\\"",
      "\b" => "\\b",
      "\t" => "\\t",
      "\n" => "\\n",
      "\f" => "\\f",
      "\r" => "\\r"
    }.freeze

    attr_reader :toml_str

    def initialize(hash)
      @toml_str = +""
      @depth = 0

      visit(hash, [])
    end

    private

    def visit(hash, prefix, extra_brackets = false)
      simple_pairs, nested_pairs, table_array_pairs = sort_pairs hash

      if prefix.any? && (simple_pairs.any? || hash.empty?)
        print_prefix prefix, extra_brackets
      end

      dump_pairs simple_pairs, nested_pairs, table_array_pairs, prefix
    end

    def sort_pairs(hash)
      nested_pairs = []
      simple_pairs = []
      table_array_pairs = []

      sorted_keys(hash).each do |key|
        val = hash[key]
        element = [key, val]

        if val.is_a? Hash
          nested_pairs << element
        elsif val.is_a?(Array) && !val.empty? && val.all?(Hash)
          table_array_pairs << element
        else
          simple_pairs << element
        end
      end

      [simple_pairs, nested_pairs, table_array_pairs]
    end

    def sorted_keys(hash)
      keys = hash.keys
      raise Error, "Cannot dump keys with duplicate names: #{keys.inspect}" if keys.map(&:to_s).uniq!

      begin
        keys.sort
      rescue ArgumentError
        keys.sort_by(&:to_s)
      end
    end

    def dump_pairs(simple, nested_pairs, table_array, prefix = [])
      # First add simple pairs, under the prefix
      dump_simple_pairs simple
      dump_nested_pairs nested_pairs, prefix
      dump_table_array_pairs table_array, prefix
    end

    def dump_simple_pairs(simple_pairs)
      simple_pairs.each do |key, val|
        key = quote_key(key) unless bare_key? key
        @toml_str << "#{key} = #{to_toml(val)}\n"
      end
    end

    def dump_nested_pairs(nested_pairs, prefix)
      nested_pairs.each do |key, val|
        key = quote_key(key) unless bare_key? key

        nested { visit val, prefix + [key], false }
      end
    end

    def dump_table_array_pairs(table_array_pairs, prefix)
      table_array_pairs.each do |key, val|
        key = quote_key(key) unless bare_key? key
        aux_prefix = prefix + [key]

        val.each do |child|
          nested do
            nested do
              print_prefix aux_prefix, true
              args = sort_pairs(child) << aux_prefix

              dump_pairs(*args)
            end
          end
        end
      end
    end

    def print_prefix(prefix, extra_brackets = false)
      new_prefix = prefix.join(".")
      new_prefix = "[" + new_prefix + "]" if extra_brackets

      @toml_str << "[" + new_prefix + "]\n"
    end

    def to_toml(obj)
      if obj.is_a?(LocalDate)
        obj.strftime("%Y-%m-%d")
      elsif obj.is_a?(LocalTime)
        obj.strftime("%H:%M:%S") + sec_fraction(obj)
      elsif obj.is_a?(LocalDateTime)
        obj.strftime("%Y-%m-%dT%H:%M:%S") + sec_fraction(obj)
      elsif obj.is_a?(Time) || obj.is_a?(DateTime)
        zone = obj.strftime("%:z").sub("+00:00", "Z")
        obj.strftime("%Y-%m-%dT%H:%M:%S") + sec_fraction(obj) + zone
      elsif obj.is_a?(Date)
        obj.strftime("%Y-%m-%d")
      elsif obj.is_a?(Regexp)
        escape_string(obj.inspect)
      elsif obj.is_a?(String) || obj.is_a?(Symbol)
        escape_string(obj.to_s)
      elsif obj.is_a?(Array)
        nested { "[" + obj.map { |val| to_toml(val) }.join(", ") + "]" }
      elsif obj.is_a?(Hash)
        nested do
          pairs = sorted_keys(obj).map do |key|
            val = obj[key]
            key = quote_key(key) unless bare_key? key
            key, val = dotted_key(key, val) if val.is_a?(Hash) && val.size == 1
            "#{key} = #{to_toml(val)}"
          end
          "{" + pairs.join(", ") + "}"
        end
      elsif obj.is_a?(Float) && (obj.nan? || obj.infinite?)
        # Ruby renders these as Infinity/-Infinity/NaN, which are invalid TOML.
        if obj.nan?
          "nan"
        elsif obj.negative?
          "-inf"
        else
          "inf"
        end
      elsif obj.is_a?(Integer) || obj.is_a?(Float) || obj == true || obj == false
        obj.inspect
      elsif defined?(BigDecimal) && obj.is_a?(BigDecimal) && obj.finite?
        # BigDecimal#inspect is a valid TOML float, for example 0.15e1.
        obj.inspect
      else
        raise Error, "Cannot dump #{obj.class} to TOML"
      end
    end

    def nested
      @depth += 1
      raise Error, "Cannot dump more than #{MAX_NESTING} nested tables and arrays" if @depth > MAX_NESTING
      yield
    ensure
      @depth -= 1
    end

    # Inside an inline table, write tables that have one key each as one dotted
    # key, like {a.b.c = 1}. parse reads that as one level, so the chain adds
    # no level to MAX_NESTING. The loop does not recurse, so it checks for
    # cycles itself.
    def dotted_key(key, val)
      keys = [key]
      seen = {}.compare_by_identity
      while val.is_a?(Hash) && val.size == 1
        raise Error, "Cannot dump cyclic values" if seen.key?(val)

        seen[val] = true
        key, val = val.first
        keys << (bare_key?(key) ? key.to_s : quote_key(key))
      end
      [keys.join("."), val]
    end

    def bare_key?(key)
      !!key.to_s.match(/\A[a-zA-Z0-9_-]+\z/)
    end

    # Quote and escape a key as a TOML basic string.
    def quote_key(key)
      escape_string(key.to_s)
    end

    # Serialize a Ruby string as a TOML basic string. Ruby's String#inspect
    # emits \a and \v, which are not TOML escapes, and \e, which is not a TOML 1.0
    # escape. Write ESC as \u001B to keep the output valid TOML 1.0.
    def escape_string(str)
      escaped = str.gsub(/[\x00-\x1f\x7f"\\]/) do |char|
        BASIC_ESCAPES[char] || format('\\u%04X', char.ord)
      end

      "\"#{escaped}\""
    end

    def sec_fraction(time)
      time.strftime(".%9N").sub(/\.?0+\z/, "")
    end
  end
end
