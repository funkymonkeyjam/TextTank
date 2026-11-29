; SPDX-License-Identifier: GPL-3.0-or-later
(comment) @comment
(block . (identifier) @keyword)
(attribute . (identifier) @property)
(function_call . (identifier) @function)
(variable_expr (identifier) @variable)
(get_attr (identifier) @property)
[(quoted_template_start) (template_literal) (quoted_template_end)] @string
(numeric_lit) @number
[(bool_lit) (null_lit)] @constant.builtin
["for" "in" "if" "else" "endif" "endfor"] @keyword
