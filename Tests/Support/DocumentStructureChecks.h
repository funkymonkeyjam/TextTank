// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#import <Foundation/Foundation.h>

// Exercise the framework actually linked by the native check, including on a build
// that predates the document structure API.
@protocol TTStructureCheckInstance
- (NSString *)nodeKindAtByte:(NSUInteger)position;
@end
@protocol TTStructureCheckFactory
+ (id<TTStructureCheckInstance>)parseGrammar:(NSString *)grammar bytes:(NSData *)bytes
                                    previous:(id<TTStructureCheckInstance>)previous prefix:(NSUInteger)prefix
                                      suffix:(NSUInteger)suffix progress:(NSProgress *)progress;
@end

static void documentStructureChecks() {
    Class<TTStructureCheckFactory> factory = (Class<TTStructureCheckFactory>)NSClassFromString(@"TTStructureSnapshot");
    NSData *original = [@"{\"key\":12}" dataUsingEncoding:NSUTF8StringEncoding];
    NSData *updated = [@"{\r\n\"雪\":true}" dataUsingEncoding:NSUTF8StringEncoding];
    NSProgress *progress = [NSProgress progressWithTotalUnitCount:1];
    id<TTStructureCheckInstance> first = [factory parseGrammar:@"json" bytes:original previous:nil prefix:0 suffix:0 progress:progress];
    check([[first nodeKindAtByte:7] isEqualToString:@"number"], "a document structure map locates a JSON number at its UTF-8 byte");
    if (!first) return;
    id<TTStructureCheckInstance> second = [factory parseGrammar:@"json" bytes:updated previous:first prefix:1 suffix:1 progress:progress];
    check([[second nodeKindAtByte:9] isEqualToString:@"true"], "an incremental map recognizes the changed value after CRLF and a multibyte name");
    check([[first nodeKindAtByte:7] isEqualToString:@"number"], "updating a copy preserves the previous structure tree");
    check([second nodeKindAtByte:updated.length] == nil, "an out-of-range position has no syntax node");
    NSData *python = [@"count = 12\n" dataUsingEncoding:NSUTF8StringEncoding];
    id<TTStructureCheckInstance> other = [factory parseGrammar:@"python" bytes:python previous:second prefix:1 suffix:1 progress:progress];
    check([[other nodeKindAtByte:8] isEqualToString:@"integer"], "changing the grammar gives a fresh tree");
    id<TTStructureCheckInstance> fallback = [factory parseGrammar:@"json" bytes:original previous:second
                                                           prefix:NSUIntegerMax suffix:1 progress:progress];
    check([[fallback nodeKindAtByte:7] isEqualToString:@"number"], "an invalid edit range falls back to a full parse");
    [progress cancel];
    check([factory parseGrammar:@"json" bytes:original previous:second prefix:1 suffix:1 progress:progress] == nil,
          "a cancelled structure parse publishes no tree");
    check([factory parseGrammar:@"plain-text" bytes:original previous:nil prefix:0 suffix:0 progress:[NSProgress progressWithTotalUnitCount:1]] == nil,
          "an unsupported grammar does not produce a structure map");
}
