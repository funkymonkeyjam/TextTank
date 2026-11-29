// SPDX-License-Identifier: GPL-3.0-or-later
// Each query captures only declaration names. Call sites and ordinary identifiers have no capture.
static constexpr char bashSymbolQuery[] = R"query(
(function_definition name: (_) @name)
)query";
static constexpr char pythonSymbolQuery[] = R"query(
(function_definition name: (_) @name)
(class_definition name: (_) @name)
)query";
static constexpr char kotlinSymbolQuery[] = R"query(
(function_declaration name: (_) @name)
(class_declaration name: (_) @name)
(object_declaration name: (_) @name)
)query";
static constexpr char swiftSymbolQuery[] = R"query(
(function_declaration "func" . name: (_) @name)
(class_declaration name: (type_identifier) @name)
(protocol_declaration name: (type_identifier) @name)
(protocol_function_declaration "func" . name: (_) @name)
)query";
static constexpr char goSymbolQuery[] = R"query(
(function_declaration name: (_) @name)
(method_declaration name: (_) @name)
(type_spec name: (_) @name)
(type_alias name: (_) @name)
(method_elem name: (_) @name)
)query";
static constexpr char javaSymbolQuery[] = R"query(
(class_declaration name: (_) @name)
(interface_declaration name: (_) @name)
(enum_declaration name: (_) @name)
(record_declaration name: (_) @name)
(constructor_declaration name: (_) @name)
(method_declaration name: (_) @name)
)query";
static constexpr char c_sharpSymbolQuery[] = R"query(
(class_declaration name: (_) @name)
(interface_declaration name: (_) @name)
(struct_declaration name: (_) @name)
(enum_declaration name: (_) @name)
(record_declaration name: (_) @name)
(constructor_declaration name: (_) @name)
(method_declaration name: (_) @name)
(local_function_statement name: (_) @name)
)query";
static constexpr char rustSymbolQuery[] = R"query(
(function_item name: (_) @name)
(function_signature_item name: (_) @name)
(struct_item name: (_) @name)
(enum_item name: (_) @name)
(trait_item name: (_) @name)
(type_item name: (_) @name)
(mod_item name: (_) @name)
)query";
static constexpr char javascriptSymbolQuery[] = R"query(
(function_declaration name: (_) @name)
(generator_function_declaration name: (_) @name)
(class_declaration name: (_) @name)
(method_definition name: (_) @name)
(variable_declarator name: (identifier) @name value: [(arrow_function) (function_expression)])
)query";
static constexpr char typescriptSymbolQuery[] = R"query(
(function_declaration name: (_) @name)
(generator_function_declaration name: (_) @name)
(class_declaration name: (_) @name)
(method_definition name: (_) @name)
(abstract_class_declaration name: (_) @name)
(interface_declaration name: (_) @name)
(enum_declaration name: (_) @name)
(type_alias_declaration name: (_) @name)
(function_signature name: (_) @name)
(method_signature name: (_) @name)
(abstract_method_signature name: (_) @name)
(variable_declarator name: (identifier) @name value: [(arrow_function) (function_expression)])
)query";
struct SymbolGrammar { const TSLanguage *(*load)(); const char *query; };
static constexpr SymbolGrammar symbolGrammars[] = {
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
