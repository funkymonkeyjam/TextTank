// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "TreeSitterGrammarChecks.h"

extern "C" {
const TSLanguage *tree_sitter_toml();
const TSLanguage *tree_sitter_ini();
const TSLanguage *tree_sitter_csv();
const TSLanguage *tree_sitter_diff();
const TSLanguage *tree_sitter_powershell();
const TSLanguage *tree_sitter_perl();
const TSLanguage *tree_sitter_lua();
const TSLanguage *tree_sitter_r();
const TSLanguage *tree_sitter_dockerfile();
const TSLanguage *tree_sitter_make();
const TSLanguage *tree_sitter_terraform();
const TSLanguage *tree_sitter_hcl();
const TSLanguage *tree_sitter_c_sharp();
const TSLanguage *tree_sitter_php();
const TSLanguage *tree_sitter_kotlin();
const TSLanguage *tree_sitter_dart();
const TSLanguage *tree_sitter_scala();
const TSLanguage *tree_sitter_objc();
const TSLanguage *tree_sitter_scss();
const TSLanguage *tree_sitter_vue();
const TSLanguage *tree_sitter_svelte();
const TSLanguage *tree_sitter_graphql();
const TSLanguage *tree_sitter_latex();
const TSLanguage *tree_sitter_rst();
const TSLanguage *tree_sitter_zig();
const TSLanguage *tree_sitter_elixir();
const TSLanguage *tree_sitter_haskell();
const TSLanguage *tree_sitter_ocaml_interface();
const TSLanguage *tree_sitter_ocaml();
const TSLanguage *tree_sitter_julia();
const TSLanguage *tree_sitter_nix();
const TSLanguage *tree_sitter_clojure();
const TSLanguage *tree_sitter_erlang();
const TSLanguage *tree_sitter_batch();
}

static void secondGroupGrammarChecks(GrammarVisitor visit = nullptr) {
    const GrammarExample examples[] = {
        {"toml", tree_sitter_toml, "document", "table",
         "[note]\ntitle = \"Notes\"\n"},
        {"ini", tree_sitter_ini, "document", "section",
         "[note]\ntitle=Notes\n"},
        {"csv", tree_sitter_csv, "document", "field",
         "title,count\nNotes,2\n"},
        {"diff", tree_sitter_diff, "source", "hunks",
         "diff --git a/note.txt b/note.txt\n--- a/note.txt\n+++ b/note.txt\n@@ -1 +1 @@\n-Old\n+New\n"},
        {"powershell", tree_sitter_powershell, "program", "function_statement",
         "function Get-Title { return \"Notes\" }\n"},
        {"perl", tree_sitter_perl, "source_file", "subroutine_declaration_statement",
         "sub title { return \"Notes\"; }\n"},
        {"lua", tree_sitter_lua, "chunk", "function_declaration",
         "local function title() return \"Notes\" end\n"},
        {"r", tree_sitter_r, "program", "function_definition",
         "total <- function(left, right) { left + right }\n"},
        {"dockerfile", tree_sitter_dockerfile, "source_file", "from_instruction",
         "FROM scratch\nLABEL title=\"Notes\"\n"},
        {"make", tree_sitter_make, "makefile", "recipe",
         "notes:\n\t@echo Notes\n"},
        {"terraform", tree_sitter_terraform, "config_file", "block",
         "variable \"title\" {\n  default = \"Notes\"\n}\n"},
        {"hcl", tree_sitter_hcl, "config_file", "attribute",
         "title = \"Notes\"\n"},
        {"c_sharp", tree_sitter_c_sharp, "compilation_unit", "class_declaration",
         "class Note { public string Title = \"Notes\"; }\n"},
        {"php", tree_sitter_php, "program", "function_definition",
         "<?php function title() { return \"Notes\"; }\n"},
        {"kotlin", tree_sitter_kotlin, "source_file", "function_declaration",
         "fun title(): String = \"Notes\"\n"},
        {"dart", tree_sitter_dart, "program", "function_signature",
         "String title() => \"Notes\";\n"},
        {"scala", tree_sitter_scala, "compilation_unit", "object_definition",
         "object Note { val title = \"Notes\" }\n"},
        {"objc", tree_sitter_objc, "translation_unit", "class_interface",
         "@interface Note\n- (int)count;\n@end\n"},
        {"scss", tree_sitter_scss, "stylesheet", "declaration",
         "$color: blue;\n.note { color: $color; }\n"},
        {"vue", tree_sitter_vue, "document", "template_element",
         "<template><p>Notes</p></template>\n"},
        {"svelte", tree_sitter_svelte, "document", "script_element",
         "<script>let title = \"Notes\";</script>\n<p>{title}</p>\n"},
        {"graphql", tree_sitter_graphql, "source_file", "object_type_definition",
         "type Note { title: String! }\n"},
        {"latex", tree_sitter_latex, "source_file", "section",
         "\\section{Notes}\nA paragraph.\n"},
        {"rst", tree_sitter_rst, "document", "section",
         "Notes\n=====\n\nA paragraph.\n"},
        {"zig", tree_sitter_zig, "source_file", "function_declaration",
         "pub fn total(left: i32, right: i32) i32 { return left + right; }\n"},
        {"elixir", tree_sitter_elixir, "source", "do_block",
         "defmodule Note do\n  def title, do: \"Notes\"\nend\n"},
        {"haskell", tree_sitter_haskell, "haskell", "bind",
         "module Note where\ntitle = \"Notes\"\n"},
        {"ocaml_interface", tree_sitter_ocaml_interface, "compilation_unit", "value_specification",
         "val title : string\n"},
        {"ocaml", tree_sitter_ocaml, "compilation_unit", "value_definition",
         "let title = \"Notes\"\n"},
        {"julia", tree_sitter_julia, "source_file", "function_definition",
         "function total(left, right)\n    left + right\nend\n"},
        {"nix", tree_sitter_nix, "source_code", "attrset_expression",
         "{ title = \"Notes\"; }\n"},
        {"clojure", tree_sitter_clojure, "source", "list_lit",
         "(defn title [] \"Notes\")\n"},
        {"erlang", tree_sitter_erlang, "source_file", "fun_decl",
         "-module(note).\ntitle() -> \"Notes\".\n"},
        {"batch", tree_sitter_batch, "program", "echo_off",
         "@echo off\necho Notes\n"}
    };
    checkGrammarExamples(examples,visit);
}
