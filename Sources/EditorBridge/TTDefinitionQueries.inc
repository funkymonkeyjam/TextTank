// SPDX-License-Identifier: GPL-3.0-or-later
// Each query captures only declaration names. Call sites and ordinary identifiers have no capture.
static constexpr char bashSymbolQuery[] = R"query(
(function_definition name: (_) @name) @scope
)query";
static constexpr char pythonSymbolQuery[] = R"query(
(function_definition name: (_) @name) @scope
(class_definition name: (_) @name)
)query";
static constexpr char kotlinSymbolQuery[] = R"query(
(function_declaration name: (_) @name) @scope
(class_declaration name: (_) @name)
(object_declaration name: (_) @name)
)query";
static constexpr char swiftSymbolQuery[] = R"query(
(function_declaration "func" . name: (_) @name) @scope
(class_declaration name: (type_identifier) @name)
(protocol_declaration name: (type_identifier) @name)
(protocol_function_declaration "func" . name: (_) @name) @scope
)query";
static constexpr char goSymbolQuery[] = R"query(
(function_declaration name: (_) @name) @scope
(method_declaration name: (_) @name) @scope
(type_spec name: (_) @name)
(type_alias name: (_) @name)
(method_elem name: (_) @name) @scope
)query";
static constexpr char javaSymbolQuery[] = R"query(
(class_declaration name: (_) @name)
(interface_declaration name: (_) @name)
(enum_declaration name: (_) @name)
(record_declaration name: (_) @name)
(constructor_declaration name: (_) @name) @scope
(method_declaration name: (_) @name) @scope
)query";
static constexpr char c_sharpSymbolQuery[] = R"query(
(class_declaration name: (_) @name)
(interface_declaration name: (_) @name)
(struct_declaration name: (_) @name)
(enum_declaration name: (_) @name)
(record_declaration name: (_) @name)
(constructor_declaration name: (_) @name) @scope
(method_declaration name: (_) @name) @scope
(local_function_statement name: (_) @name) @scope
)query";
static constexpr char rustSymbolQuery[] = R"query(
(function_item name: (_) @name) @scope
(function_signature_item name: (_) @name) @scope
(struct_item name: (_) @name)
(enum_item name: (_) @name)
(trait_item name: (_) @name)
(type_item name: (_) @name)
(mod_item name: (_) @name)
)query";
static constexpr char javascriptSymbolQuery[] = R"query(
(function_declaration name: (_) @name) @scope
(generator_function_declaration name: (_) @name) @scope
(class_declaration name: (_) @name)
(method_definition name: (_) @name) @scope
(variable_declarator name: (identifier) @name value: [(arrow_function) (function_expression)]) @scope
)query";
static constexpr char typescriptSymbolQuery[] = R"query(
(function_declaration name: (_) @name) @scope
(generator_function_declaration name: (_) @name) @scope
(class_declaration name: (_) @name)
(method_definition name: (_) @name) @scope
(abstract_class_declaration name: (_) @name)
(interface_declaration name: (_) @name)
(enum_declaration name: (_) @name)
(type_alias_declaration name: (_) @name)
(function_signature name: (_) @name) @scope
(method_signature name: (_) @name) @scope
(abstract_method_signature name: (_) @name) @scope
(variable_declarator name: (identifier) @name value: [(arrow_function) (function_expression)]) @scope
)query";
static constexpr char batchSymbolQuery[] = R"query(
(label) @name
)query";
static constexpr char cSymbolQuery[] = R"query(
(struct_specifier name: (type_identifier) @name body: (field_declaration_list))
(function_definition declarator: [(function_declarator declarator: (identifier) @name) (pointer_declarator declarator: (function_declarator declarator: (identifier) @name))]) @scope
)query";
static constexpr char clojureSymbolQuery[] = R"query(
((list_lit . (sym_lit name: (sym_name) @kind) . (sym_lit name: (sym_name) @name)) (#any-of? @kind "ns" "def" "defprotocol" "deftype" "defrecord"))
((list_lit . (sym_lit name: (sym_name) @kind) . (sym_lit name: (sym_name) @name)) @scope (#any-of? @kind "defn" "defn-" "defmacro" "defmulti" "defmethod"))
)query";
static constexpr char cppSymbolQuery[] = R"query(
(namespace_definition name: (_) @name)
(class_specifier name: (_) @name body: (_))
(struct_specifier name: (_) @name body: (_))
(function_definition declarator: (function_declarator declarator: [(identifier) (field_identifier) (qualified_identifier)] @name)) @scope
)query";
static constexpr char cssSymbolQuery[] = R"query(
(rule_set (selectors) @name)
)query";
static constexpr char dartSymbolQuery[] = R"query(
(class_definition name: (_) @name)
(function_signature name: (_) @name) @scope
)query";
static constexpr char diffSymbolQuery[] = R"query(
(new_file (filename) @name)
(hunk location: (location) @name)
)query";
static constexpr char dockerfileSymbolQuery[] = R"query(
(from_instruction as: (image_alias) @name)
)query";
static constexpr char elixirSymbolQuery[] = R"query(
((call target: (identifier) @kind (arguments . [(alias) @name (identifier) @name (call target: (identifier) @name)])) (#any-of? @kind "defmodule" "defprotocol" "defimpl" "defstruct"))
((call target: (identifier) @kind (arguments . [(alias) @name (identifier) @name (call target: (identifier) @name)])) @scope (#any-of? @kind "def" "defp" "defmacro" "defmacrop"))
)query";
static constexpr char erlangSymbolQuery[] = R"query(
(module_attribute name: (atom) @name)
(function_clause name: (atom) @name) @scope
)query";
static constexpr char graphqlSymbolQuery[] = R"query(
(object_type_definition . (name) @name)
(operation_definition (operation_type) . (name) @name)
(fragment_definition (fragment_name (name) @name))
)query";
static constexpr char haskellSymbolQuery[] = R"query(
(header module: (module) @name)
(bind name: (_) @name)
(function name: (_) @name) @scope
)query";
static constexpr char hclSymbolQuery[] = R"query(
(attribute . (identifier) @name)
(block (string_lit (template_literal) @name) . (block_start))
)query";
static constexpr char htmlSymbolQuery[] = R"query(
((attribute (attribute_name) @kind [(quoted_attribute_value (attribute_value) @name) (attribute_value) @name]) (#any-of? @kind "id" "Id" "iD" "ID"))
)query";
static constexpr char iniSymbolQuery[] = R"query(
(section_name (text) @name)
)query";
static constexpr char jsonSymbolQuery[] = R"query(
(pair key: (string) @name)
)query";
static constexpr char juliaSymbolQuery[] = R"query(
(function_definition (signature (call_expression . (identifier) @name))) @scope
)query";
static constexpr char latexSymbolQuery[] = R"query(
[(section text: (curly_group (text) @name)) (subsection text: (curly_group (text) @name)) (subsubsection text: (curly_group (text) @name)) (chapter text: (curly_group (text) @name)) (label_definition name: (curly_group_label label: (label) @name))]
)query";
static constexpr char luaSymbolQuery[] = R"query(
(function_declaration name: (_) @name) @scope
)query";
static constexpr char makeSymbolQuery[] = R"query(
(targets (word) @name)
)query";
static constexpr char markdownSymbolQuery[] = R"query(
(atx_heading heading_content: (inline) @name)
(setext_heading (paragraph (inline) @name))
)query";
static constexpr char markdown_inlineSymbolQuery[] = R"query(
(inline_link (link_text) @name)
)query";
static constexpr char nixSymbolQuery[] = R"query(
(binding attrpath: (attrpath) @name)
)query";
static constexpr char objcSymbolQuery[] = R"query(
(class_interface . (identifier) @name)
(class_implementation . (identifier) @name)
(method_declaration (method_type) . (identifier) @name) @scope
(method_definition (method_type) . (identifier) @name) @scope
)query";
static constexpr char ocamlSymbolQuery[] = R"query(
(let_binding pattern: (value_name) @name) @scope
)query";
static constexpr char ocaml_interfaceSymbolQuery[] = R"query(
(value_specification . (value_name) @name)
)query";
static constexpr char perlSymbolQuery[] = R"query(
(subroutine_declaration_statement name: (_) @name) @scope
)query";
static constexpr char phpSymbolQuery[] = R"query(
(class_declaration name: (_) @name)
(method_declaration name: (_) @name) @scope
(function_definition name: (_) @name) @scope
)query";
static constexpr char powershellSymbolQuery[] = R"query(
(function_statement (function_name) @name) @scope
)query";
static constexpr char rSymbolQuery[] = R"query(
(binary_operator lhs: (identifier) @name operator: ["<-" "="] rhs: (function_definition)) @scope
)query";
static constexpr char rstSymbolQuery[] = R"query(
(section (title) @name)
)query";
static constexpr char rubySymbolQuery[] = R"query(
(module name: (_) @name)
(class name: (_) @name)
(method name: (_) @name) @scope
(singleton_method name: (_) @name) @scope
)query";
static constexpr char scalaSymbolQuery[] = R"query(
(object_definition name: (_) @name)
(class_definition name: (_) @name)
(function_definition name: (_) @name) @scope
)query";
static constexpr char scssSymbolQuery[] = R"query(
(rule_set (selectors) @name)
)query";
static constexpr char sqlSymbolQuery[] = R"query(
(create_table (object_reference name: (_) @name))
(create_view (object_reference name: (_) @name))
(create_function (object_reference name: (_) @name)) @scope
(create_procedure (object_reference name: (_) @name)) @scope
)query";
static constexpr char svelteSymbolQuery[] = R"query(
[(script_element (start_tag (tag_name) @name)) (style_element (start_tag (tag_name) @name))]
((attribute (attribute_name) @kind [(quoted_attribute_value (attribute_value) @name) (attribute_value) @name]) (#any-of? @kind "id" "Id" "iD" "ID"))
)query";
static constexpr char terraformSymbolQuery[] = R"query(
(block (string_lit (template_literal) @name) . (block_start))
)query";
static constexpr char tomlSymbolQuery[] = R"query(
(table . [(bare_key) (quoted_key) (dotted_key)] @name)
(table_array_element . [(bare_key) (quoted_key) (dotted_key)] @name)
)query";
static constexpr char vueSymbolQuery[] = R"query(
[(template_element (start_tag (tag_name) @name)) (script_element (start_tag (tag_name) @name)) (style_element (start_tag (tag_name) @name))]
((attribute (attribute_name) @kind [(quoted_attribute_value (attribute_value) @name) (attribute_value) @name]) (#any-of? @kind "id" "Id" "iD" "ID"))
)query";
static constexpr char xmlSymbolQuery[] = R"query(
[(STag (Name) @name) (EmptyElemTag (Name) @name)]
)query";
static constexpr char yamlSymbolQuery[] = R"query(
[(block_mapping_pair key: (flow_node) @name) (flow_pair key: (flow_node) @name)]
)query";
static constexpr char zigSymbolQuery[] = R"query(
(function_declaration name: (_) @name) @scope
)query";
struct SymbolGrammar { const TSLanguage *(*load)(); const char *query; };
static constexpr SymbolGrammar symbolGrammars[] = {
    {tree_sitter_batch, batchSymbolQuery},
    {tree_sitter_c, cSymbolQuery},
    {tree_sitter_clojure, clojureSymbolQuery},
    {tree_sitter_cpp, cppSymbolQuery},
    {tree_sitter_css, cssSymbolQuery},
    {tree_sitter_dart, dartSymbolQuery},
    {tree_sitter_diff, diffSymbolQuery},
    {tree_sitter_dockerfile, dockerfileSymbolQuery},
    {tree_sitter_elixir, elixirSymbolQuery},
    {tree_sitter_erlang, erlangSymbolQuery},
    {tree_sitter_graphql, graphqlSymbolQuery},
    {tree_sitter_haskell, haskellSymbolQuery},
    {tree_sitter_hcl, hclSymbolQuery},
    {tree_sitter_html, htmlSymbolQuery},
    {tree_sitter_ini, iniSymbolQuery},
    {tree_sitter_json, jsonSymbolQuery},
    {tree_sitter_julia, juliaSymbolQuery},
    {tree_sitter_latex, latexSymbolQuery},
    {tree_sitter_lua, luaSymbolQuery},
    {tree_sitter_make, makeSymbolQuery},
    {tree_sitter_markdown, markdownSymbolQuery},
    {tree_sitter_markdown_inline, markdown_inlineSymbolQuery},
    {tree_sitter_nix, nixSymbolQuery},
    {tree_sitter_objc, objcSymbolQuery},
    {tree_sitter_ocaml, ocamlSymbolQuery},
    {tree_sitter_ocaml_interface, ocaml_interfaceSymbolQuery},
    {tree_sitter_perl, perlSymbolQuery},
    {tree_sitter_php, phpSymbolQuery},
    {tree_sitter_powershell, powershellSymbolQuery},
    {tree_sitter_r, rSymbolQuery},
    {tree_sitter_rst, rstSymbolQuery},
    {tree_sitter_ruby, rubySymbolQuery},
    {tree_sitter_scala, scalaSymbolQuery},
    {tree_sitter_scss, scssSymbolQuery},
    {tree_sitter_sql, sqlSymbolQuery},
    {tree_sitter_svelte, svelteSymbolQuery},
    {tree_sitter_terraform, terraformSymbolQuery},
    {tree_sitter_toml, tomlSymbolQuery},
    {tree_sitter_vue, vueSymbolQuery},
    {tree_sitter_xml, xmlSymbolQuery},
    {tree_sitter_yaml, yamlSymbolQuery},
    {tree_sitter_zig, zigSymbolQuery},
    {tree_sitter_bash, bashSymbolQuery},
    {tree_sitter_python, pythonSymbolQuery},
    {tree_sitter_kotlin, kotlinSymbolQuery},
    {tree_sitter_swift, swiftSymbolQuery},
    {tree_sitter_go, goSymbolQuery},
    {tree_sitter_java, javaSymbolQuery},
    {tree_sitter_c_sharp, c_sharpSymbolQuery},
    {tree_sitter_rust, rustSymbolQuery},
    {tree_sitter_javascript, javascriptSymbolQuery},
    {tree_sitter_typescript, typescriptSymbolQuery},
    {tree_sitter_tsx, typescriptSymbolQuery},
};
const char *symbolQueryFor(const TSLanguage *language) {
    for (const auto &entry : symbolGrammars) if (entry.load() == language) return entry.query;
    return nullptr;
}
