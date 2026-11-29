// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

static void structureSymbolChecks() {
    NSString *nested = @"def outer():\n    def inner():\n        return 3\n    return inner()\n\nprint(3)\n";
    NSData *nestedBytes = [nested dataUsingEncoding:NSUTF8StringEncoding];
    NSProgress *progress = [NSProgress progressWithTotalUnitCount:1];
    TTStructureSnapshot *snapshot = [TTStructureSnapshot parseGrammar:@"python" bytes:nestedBytes previous:nil
        prefix:0 suffix:0 progress:progress];
    NSArray<NSValue *> *positions = [snapshot definitionLocationsInBytes:nestedBytes progress:progress];
    bool correct = positions.count == 4;
    if (correct) {
        NSRange outer = positions[1].rangeValue;
        NSRange inner = positions[3].rangeValue;
        correct = [nested substringWithRange:positions[0].rangeValue].length == 5 &&
            [[nested substringWithRange:positions[2].rangeValue] isEqual:@"inner"] &&
            NSLocationInRange([nested rangeOfString:@"return 3"].location, inner) &&
            NSIntersectionRange(outer, inner).length == inner.length &&
            !NSLocationInRange([nested rangeOfString:@"print"].location, outer);
    }
    check(correct, "Path Bar keeps the containing function body and excludes following top-level code");
    NSArray *cases = @[
        @[@"dart", @"class Box {\n  int total(int x) {\n    return x + 1;\n  }\n}\nint cost() {\n  return 20;\n}\n", @[@"total", @"cost"], @[@"return x", @"return 20"]],
        @[@"elixir", @"defmodule Shop do\n  @rate 20\n  def total(x) do\n    x + 1\n  end\nend\n", @[@"total"], @[@"x + 1"]],
        @[@"clojure", @"(ns store)\n(def rate 20)\n(defn price [x]\n  (+ x rate))\n", @[@"price"], @[@"(+ x rate)"]],
        @[@"ocaml", @"let tax = 7\nlet total n =\n  n + tax\nlet cost = fun x ->\n  x * tax\n", @[@"total",@"cost"], @[@"n + tax", @"x * tax"]]
    ];
    for (NSArray *entry in cases) {
        NSString *source = entry[1];
        NSData *data = [source dataUsingEncoding:NSUTF8StringEncoding];
        NSProgress *progress = [NSProgress progressWithTotalUnitCount:1];
        TTStructureSnapshot *tree = [TTStructureSnapshot parseGrammar:entry[0] bytes:data previous:nil prefix:0 suffix:0 progress:progress];
        NSArray<NSValue *> *ranges = [tree definitionLocationsInBytes:data progress:progress];
        NSMutableArray *names = [NSMutableArray array];
        bool inside = true;
        for (NSUInteger i=0; i+1<ranges.count;i+=2) {
            NSString *name=[source substringWithRange:ranges[i].rangeValue];[names addObject:name];
            NSInteger at=[entry[2] indexOfObject:name];
            if (at!=NSNotFound && !NSLocationInRange([source rangeOfString:entry[3][at]].location, ranges[i+1].rangeValue)) inside=false;
        }
        BOOL ok = inside && [entry[2] isEqual:names];
        check(ok, [[NSString stringWithFormat:@"%@ path navigation encloses function bodies and excludes value or module declarations", entry[0]] UTF8String]);
    }
    NSDictionary<NSString *, NSArray *> *samples = @{
        @"batch": @[@":Notes\r\necho :fake\r\ngoto :Notes\r\n:Exit\r\n", @[@":Notes", @":Exit"]],
        @"c": @[@"struct Part { int x; };\nint *make(int *p) { return p; }\nint total(void) { return *make(0); }\n", @[@"Part", @"make", @"total"]],
        @"clojure": @[@"(ns shop)\n(defn total [x] x)\n(def cache {})\n(total cache)\n", @[@"shop", @"total", @"cache"]],
        @"cpp": @[@"namespace lib { struct Part { int total() { return 3; } }; }\nint call() { return lib::Part{}.total(); }\n", @[@"lib", @"Part", @"total", @"call"]],
        @"css": @[@".note, #main { color: blue }\n@media screen { div > a { color: red } }\n", @[@".note, #main", @"div > a"]],
        @"dart": @[@"class Note { int total() { return 3; } }\nint call() => Note().total();\n", @[@"Note", @"total", @"call"]],
        @"diff": @[@"diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-old\n+new\n", @[@"b/a.txt", @"@@ -1 +1 @@"]],
        @"dockerfile": @[@"FROM scratch AS builder\nRUN echo FROM\nFROM builder AS final\n", @[@"builder", @"final"]],
        @"elixir": @[@"defmodule Note do\n  def total(x), do: x\n  defp helper, do: total(3)\nend\n", @[@"Note", @"total", @"helper"]],
        @"erlang": @[@"-module(note).\ntitle() -> other().\nother() -> ok.\n", @[@"note", @"title", @"other"]],
        @"graphql": @[@"type Note { title: String! }\nquery Read { title }\nfragment Preview on Note { title }\n", @[@"Note", @"Read", @"Preview"]],
        @"haskell": @[@"module Note where\nscale x = 2 * x\ntotal = scale 3\n", @[@"Note", @"scale", @"total"]],
        @"hcl": @[@"title = \"notes\"\nservice \"web\" { port = 8 }\n", @[@"title", @"web", @"port"]],
        @"html": @[@"<main><h1>Title</h1><p class=\"ignore\" id=\"sample\" title=\"skip\">Notes</p><h2>More <em>notes</em></h2></main>\n", @[@"sample"]],
        @"ini": @[@"[General]\nname=first\n\n[Second]\nmessage=[decoy]\n", @[@"General", @"Second"]],
        @"json": @[@"{\"title\":\"value\",\"parts\":[{\"label\":\"title\"}],\"two words\":3,\"\":2}", @[@"\"title\"", @"\"parts\"", @"\"label\"", @"\"two words\"", @"\"\""]],
        @"julia": @[@"function total(x)\n  abs(x)\nend\nfunction call()\n  total(3)\nend\n", @[@"total", @"call"]],
        @"latex": @[@"\\section{One two}\n\\subsection{Next}\n\\label{sec:notes}\n", @[@"One two", @"Next", @"sec:notes"]],
        @"lua": @[@"local function total() return 3 end\nfunction box:read() return total() end\n", @[@"total", @"box:read"]],
        @"make": @[@"alpha beta: dep\n\t@echo alpha\n\nfinal: beta\n\t@echo beta\n", @[@"alpha", @"beta", @"final"]],
        @"markdown": @[@"# Road map\n\nParagraph\n\n## Next steps\n\nOlder format\n------------\n\n```\n# not a heading\n```\n", @[@"Road map", @"Next steps", @"Older format"]],
        @"markdown_inline": @[@"See [Notes](a) and [Preview](b).", @[@"Notes", @"Preview"]],
        @"nix": @[@"{ note = \"Notes\"; group.value = 3; }\n", @[@"note", @"group.value"]],
        @"objc": @[@"@interface Note\n- (int)count;\n@end\n@implementation Note\n- (int)count { return 3; }\n@end\n", @[@"Note", @"count", @"Note", @"count"]],
        @"ocaml": @[@"let title = \"Notes\"\nlet total n = n + 1\n", @[@"title", @"total"]],
        @"ocaml_interface": @[@"val title : string\nval total : int -> int\n", @[@"title", @"total"]],
        @"perl": @[@"sub hello { return 2; }\nsub call { return hello(); }\n", @[@"hello", @"call"]],
        @"php": @[@"<?php class Note { function total() { return 3; } } function call() { return (new Note())->total(); }\n", @[@"Note", @"total", @"call"]],
        @"powershell": @[@"function Get-Title { return \"Notes\" }\nfunction Run { Get-Title }\n", @[@"Get-Title", @"Run"]],
        @"r": @[@"total <- function(x) abs(x)\ncall = function() total(3)\n", @[@"total", @"call"]],
        @"rst": @[@"Road map\n========\n\nParagraph.\n\nNext steps\n----------\n\nParagraph.\n", @[@"Road map", @"Next steps"]],
        @"ruby": @[@"module Notes\n  class Box\n    def total; 3; end\n    def self.call; new.total; end\n  end\nend\n", @[@"Notes", @"Box", @"total", @"call"]],
        @"scala": @[@"object Note { def total(): Int = 3 }\nclass Box { def call() = Note.total() }\n", @[@"Note", @"total", @"Box", @"call"]],
        @"scss": @[@"$color: red;\n.note { color: $color; .link { color: white; } }\n", @[@".note", @".link"]],
        @"sql": @[@"CREATE TABLE notes (title TEXT);\nCREATE VIEW summary AS SELECT title FROM notes;\nCREATE TABLE accounts (n INTEGER);\nCREATE FUNCTION total() RETURNS INTEGER AS 'SELECT 1' LANGUAGE SQL;\nCREATE PROCEDURE adjust() LANGUAGE SQL AS 'SELECT 2';\nSELECT total();\n", @[@"notes", @"summary", @"accounts", @"total", @"adjust"]],
        @"svelte": @[@"<script>let title = \"Notes\";</script>\n<h1>Title</h1><p class=\"ignore\" id=\"sample\" title=\"skip\">Notes</p><style>p {color:red}</style>\n", @[@"script", @"sample", @"style"]],
        @"terraform": @[@"resource \"local_file\" \"example\" {\n  content = \"text\"\n}\nvariable \"title\" {\n  default = \"Notes\"\n}\n", @[@"example", @"title"]],
        @"toml": @[@"[store]\nvalue = \"ignore\"\n[[items]]\nvalue = 12\n[store.address]\nvalue = \"place\"\n", @[@"store", @"items", @"store.address"]],
        @"vue": @[@"<template><h1>Title</h1><p class=\"ignore\" id=\"sample\" title=\"skip\">Notes</p></template><script>export default {}</script><style>p{color:red}</style>\n", @[@"template", @"sample", @"script", @"style"]],
        @"xml": @[@"<?xml version=\"1.0\"?>\n<list><entry>one</entry><entry id=\"two\"/></list>\n", @[@"list", @"entry", @"entry"]],
        @"yaml": @[@"title: Notes\nitems:\n  - name: apple\n    value: 4\n? {part: one, code: 42}\n: amount\nsimple: value\n", @[@"title", @"items", @"name", @"value", @"{part: one, code: 42}", @"part", @"code", @"simple"]],
        @"zig": @[@"pub fn total(x: i32) i32 { return x; }\npub fn call() i32 { return total(3); }\n", @[@"total", @"call"]],
        @"bash": @[@"hello() { printf \"%s\" \"fake()\"; }\nhello\n", @[@"hello"]],
        @"python": @[@"class Café:\n    def total(self):\n        return \"def fake()\"\nCafé().total()\n", @[@"Café", @"total"]],
        @"kotlin": @[@"class Note { fun total(): Int = 3 }\nfun caller() = Note().total()\n", @[@"Note", @"total", @"caller"]],
        @"swift": @[@"protocol Note { func total() -> Int }\nstruct Box: Note { func total() -> Int { 3 } }\n", @[@"Note", @"total", @"Box", @"total"]],
        @"go": @[@"package main\ntype Note struct{}\nfunc (n Note) Total() int { return 3 }\nfunc Main() { Note{}.Total() }\n", @[@"Note", @"Total", @"Main"]],
        @"java": @[@"class Note { Note() {} int total() { return 3; } }", @[@"Note", @"Note", @"total"]],
        @"c_sharp": @[@"class Note { public Note() {} public int Total() => 3; }", @[@"Note", @"Note", @"Total"]],
        @"rust": @[@"struct Note;\ntrait Reader { fn total(&self) -> usize; }\nimpl Reader for Note { fn total(&self) -> usize { 3 } }\n", @[@"Note", @"Reader", @"total", @"total"]],
        @"javascript": @[@"class Note { total() { return 3; } }\nconst scale = x => x * 2;\nfunction call() { return scale(new Note().total()); }\n", @[@"Note", @"total", @"scale", @"call"]],
        @"typescript": @[@"interface Row { total(): number }\ntype Amount = number;\nconst scale = (x: number) => x * 2;\n", @[@"Row", @"total", @"Amount", @"scale"]],
        @"tsx": @[@"interface Props { title: string }\nconst Heading = (p: Props) => <h1>{p.title}</h1>;\n", @[@"Props", @"Heading"]],
    };
    for (NSString *grammar in samples) {
        NSData *bytes = [samples[grammar][0] dataUsingEncoding:NSUTF8StringEncoding];
        NSProgress *progress = [NSProgress progressWithTotalUnitCount:1];
        TTStructureSnapshot *tree = [TTStructureSnapshot parseGrammar:grammar bytes:bytes previous:nil prefix:0 suffix:0 progress:progress];
        NSMutableArray *names = [NSMutableArray array];
        for (NSValue *range in [tree definitionNameRangesInBytes:bytes progress:progress]) {
            [names addObject:[[NSString alloc] initWithData:[bytes subdataWithRange:range.rangeValue] encoding:NSUTF8StringEncoding]];
        }
        check([TTStructureSnapshot supportsDefinitionNamesForGrammar:grammar] && [names isEqual:samples[grammar][1]],
              [NSString stringWithFormat:@"%@ navigates to the names of declarations, excluding their uses", grammar].UTF8String);
        [progress cancel];
        check([tree definitionNameRangesInBytes:bytes progress:progress] == nil, "a cancelled symbol query publishes no partial list");
    }
}
