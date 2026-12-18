# frozen_string_literal: true

# Lightweight JSON Schema (draft 2020-12 subset) validator using only the
# Ruby standard library. Supports the keywords used by the Semalume schemas:
# type, const, enum, required, properties, additionalProperties, items,
# minItems/maxItems, uniqueItems, minLength/maxLength, pattern,
# minimum/maximum, oneOf/anyOf/allOf/not, if/then/else and local $ref.

require "json"

module Semalume
  module JsonSchema
    module_function

    def validate(instance, schema, root = nil, path = "$")
      root ||= schema
      return [] unless schema.is_a?(Hash)

      if schema.key?("$ref")
        ref = schema["$ref"]
        target = resolve_ref(root, ref)
        unless target
          return ["#{path}: unresolved $ref #{ref.inspect}"]
        end

        errors = validate(instance, target, root, path)
        rest = schema.reject { |key, _value| key == "$ref" }
        errors.concat(validate(instance, rest, root, path)) unless rest.empty?
        return errors
      end

      errors = []
      if schema.key?("type")
        types = Array(schema["type"])
        unless types.any? { |type| type_match?(instance, type) }
          return ["#{path}: expected type #{types.join(" or ")}, got #{type_name(instance)}"]
        end
      end

      errors.concat(validate_const(instance, schema, path))
      errors.concat(validate_enum(instance, schema, path))
      errors.concat(validate_string(instance, schema, path)) if instance.is_a?(String)
      errors.concat(validate_number(instance, schema, path)) if instance.is_a?(Numeric)
      errors.concat(validate_array(instance, schema, root, path)) if instance.is_a?(Array)
      errors.concat(validate_object(instance, schema, root, path)) if instance.is_a?(Hash)
      errors.concat(validate_combinators(instance, schema, root, path))
      errors
    end

    def validate_const(instance, schema, path)
      return [] unless schema.key?("const")

      instance == schema["const"] ? [] : ["#{path}: expected const #{schema["const"].inspect}, got #{instance.inspect}"]
    end

    def validate_enum(instance, schema, path)
      return [] unless schema.key?("enum")

      schema["enum"].any? { |candidate| candidate == instance } ? [] : ["#{path}: value #{instance.inspect} is not in enum #{schema["enum"].inspect}"]
    end

    def validate_string(instance, schema, path)
      errors = []
      if schema.key?("minLength") && instance.length < schema["minLength"]
        errors << "#{path}: string is shorter than minLength #{schema["minLength"]}"
      end
      if schema.key?("maxLength") && instance.length > schema["maxLength"]
        errors << "#{path}: string is longer than maxLength #{schema["maxLength"]}"
      end
      if schema.key?("pattern")
        begin
          regexp = Regexp.new(schema["pattern"])
          errors << "#{path}: string #{instance.inspect} does not match pattern #{schema["pattern"].inspect}" unless regexp.match?(instance)
        rescue RegexpError => e
          errors << "#{path}: invalid pattern #{schema["pattern"].inspect}: #{e.message}"
        end
      end
      errors
    end

    def validate_number(instance, schema, path)
      errors = []
      if schema.key?("minimum") && instance < schema["minimum"]
        errors << "#{path}: value #{instance.inspect} is less than minimum #{schema["minimum"]}"
      end
      if schema.key?("maximum") && instance > schema["maximum"]
        errors << "#{path}: value #{instance.inspect} is greater than maximum #{schema["maximum"]}"
      end
      if schema.key?("exclusiveMinimum") && instance <= schema["exclusiveMinimum"]
        errors << "#{path}: value #{instance.inspect} is not greater than exclusiveMinimum #{schema["exclusiveMinimum"]}"
      end
      if schema.key?("exclusiveMaximum") && instance >= schema["exclusiveMaximum"]
        errors << "#{path}: value #{instance.inspect} is not less than exclusiveMaximum #{schema["exclusiveMaximum"]}"
      end
      errors
    end

    def validate_array(instance, schema, root, path)
      errors = []
      if schema.key?("minItems") && instance.length < schema["minItems"]
        errors << "#{path}: array has #{instance.length} items, fewer than minItems #{schema["minItems"]}"
      end
      if schema.key?("maxItems") && instance.length > schema["maxItems"]
        errors << "#{path}: array has #{instance.length} items, more than maxItems #{schema["maxItems"]}"
      end
      if schema["uniqueItems"] && instance.uniq.length != instance.length
        errors << "#{path}: array items are not unique"
      end
      if schema.key?("items")
        items_schema = schema["items"]
        if items_schema.is_a?(Array)
          instance.each_with_index do |item, index|
            sub = items_schema[index]
            errors.concat(validate(item, sub, root, "#{path}[#{index}]")) if sub
          end
        else
          instance.each_with_index do |item, index|
            errors.concat(validate(item, items_schema, root, "#{path}[#{index}]"))
          end
        end
      end
      errors
    end

    def validate_object(instance, schema, root, path)
      errors = []
      if Array(schema["required"]).any? { |key| !instance.key?(key) }
        Array(schema["required"]).each do |key|
          errors << "#{path}: missing required property #{key.inspect}" unless instance.key?(key)
        end
      end
      if schema.key?("minProperties") && instance.length < schema["minProperties"]
        errors << "#{path}: object has #{instance.length} properties, fewer than minProperties #{schema["minProperties"]}"
      end
      if schema.key?("maxProperties") && instance.length > schema["maxProperties"]
        errors << "#{path}: object has #{instance.length} properties, more than maxProperties #{schema["maxProperties"]}"
      end

      properties = schema["properties"] || {}
      patterns = schema["patternProperties"] || {}
      properties.each do |key, property_schema|
        next unless instance.key?(key)

        errors.concat(validate(instance[key], property_schema, root, "#{path}.#{key}"))
      end

      instance.each do |key, value|
        next if properties.key?(key)

        matched_patterns = patterns.select { |pattern, _schema| Regexp.new(pattern).match?(key.to_s) }
        if !matched_patterns.empty?
          matched_patterns.each_value { |sub| errors.concat(validate(value, sub, root, "#{path}.#{key}")) }
          next
        end
        next unless schema.key?("additionalProperties")

        additional = schema["additionalProperties"]
        if additional == false
          errors << "#{path}: unknown property #{key.inspect}"
        elsif additional.is_a?(Hash)
          errors.concat(validate(value, additional, root, "#{path}.#{key}"))
        end
      end
      errors
    end

    def validate_combinators(instance, schema, root, path)
      errors = []
      if schema.key?("allOf")
        Array(schema["allOf"]).each { |sub| errors.concat(validate(instance, sub, root, path)) }
      end
      if schema.key?("anyOf")
        results = Array(schema["anyOf"]).map { |sub| validate(instance, sub, root, path) }
        errors << "#{path}: does not match any schema in anyOf" if results.none?(&:empty?)
      end
      if schema.key?("oneOf")
        matches = Array(schema["oneOf"]).count { |sub| validate(instance, sub, root, path).empty? }
        if matches.zero?
          errors << "#{path}: does not match any schema in oneOf"
        elsif matches > 1
          errors << "#{path}: matches #{matches} schemas in oneOf (expected exactly 1)"
        end
      end
      if schema.key?("not")
        errors << "#{path}: matches a schema forbidden by not" if validate(instance, schema["not"], root, path).empty?
      end
      if schema.key?("if")
        condition_errors = validate(instance, schema["if"], root, path)
        if condition_errors.empty?
          errors.concat(validate(instance, schema["then"], root, path)) if schema.key?("then")
        elsif schema.key?("else")
          errors.concat(validate(instance, schema["else"], root, path))
        end
      end
      errors
    end

    def resolve_ref(root, ref)
      return nil unless ref.is_a?(String) && ref.start_with?("#/")

      ref.delete_prefix("#/").split("/").reduce(root) do |node, token|
        key = token.gsub("~1", "/").gsub("~0", "~")
        return nil unless node.is_a?(Hash) && node.key?(key)

        node[key]
      end
    end

    def type_match?(instance, type)
      case type
      when "object" then instance.is_a?(Hash)
      when "array" then instance.is_a?(Array)
      when "string" then instance.is_a?(String)
      when "integer" then instance.is_a?(Integer)
      when "number" then instance.is_a?(Numeric)
      when "boolean" then instance == true || instance == false
      when "null" then instance.nil?
      else false
      end
    end

    def type_name(instance)
      case instance
      when Hash then "object"
      when Array then "array"
      when String then "string"
      when Integer then "integer"
      when Numeric then "number"
      when true, false then "boolean"
      when nil then "null"
      else instance.class.name
      end
    end
  end
end
