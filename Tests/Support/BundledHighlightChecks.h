// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "SecondGroupGrammarChecks.h"
#include <fstream>
#include <iterator>
#include <set>
#include <utility>

using HighlightCapture = std::pair<std::string, std::string>;

static void checkBundledHighlight(const std::string &resources, const char *file,
                                  const TSLanguage *language, const std::string &source,
                                  const std::set<HighlightCapture> &required) {
    const std::string path = resources + "/" + file;
    std::ifstream input(path);
    check(input.good(), (std::string(file) + " is bundled").c_str());
    if (!input) return;
    const std::string patterns{std::istreambuf_iterator<char>(input), std::istreambuf_iterator<char>()};
    uint32_t offset;
    TSQueryError error;
    TSQuery *query = ts_query_new(language, patterns.data(), patterns.size(), &offset, &error);
    check(query != nullptr, (std::string(file) + " compiles against its pinned grammar").c_str());
    if (!query) return;
    TSParser *parser = ts_parser_new();
    TSTree *tree = ts_parser_set_language(parser, language)
        ? ts_parser_parse_string(parser, nullptr, source.data(), source.size()) : nullptr;
    check(tree && !ts_node_has_error(ts_tree_root_node(tree)), "the source example parses");
    std::set<HighlightCapture> observed;
    if (tree) {
        TSQueryCursor *cursor = ts_query_cursor_new();
        ts_query_cursor_exec(cursor, query, ts_tree_root_node(tree));
        TSQueryMatch match;
        uint32_t index;
        while (ts_query_cursor_next_capture(cursor, &match, &index)) {
            const TSQueryCapture &capture = match.captures[index];
            uint32_t length;
            const char *name = ts_query_capture_name_for_id(query, capture.index, &length);
            const auto start = ts_node_start_byte(capture.node);
            observed.emplace(std::string(name, length), source.substr(start, ts_node_end_byte(capture.node) - start));
        }
        ts_query_cursor_delete(cursor);
        ts_tree_delete(tree);
    }
    for (const auto &expected : required) {
        const auto message = std::string(file) + " captures " + expected.second + " as " + expected.first;
        check(observed.count(expected) == 1, message.c_str());
    }
    if (required.empty()) check(observed.empty(), "plain LaTeX prose retains the default text style");
    ts_parser_delete(parser);
    ts_query_delete(query);
}

static void bundledHighlightChecks(const std::string &resources) {
    checkBundledHighlight(resources, "hcl-highlights.scm", tree_sitter_hcl(),
                          "enabled = true\ncount = 42\nname = \"Notes\"\n# local\n",
                          {{"property", "enabled"}, {"constant.builtin", "true"},
                           {"number", "42"}, {"string", "Notes"}, {"comment", "# local"}});
    checkBundledHighlight(resources, "hcl-highlights.scm", tree_sitter_terraform(),
                          "variable \"title\" {\n  default = upper(\"Notes\")\n}\n",
                          {{"keyword", "variable"}, {"property", "default"}, {"function", "upper"}});
    checkBundledHighlight(resources, "latex-highlights.scm", tree_sitter_latex(),
                          "\\section{Notes}\n% local\nEquation $x$ and prose.\n",
                          {{"function", "\\section"}, {"comment", "% local"}, {"markup.math", "$x$"}});
    checkBundledHighlight(resources, "latex-highlights.scm", tree_sitter_latex(), "Hello World!\n", {});
    checkBundledHighlight(resources, "rst-highlights.scm", tree_sitter_rst(),
                          "Notes\n=====\n\nA **word** and *term* and ``code``.\n",
                          {{"markup.heading", "Notes"}, {"markup.strong", "**word**"},
                           {"markup.italic", "*term*"}, {"markup.raw", "``code``"}});
}
