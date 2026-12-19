; Sample JavaScript-like tree-sitter highlight query
(comment) @comment @spell
(string) @string
(escape_sequence) @string.escape
(template_string) @string @string.documentation
(number) @number
((number) @number.float (#match? @number.float "^[0-9]+\\.[0-9]+$"))
(true) @constant.builtin
(false) @constant.builtin
(null) @constant.builtin
(identifier) @variable
(property_identifier) @property
(shorthand_property_identifier) @property
(function_declaration name: (identifier) @function)
(call_expression function: (identifier) @function.call)
(class_declaration name: (identifier) @class)
(method_definition name: (property_identifier) @function.method)
(formal_parameters (identifier) @variable.parameter)
(this) @variable.builtin
[ "(" ")" "{" "}" "[" "]" ] @punctuation.bracket
[ "if" "else" "for" "while" "return" ] @keyword.control
[ "+" "-" "*" "/" ] @operator
(pair key: (property_identifier) @property)
(debugger_statement) @debug
