// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

static void structureSymbolChecks() {
    NSDictionary<NSString *, NSArray *> *samples = @{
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
        for (NSValue *range in [tree definitionNameRangesWithProgress:progress]) {
            [names addObject:[[NSString alloc] initWithData:[bytes subdataWithRange:range.rangeValue] encoding:NSUTF8StringEncoding]];
        }
        check([TTStructureSnapshot supportsDefinitionNamesForGrammar:grammar] && [names isEqual:samples[grammar][1]],
              [NSString stringWithFormat:@"%@ navigates to the names of declarations, excluding their uses", grammar].UTF8String);
        [progress cancel];
        check([tree definitionNameRangesWithProgress:progress] == nil, "a cancelled symbol query publishes no partial list");
    }
}
