// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#import <Foundation/Foundation.h>

@protocol TTFoldCheckSnapshot <NSObject>
@property(nonatomic, readonly) NSArray<NSValue *> *foldLineRanges;
@end

static void structureFoldChecks(Class<TTStructureCheckFactory> factory) {
    auto ranges = ^NSArray<NSValue *> *(NSString *language, NSString *source) {
        id<TTFoldCheckSnapshot> snapshot = (id<TTFoldCheckSnapshot>)[factory
            parseGrammar:language bytes:[source dataUsingEncoding:NSUTF8StringEncoding]
            previous:nil prefix:0 suffix:0 progress:[NSProgress progressWithTotalUnitCount:1]];
        return [snapshot respondsToSelector:@selector(foldLineRanges)] ? snapshot.foldLineRanges : nil;
    };
    auto lines = [](NSUInteger header, NSUInteger count) {
        return [NSValue valueWithRange:NSMakeRange(header, count)];
    };
    // The public ranges count physical lines from zero and include the header.
    NSString *function = @"int total()\n{\n    if (ready)\n    {\n        return 1;\n    }\n    return 0;\n}\n";
    NSArray *expected = @[lines(0, 8), lines(2, 4)];
    check([ranges(@"cpp", function) isEqual:expected],
          "the function name and nested if each own one fold across a separate opening brace");
    for (NSString *separator in @[@"\r\n", @"\r"]) {
        NSString *converted = [function stringByReplacingOccurrencesOfString:@"\n" withString:separator];
        check([ranges(@"cpp", converted) isEqual:expected], "folds use editor lines with CRLF or bare CR");
    }
    NSString *multiline = @"int\ncount()\n{\n    return 3;\n}\n";
    check([ranges(@"cpp", multiline) isEqual:@[lines(1, 4)]],
          "a declaration with a separate return type folds at the function name");
    NSString *python = @"def outer():\n    if ready:\n        first()\n        second()\n";
    check([ranges(@"python", python) isEqual:@[lines(0, 4), lines(1, 3)]],
          "a nested Python statement keeps its fold even when it ends with its parent");
    NSString *json = @"{\n  \"雪\": [\n    3\n  ]\n}\n";
    check([ranges(@"json", json) isEqual:@[lines(0, 5), lines(1, 3)]],
          "multiline data folds include the closing delimiter and ignore the trailing blank line");
    NSString *neighbors = @"[\n  [\n    1\n  ], [\n    2\n  ]\n]\n";
    check([ranges(@"json", neighbors) isEqual:@[lines(0, 7), lines(1, 2), lines(3, 3)]],
          "adjacent siblings leave their shared closing and opening line visible from either fold");
    NSString *swift = @"func total() -> Int\n{\n    let n = 2\n    return n + 1\n}\n";
    check([ranges(@"swift", swift) isEqual:@[lines(0, 5)]],
          "the Swift function owns its brace and the list of statements in the body");
    NSString *bash = @"total()\n{\n    echo 3\n}\n";
    check([ranges(@"bash", bash) isEqual:@[lines(0, 4)]], "a shell function has one header beside its name");
    check([ranges(@"json", @"{\"one\": 1}\n") isEqual:@[]], "a one-line value has no fold arrow");
}
