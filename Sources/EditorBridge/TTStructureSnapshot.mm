// SPDX-License-Identifier: GPL-3.0-or-later
#import "TTEditor.h"
#include <algorithm>
#include <utility>
#include <vector>
#include <tree_sitter/api.h>

#define TT_GRAMMAR(name) extern "C" const TSLanguage *tree_sitter_##name();
#include "../Languages/TreeSitter/GrammarList.inc"
#undef TT_GRAMMAR

namespace {
struct Grammar { const char *name; const TSLanguage *(*load)(); };
constexpr Grammar grammars[] = {
#define TT_GRAMMAR(name) {#name, tree_sitter_##name},
#include "../Languages/TreeSitter/GrammarList.inc"
#undef TT_GRAMMAR
};
const TSLanguage *languageFor(NSString *name) {
    for (const auto &entry : grammars) {
        if ([name isEqualToString:@(entry.name)]) return entry.load();
    }
    return nullptr;
}

struct InputBytes { const char *bytes; uint32_t length; };
const char *readInput(void *context, uint32_t position, TSPoint, uint32_t *count) {
    const auto *input = static_cast<const InputBytes *>(context);
    *count = position < input->length ? std::min(4096U, input->length - position) : 0;
    return *count ? input->bytes + position : nullptr;
}
bool isCancelled(TSParseState *state) {
    return [(__bridge NSProgress *)state->payload isCancelled];
}
TSPoint pointAt(const std::vector<uint32_t> &lineStarts, uint32_t offset) {
    auto row = std::upper_bound(lineStarts.begin(), lineStarts.end(), offset) - lineStarts.begin() - 1;
    return {static_cast<uint32_t>(row), offset - lineStarts[row]};
}
}

@implementation TTStructureSnapshot {
    TSTree *_tree;
    std::vector<uint32_t> _lineStarts;
    const TSLanguage *_language;
}

- (instancetype)initWithTree:(TSTree *)tree language:(const TSLanguage *)language length:(uint32_t)length
                       lines:(std::vector<uint32_t> &&)lines {
    if ((self = [super init])) {
        _tree = tree;
        _language = language;
        _byteLength = length;
        _lineStarts = std::move(lines);
    }
    return self;
}
- (void)dealloc { if (_tree) ts_tree_delete(_tree); }

+ (BOOL)supportsGrammar:(NSString *)grammar { return languageFor(grammar) != nullptr; }

+ (instancetype)parseGrammar:(NSString *)grammar bytes:(NSData *)bytes previous:(TTStructureSnapshot *)previous
                      prefix:(NSUInteger)prefix suffix:(NSUInteger)suffix progress:(NSProgress *)progress {
    if (progress.cancelled || bytes.length >= UINT32_MAX) return nil;
    const auto *language = languageFor(grammar);
    if (!language) return nil;
    const uint32_t length = static_cast<uint32_t>(bytes.length);
    InputBytes input{static_cast<const char *>(bytes.bytes), length};
    // Tree-sitter counts UTF-8 bytes and advances a row only on LF, including in a CRLF file.
    std::vector<uint32_t> lines{0};
    for (uint32_t i = 0; i < length; ++i) {
        if ((i & 0xffff) == 0 && progress.cancelled) return nil;
        if (input.bytes[i] == '\n') lines.push_back(i + 1);
    }
    TSParser *parser = ts_parser_new();
    if (!parser || !ts_parser_set_language(parser, language)) {
        if (parser) ts_parser_delete(parser);
        return nil;
    }
    TSTree *base = nullptr;
    if (previous && previous->_language == language) {
        const auto shared = std::min<NSUInteger>(length, previous.byteLength);
        if (prefix <= shared && suffix <= shared - prefix) {
            const auto start = static_cast<uint32_t>(prefix);
            const auto oldEnd = static_cast<uint32_t>(previous.byteLength - suffix);
            const auto newEnd = static_cast<uint32_t>(length - suffix);
            TSInputEdit change{start, oldEnd, newEnd, pointAt(lines, start),
                               pointAt(previous->_lineStarts, oldEnd), pointAt(lines, newEnd)};
            @synchronized (previous) { base = ts_tree_copy(previous->_tree); }
            ts_tree_edit(base, &change);
        }
    }
    TSInput stream{&input, readInput, TSInputEncodingUTF8, nullptr};
    TSParseOptions options{(__bridge void *)progress, isCancelled};
    TSTree *result = ts_parser_parse_with_options(parser, base, stream, options);
    if (base) ts_tree_delete(base);
    ts_parser_delete(parser);
    if (!result) return nil;
    if (progress.cancelled) { ts_tree_delete(result); return nil; }
    return [[self alloc] initWithTree:result language:language length:length lines:std::move(lines)];
}

- (NSString *)nodeKindAtByte:(NSUInteger)position {
    if (position >= _byteLength) return nil;
    @synchronized (self) {
        const auto byte = static_cast<uint32_t>(position);
        TSNode node = ts_node_named_descendant_for_byte_range(ts_tree_root_node(_tree), byte, byte + 1);
        if (ts_node_is_null(node) || byte < ts_node_start_byte(node) || byte >= ts_node_end_byte(node)) return nil;
        return @(ts_node_type(node));
    }
}
@end
