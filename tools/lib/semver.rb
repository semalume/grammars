# frozen_string_literal: true

# Minimal semver support for the Semalume data distribution contract:
# 3-part versions x.y.z, conjunction constraints (comma separated) over
# comparators >= <= > < = != plus the shorthands ^x.y.z and ~x.y.z.

module Semalume
  module Semver
    VERSION_RE = /\A([0-9]+)\.([0-9]+)\.([0-9]+)\z/

    module_function

    def valid?(value)
      value.is_a?(String) && VERSION_RE.match?(value)
    end

    def parse(value, context: nil)
      match = VERSION_RE.match(value.to_s)
      unless match
        label = context ? "#{context}: " : ""
        raise ArgumentError, "#{label}invalid version #{value.inspect} (expected x.y.z)"
      end
      [match[1].to_i, match[2].to_i, match[3].to_i]
    end

    def sort_key(value)
      parse(value)
    end

    def compare(left, right)
      (left.is_a?(Array) ? left : parse(left)) <=> (right.is_a?(Array) ? right : parse(right))
    end

    # Returns :any or an array of [operator, [x, y, z]] comparators.
    def parse_constraint(constraint)
      text = constraint.to_s.strip
      raise ArgumentError, "empty version constraint" if text.empty?
      return :any if text == "*"

      text.split(",").flat_map do |part|
        parse_comparator(part.strip)
      end
    end

    def parse_comparator(part)
      raise ArgumentError, "empty comparator in version constraint" if part.empty?

      if (match = /\A\^\s*(.+)\z/.match(part))
        base = parse(match[1].strip, context: "constraint #{part.inspect}")
        [[">=", base], ["<", [base[0] + 1, 0, 0]]]
      elsif (match = /\A~\s*(.+)\z/.match(part))
        base = parse(match[1].strip, context: "constraint #{part.inspect}")
        [[">=", base], ["<", [base[0], base[1] + 1, 0]]]
      elsif (match = /\A(>=|<=|!=|>|<|=)\s*(.+)\z/.match(part))
        operator = match[1]
        target = parse(match[2].strip, context: "constraint #{part.inspect}")
        [[operator, target]]
      elsif VERSION_RE.match?(part)
        [["=", parse(part)]]
      else
        raise ArgumentError, "invalid version constraint #{part.inspect}"
      end
    end

    def match?(version, constraint)
      tuple = parse(version)
      comparators = constraint.is_a?(Array) || constraint == :any ? constraint : parse_constraint(constraint)
      return true if comparators == :any

      comparators.all? { |operator, target| compare_operator(operator, tuple, target) }
    end

    def compare_operator(operator, left, right)
      comparison = left <=> right
      case operator
      when ">=" then comparison >= 0
      when "<=" then comparison <= 0
      when ">" then comparison.positive?
      when "<" then comparison.negative?
      when "=" then comparison.zero?
      when "!=" then !comparison.zero?
      else raise ArgumentError, "unknown comparator #{operator.inspect}"
      end
    end
  end
end
