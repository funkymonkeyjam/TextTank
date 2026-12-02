; TextTank, GPL-3.0-or-later. Node names follow the pinned tree-sitter-kotlin-ng grammar.
(line_comment) @comment
(block_comment) @comment
[(string_literal) (multiline_string_literal) (character_literal)] @string
[(number_literal) (float_literal)] @number
(class_declaration name: (identifier) @type)
(user_type (identifier) @type)
(function_declaration name: (identifier) @function)
(variable_declaration (identifier) @variable)
["class" "object" "interface" "typealias" "val" "var" "fun" "if" "else" "when" "try" "catch"
 "finally" "for" "while" "do" "return" "throw" "package" "import" "in" "is" "as" "by"
 "private" "public" "protected" "internal" "override" "abstract" "suspend" "inline"] @keyword
