// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <cstring>
#include <string>
#include <tree_sitter/api.h>

extern "C" {
const TSLanguage *tree_sitter_python();
const TSLanguage *tree_sitter_javascript();
const TSLanguage *tree_sitter_typescript();
const TSLanguage *tree_sitter_tsx();
const TSLanguage *tree_sitter_html();
const TSLanguage *tree_sitter_css();
const TSLanguage *tree_sitter_c();
const TSLanguage *tree_sitter_cpp();
const TSLanguage *tree_sitter_swift();
const TSLanguage *tree_sitter_rust();
const TSLanguage *tree_sitter_go();
const TSLanguage *tree_sitter_java();
const TSLanguage *tree_sitter_ruby();
const TSLanguage *tree_sitter_bash();
const TSLanguage *tree_sitter_yaml();
const TSLanguage *tree_sitter_markdown();
const TSLanguage *tree_sitter_markdown_inline();
const TSLanguage *tree_sitter_sql();
const TSLanguage *tree_sitter_xml();
}

static bool containsGrammarNode(TSNode node, const char *type) {
    if (std::strcmp(ts_node_type(node), type) == 0) return true;
    for (uint32_t i = 0; i < ts_node_named_child_count(node); ++i) {
        if (containsGrammarNode(ts_node_named_child(node, i), type)) return true;
    }
    return false;
}

struct GrammarExample {
    const char *name;
    const TSLanguage *(*grammar)();
    const char *root;
    const char *child;
    const char *source;
};

using GrammarVisitor = void (*)(const GrammarExample &);

template <size_t N> static void checkGrammarExamples(const GrammarExample (&examples)[N], GrammarVisitor visit) {
    for (const auto &example : examples) {
        TSParser *parser = ts_parser_new();
        const auto message = std::string(example.name) + " parses the whole example and recognizes " + example.child;
        const auto length = static_cast<uint32_t>(std::strlen(example.source));
        TSTree *tree = parser && ts_parser_set_language(parser, example.grammar())
                           ? ts_parser_parse_string(parser, nullptr, example.source, length) : nullptr;
        bool matches = false;
        if (tree) {
            TSNode root = ts_tree_root_node(tree);
            matches = !ts_node_has_error(root) && std::strcmp(ts_node_type(root), example.root) == 0 &&
                      ts_node_start_byte(root) == 0 && ts_node_end_byte(root) == length &&
                      containsGrammarNode(root, example.child);
            ts_tree_delete(tree);
        }
        check(matches, message.c_str());
        if (visit) visit(example);
        if (parser) ts_parser_delete(parser);
    }
}

static void firstGroupGrammarChecks(GrammarVisitor visit = nullptr) {
    const GrammarExample examples[] = {
        {"python", tree_sitter_python, "module", "function_definition",
         "def total(left, right):\n    return left + right\n"},
        {"javascript", tree_sitter_javascript, "program", "function_declaration",
         "export function total(left, right) { return left + right; }\n"},
        {"typescript", tree_sitter_typescript, "program", "interface_declaration",
         "interface Note { title: string }\n"},
        {"tsx", tree_sitter_tsx, "program", "jsx_element",
         "const title = <h1>Notes</h1>;\n"},
        {"html", tree_sitter_html, "document", "element",
         "<main><h1>Notes</h1></main>\n"},
        {"css", tree_sitter_css, "stylesheet", "rule_set",
         "main { color: blue; }\n"},
        {"c", tree_sitter_c, "translation_unit", "function_definition",
         "int total(int left, int right) { return left + right; }\n"},
        {"cpp", tree_sitter_cpp, "translation_unit", "namespace_definition",
         "namespace notes { struct Note { int size; }; }\n"},
        {"swift", tree_sitter_swift, "source_file", "class_declaration",
         "struct Note { let title: String }\n"},
        {"rust", tree_sitter_rust, "source_file", "function_item",
         "fn total(left: i32, right: i32) -> i32 { left + right }\n"},
        {"go", tree_sitter_go, "source_file", "function_declaration",
         "package note\n\nfunc Total(left, right int) int { return left + right }\n"},
        {"java", tree_sitter_java, "program", "class_declaration",
         "class Note { String title; }\n"},
        {"ruby", tree_sitter_ruby, "program", "class",
         "class Note\n  def title\n    \"Hello\"\n  end\nend\n"},
        {"bash", tree_sitter_bash, "program", "if_statement",
         "if test -r \"$file\"; then printf \"%s\" \"$file\"; fi\n"},
        {"yaml", tree_sitter_yaml, "stream", "block_mapping",
         "title: Notes\nitems:\n  - hello\n"},
        {"markdown", tree_sitter_markdown, "document", "atx_heading",
         "# Notes\n\nA paragraph.\n"},
        {"markdown_inline", tree_sitter_markdown_inline, "inline", "emphasis",
         "See *notes*."},
        {"sql", tree_sitter_sql, "program", "select",
         "SELECT title FROM notes WHERE id = 1;\n"},
        {"xml", tree_sitter_xml, "document", "element",
         "<?xml version=\"1.0\"?>\n<note>Title</note>\n"}
    };
    checkGrammarExamples(examples,visit);
}
