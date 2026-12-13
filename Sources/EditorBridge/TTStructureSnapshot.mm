// SPDX-License-Identifier: GPL-3.0-or-later
#import "TTEditor.h"
#include "ILexer.h"
#include "Scintilla.h"
#include <algorithm>
#include <array>
#include "SciLexer.h"
#include <cstring>
#include <string_view>
#include <tuple>
#include <utility>
#include <vector>
#include <tree_sitter/api.h>

#define TT_GRAMMAR(name) extern "C" const TSLanguage *tree_sitter_##name();
#include "../Languages/TreeSitter/GrammarList.inc"
#undef TT_GRAMMAR

#include "TTStructureHighlights.h"

namespace {
struct Grammar { const char *name; const TSLanguage *(*load)(); };
constexpr Grammar grammars[] = {
#define TT_GRAMMAR(name) {#name, tree_sitter_##name},
#include "../Languages/TreeSitter/GrammarList.inc"
#undef TT_GRAMMAR
};
#include "TTDefinitionQueries.inc"

// Some languages give a callable and a non-callable binding the same outer node,
// or put the body beside the signature. Keep the Function List's name inventory intact.
uint32_t callableEnd(const TSLanguage *language, TSNode scope) {
    if (language == tree_sitter_dart()) {
        TSNode signature = scope;
        TSNode parent = ts_node_parent(scope);
        if (!ts_node_is_null(parent) && std::string_view(ts_node_type(parent)) == "method_signature") signature = parent;
        TSNode body = ts_node_next_named_sibling(signature);
        if (!ts_node_is_null(body) && std::string_view(ts_node_type(body)) == "function_body") return ts_node_end_byte(body);
    }
    if (language == tree_sitter_ocaml()) {
        TSNode body = ts_node_child_by_field_name(scope, "body", 4);
        if (!ts_node_is_null(body)) {
            auto kind = std::string_view(ts_node_type(body));
            if (kind == "fun_expression" || kind == "function_expression") return ts_node_end_byte(scope);
        }
        for (uint32_t index = 0; index < ts_node_named_child_count(scope); ++index) {
            if (std::string_view(ts_node_type(ts_node_named_child(scope, index))) == "parameter") return ts_node_end_byte(scope);
        }
        return 0;
    }
    return ts_node_end_byte(scope);
}

// Tree-sitter reports predicates for each pattern. Literal comparisons distinguish
// definitions from ordinary calls in Elixir and Clojure, and HTML IDs from other attributes.
std::string_view queryString(const TSQuery *query, uint32_t id) {
    uint32_t length;
    const char *bytes = ts_query_string_value_for_id(query, id, &length);
    return {bytes, length};
}

bool acceptsSymbolMatch(const TSQuery *query, const TSQueryMatch &match, NSData *source) {
    uint32_t count;
    const auto *steps = ts_query_predicates_for_pattern(query, match.pattern_index, &count);
    if (!count) return true;
    if (!source) return false;
    uint32_t i = 0;
    while (i < count) {
        if (steps[i].type != TSQueryPredicateStepTypeString) return false;
        auto operation = queryString(query, steps[i++].value_id);
        if (operation != "eq?" && operation != "any-of?") return false;
        if (i >= count || steps[i].type != TSQueryPredicateStepTypeCapture) return false;
        auto captureId = steps[i++].value_id;
        std::string_view actual;
        bool found = false;
        for (uint16_t j = 0; j < match.capture_count; ++j) {
            if (match.captures[j].index != captureId) continue;
            TSNode node = match.captures[j].node;
            auto start = ts_node_start_byte(node), end = ts_node_end_byte(node);
            if (end > source.length || end <= start) return false;
            actual = {static_cast<const char *>(source.bytes) + start, end - start};
            found = true;
            break;
        }
        if (!found) return false;
        bool accepted = false;
        while (i < count && steps[i].type == TSQueryPredicateStepTypeString) {
            const auto allowed = queryString(query, steps[i++].value_id);
            if (allowed == actual) accepted = true;
        }
        if (!accepted || i >= count || steps[i++].type != TSQueryPredicateStepTypeDone) return false;
    }
    return true;
}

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
// Captures from tree-sitter-json 0.24.8, queries/highlights.scm (MIT).
// Each layer contains disjoint syntax nodes. Later, more specific captures win.
struct HighlightRun { uint32_t start, end; unsigned char style; };
using JSONHighlights = std::array<std::vector<HighlightRun>, 3>;
JSONHighlights jsonHighlights(TSTree *tree, InputBytes input, NSProgress *progress) {
    static constexpr char rules[] = R"query((pair
  key: (_) @string.special.key)

(string) @string

(number) @number

[
  (null)
  (true)
  (false)
] @constant.builtin

(escape_sequence) @escape

(comment) @comment
)query";
    static const TSQuery *query = [] {
        uint32_t offset; TSQueryError error;
        return ts_query_new(tree_sitter_json(), rules, sizeof(rules) - 1, &offset, &error);
    }();
    JSONHighlights layers;
    if (!query || progress.cancelled) return layers;
    TSQueryCursor *cursor = ts_query_cursor_new();
    ts_query_cursor_set_match_limit(cursor, 10000);
    TSQueryCursorOptions options{(__bridge void *)progress, [](TSQueryCursorState *state) {
        return (bool)[(__bridge NSProgress *)state->payload isCancelled];
    }};
    ts_query_cursor_exec_with_options(cursor, query, ts_tree_root_node(tree), &options);
    TSQueryMatch match; uint32_t captureIndex; size_t count = 0;
    while (!progress.cancelled && count < 100000 && ts_query_cursor_next_capture(cursor, &match, &captureIndex)) {
        const auto capture = match.captures[captureIndex];
        const auto start = ts_node_start_byte(capture.node), end = ts_node_end_byte(capture.node);
        if (start >= end || end > input.length || ts_node_has_error(capture.node)) continue;
        uint32_t size;
        const char *identifier = ts_query_capture_name_for_id(query, capture.index, &size);
        const std::string_view name(identifier, size);
        unsigned char style; size_t layer = 0;
        if (name == "string") style = SCE_JSON_STRING;
        else if (name == "string.special.key") { style = SCE_JSON_PROPERTYNAME; layer = 1; }
        else if (name == "escape") { style = SCE_JSON_ESCAPESEQUENCE; layer = 2; }
        else if (name == "number") style = SCE_JSON_NUMBER;
        else if (name == "constant.builtin") style = SCE_JSON_KEYWORD;
        else if (name == "comment") style = end - start > 1 && input.bytes[start+1] == '*' ?
            SCE_JSON_BLOCKCOMMENT : SCE_JSON_LINECOMMENT;
        else continue;
        layers[layer].push_back({start, end, style});
        ++count;
    }
    const bool complete = count < 100000 && !progress.cancelled && !ts_query_cursor_did_exceed_match_limit(cursor);
    ts_query_cursor_delete(cursor);
    return complete ? std::move(layers) : JSONHighlights{};
}
struct FoldLevelRun { NSUInteger start; int level; };
struct FoldLines { uint32_t header; uint32_t last; };

// A C-family function can carry its name inside several declarators, including
// a pointer or a qualified name. Its return type can occupy a different line.
uint32_t foldStart(TSNode node) {
    const char *kind = ts_node_type(node);
    if (!strstr(kind, "function") && !strstr(kind, "method") && !strstr(kind, "constructor"))
        return ts_node_start_byte(node);
    TSNode name = ts_node_child_by_field_name(node, "name", 4);
    if (!ts_node_is_null(name)) return ts_node_start_byte(name);
    TSNode declarator = ts_node_child_by_field_name(node, "declarator", 10);
    while (!ts_node_is_null(declarator)) {
        TSNode nested = ts_node_child_by_field_name(declarator, "declarator", 10);
        if (ts_node_is_null(nested)) {
            name = ts_node_child_by_field_name(declarator, "name", 4);
            return ts_node_start_byte(ts_node_is_null(name) ? declarator : name);
        }
        declarator = nested;
    }
    return ts_node_start_byte(node);
}

// Fold a declaration or control statement together with its body. A nested
// statement can end on its parent's last line and still needs its own arrow.
bool isBodyWrapper(TSTreeCursor *cursor, TSNode node) {
    const char *field = ts_tree_cursor_current_field_name(cursor);
    const char *kind = ts_node_type(node);
    if (!strcmp(kind, "function_body") || !strcmp(kind, "class_body")) return true;
    if (strcmp(kind, "block") && strcmp(kind, "compound_statement") && strcmp(kind, "declaration_list") &&
        strcmp(kind, "statement_block") && !strstr(kind, "_body") && !strstr(kind, "_block"))
        return false;
    if (field) return !strcmp(field, "body") || !strcmp(field, "consequence") || !strcmp(field, "alternative");
    // Some grammars place an unlabelled block directly inside a function_body.
    TSNode parent = ts_node_parent(node);
    return !ts_node_is_null(parent) && !strcmp(ts_node_type(parent), "function_body");
}

NSArray<NSValue *> *collectFolds(TSTree *tree, const InputBytes &input,
                                const std::vector<uint32_t> &lines, NSProgress *progress) {
    std::vector<FoldLines> ranges;
    TSTreeCursor cursor = ts_tree_cursor_new(ts_tree_root_node(tree));
    bool more = ts_tree_cursor_goto_first_child(&cursor);
    std::vector<uint32_t> parentEnds;
    size_t visited = 0;
    while (more) {
        if ((visited++ & 0xff) == 0 && progress.cancelled) break;
        TSNode node = ts_tree_cursor_current_node(&cursor);
        uint32_t start = ts_node_start_byte(node), end = ts_node_end_byte(node);
        while (end > start && (input.bytes[end - 1] == '\r' || input.bytes[end - 1] == '\n')) {
            if ((end & 0xffff) == 0 && progress.cancelled) break;
            --end;
        }
        if (end > start) {
            const uint32_t first = pointAt(lines, start).row;
            const uint32_t last = pointAt(lines, end - 1).row;
            if (first < last) {
                const char *kind = ts_node_type(node);
                const bool list = !strcmp(kind, "statements") || !strcmp(kind, "statement_list");
                const bool covered = !parentEnds.empty() && parentEnds.back() == last && isBodyWrapper(&cursor, node);
                if (ts_node_is_named(node) && !ts_node_is_error(node) && !covered && !list) {
                    const uint32_t header = pointAt(lines, foldStart(node)).row;
                    if (header < last) ranges.push_back({header, last});
                }
                if (ts_tree_cursor_goto_first_child(&cursor)) {
                    parentEnds.push_back(last);
                    continue;
                }
            }
        }
        more = ts_tree_cursor_goto_next_sibling(&cursor);
        while (!more && !parentEnds.empty()) {
            ts_tree_cursor_goto_parent(&cursor);
            parentEnds.pop_back();
            more = ts_tree_cursor_goto_next_sibling(&cursor);
        }
    }
    ts_tree_cursor_delete(&cursor);
    if (progress.cancelled) return nil;
    std::sort(ranges.begin(), ranges.end(), [](const FoldLines &a, const FoldLines &b) {
        return a.header != b.header ? a.header < b.header : a.last > b.last;
    });
    // Syntax siblings may share a physical line ("], ["). Reserve that line
    // for the next header so the first fold cannot hide the second arrow.
    std::vector<size_t> active;
    uint32_t previousHeader = UINT32_MAX;
    for (size_t i = 0; i < ranges.size(); ++i) {
        if (progress.cancelled) return nil;
        auto &range = ranges[i];
        if (range.header == previousHeader) {
            range.last = range.header;
            continue;
        }
        previousHeader = range.header;
        while (!active.empty()) {
            auto &earlier = ranges[active.back()];
            if (earlier.last >= range.last) break;
            if (earlier.last >= range.header) earlier.last = range.header - 1;
            active.pop_back();
        }
        active.push_back(i);
    }
    NSMutableArray<NSValue *> *values = [NSMutableArray array];
    for (const auto &range : ranges) {
        if (progress.cancelled) return nil;
        if (range.header < range.last)
            [values addObject:[NSValue valueWithRange:NSMakeRange(range.header, range.last - range.header + 1)]];
    }
    return [values copy];
}
}

@implementation TTStructureSnapshot {
    TSTree *_tree;
    std::vector<uint32_t> _lineStarts;
    const TSLanguage *_language;
    std::vector<FoldLevelRun> _foldLevels;
    JSONHighlights _jsonHighlights;
    std::vector<TTHighlight::Span> _colorSpans;
}

- (instancetype)initWithTree:(TSTree *)tree language:(const TSLanguage *)language length:(uint32_t)length
                       lines:(std::vector<uint32_t> &&)lines folds:(NSArray<NSValue *> *)folds progress:(NSProgress *)progress {
    if ((self = [super init])) {
        _tree = tree;
        _language = language;
        _byteLength = length;
        _foldLineRanges = folds;
        std::vector<NSUInteger> ends;
        auto emit = [&](NSUInteger line, bool header) {
            constexpr size_t maxDepth = SC_FOLDLEVELNUMBERMASK - SC_FOLDLEVELBASE;
            const int depth = static_cast<int>(std::min(ends.size(), maxDepth));
            const int level = SC_FOLDLEVELBASE + depth + (header && ends.size() < maxDepth ? SC_FOLDLEVELHEADERFLAG : 0);
            if (!_foldLevels.empty() && _foldLevels.back().start == line) _foldLevels.pop_back();
            if (_foldLevels.empty() || _foldLevels.back().level != level) _foldLevels.push_back({line, level});
        };
        for (NSValue *value in folds) {
            if (progress.cancelled) return nil;
            NSRange range = value.rangeValue;
            while (!ends.empty() && ends.back() <= range.location) {
                const NSUInteger end = ends.back();
                ends.pop_back();
                emit(end, false);
            }
            emit(range.location, true);
            ends.push_back(NSMaxRange(range));
            emit(range.location + 1, false);
        }
        while (!ends.empty()) {
            const NSUInteger end = ends.back();
            ends.pop_back();
            emit(end, false);
        }
        _lineStarts = std::move(lines);
    }
    return self;
}
- (void)applyJSONColorsTo:(Scintilla::IDocument *)doc from:(Sci_PositionU)start through:(Sci_PositionU)end {
    if (self.byteLength != (NSUInteger)doc->Length() || end > self.byteLength || end <= start) return;
    for (const auto &runs : _jsonHighlights) {
        auto run = std::lower_bound(runs.begin(), runs.end(), start,
            [](const auto &item, Sci_PositionU pos) { return item.end <= pos; });
        for (; run != runs.end() && run->start < end; ++run) {
            const auto left = std::max<Sci_PositionU>(start,run->start), right = std::min<Sci_PositionU>(end,run->end);
            // Lexilla recognizes JSON-LD keywords and links within a string. Retain those
            // narrower categories; their colors and font settings belong to the user.
            auto first = left;
            for (auto pos = left; pos < right; ++pos) {
                const auto style = doc->StyleAt(pos);
                if (style != SCE_JSON_URI && style != SCE_JSON_COMPACTIRI && style != SCE_JSON_LDKEYWORD) continue;
                if (first < pos) { doc->StartStyling(first); doc->SetStyleFor(pos-first,run->style); }
                first = pos+1;
            }
            if (first < right) { doc->StartStyling(first); doc->SetStyleFor(right-first,run->style); }
        }
    }
}
// Only the display copy of the style bytes is changed. A profile's more specific native
// style (including explicit color and font choices) survives when appropriate.
- (void)displayColorsAt:(uintptr_t)start count:(uintptr_t)length into:(unsigned char *)styles
                 mapped:(NSDictionary<NSString *,NSNumber *> *)mapped
             categories:(NSDictionary<NSNumber *,NSString *> *)categories
              protected:(NSIndexSet *)protectedStyles {
    if (!styles || start > self.byteLength || length > self.byteLength - start) return;
    const auto end = start+length;
    auto run = std::lower_bound(_colorSpans.begin(),_colorSpans.end(),start,
        [](const auto &span,uintptr_t pos){ return span.end<=pos; });
    for (; run!=_colorSpans.end() && run->start<end; ++run) {
        NSString *category = @(run->category.c_str());
        NSNumber *style = mapped[category];
        if (!style) continue;
        const auto left = std::max<uintptr_t>(run->start,start)-start;
        const auto right = std::min<uintptr_t>(run->end,end)-start;
        for (auto i=left; i<right; ++i) {
            const unsigned char original = styles[i];
            if (![protectedStyles containsIndex:original] && ![categories[@(original)] isEqual:category])
                styles[i] = style.unsignedCharValue;
        }
    }
}
- (void)dealloc { if (_tree) ts_tree_delete(_tree); }

+ (BOOL)supportsDefinitionNamesForGrammar:(NSString *)grammar {
    return symbolQueryFor(languageFor(grammar)) != nullptr;
}
- (NSArray<NSValue *> *)definitionNameRangesWithProgress:(NSProgress *)progress {
    return [self definitionNameRangesInBytes:nil progress:progress];
}
- (NSArray<NSValue *> *)definitionNameRangesInBytes:(NSData *)bytes progress:(NSProgress *)progress {
    return [self queryDefinitionRanges:bytes progress:progress includeScope:NO];
}
- (NSArray<NSValue *> *)definitionLocationsInBytes:(NSData *)bytes progress:(NSProgress *)progress {
    return [self queryDefinitionRanges:bytes progress:progress includeScope:YES];
}
// DS-97, DS-100, DS-107. A highlight can classify discarded identifiers or doc
// strings as comments. Only accept explicit syntax nodes in a complete parse.
- (nullable NSArray<NSValue *> *)proofreadingCommentsWithProgress:(NSProgress *)progress {
    if (progress.cancelled) return nil;
    TSTree *tree;
    @synchronized (self) { tree = ts_tree_copy(_tree); }
    if (!tree) return nil;
    const auto root = ts_tree_root_node(tree);
    if (ts_node_has_error(root) || ts_node_descendant_count(root) > 100000) {
        ts_tree_delete(tree);
        return nil;
    }
    TSTreeCursor cursor = ts_tree_cursor_new(root);
    NSMutableArray<NSValue *> *ranges = [NSMutableArray array];
    uint32_t depth = 0, previousEnd = 0;
    bool complete = false;
    for (size_t visited = 0; ; ++visited) {
        if ((visited & 0xff) == 0 && progress.cancelled) break;
        const auto node = ts_tree_cursor_current_node(&cursor);
        const std::string_view kind(ts_node_type(node));
        if (ts_node_is_named(node) && (kind == "comment" || kind == "line_comment" ||
                                       kind == "block_comment" || kind == "multiline_comment")) {
            const auto start = ts_node_start_byte(node), end = ts_node_end_byte(node);
            if (start < previousEnd || end <= start || end > _byteLength || ranges.count >= 4096) break;
            [ranges addObject:[NSValue valueWithRange:NSMakeRange(start, end - start)]];
            previousEnd = end;
            // An outer comment already includes its delimiters and any nested comments.
        } else if (ts_tree_cursor_goto_first_child(&cursor)) {
            if (++depth > 512) break;
            continue;
        }
        while (depth && !ts_tree_cursor_goto_next_sibling(&cursor)) {
            ts_tree_cursor_goto_parent(&cursor);
            --depth;
        }
        if (!depth) { complete = true; break; }
    }
    ts_tree_cursor_delete(&cursor);
    ts_tree_delete(tree);
    return complete && !progress.cancelled ? [ranges copy] : nil;
}
- (NSArray<NSValue *> *)queryDefinitionRanges:(NSData *)bytes progress:(NSProgress *)progress includeScope:(BOOL)includeScope {
    if (bytes && bytes.length != self.byteLength) return nil;
    const char *rules = symbolQueryFor(_language);
    if (!rules || progress.cancelled) return nil;
    uint32_t offset;
    TSQueryError error;
    TSQuery *query = ts_query_new(_language, rules, static_cast<uint32_t>(strlen(rules)), &offset, &error);
    if (!query) return nil;
    TSTree *tree;
    @synchronized (self) { tree = ts_tree_copy(_tree); }
    TSQueryCursor *cursor = ts_query_cursor_new();
    ts_query_cursor_set_match_limit(cursor, 10000);
    TSQueryCursorOptions options{(__bridge void *)progress, [](TSQueryCursorState *state) {
        return (bool)[(__bridge NSProgress *)state->payload isCancelled];
    }};
    ts_query_cursor_exec_with_options(cursor, query, ts_tree_root_node(tree), &options);
    std::vector<std::tuple<uint32_t, uint32_t, uint32_t, uint32_t>> ranges;
    TSQueryMatch match;
    while (!progress.cancelled && ranges.size() <= 10000 && ts_query_cursor_next_match(cursor, &match)) {
        if (!acceptsSymbolMatch(query, match, bytes)) continue;
        TSNode scope{};
        uint32_t scopeEnd = 0;
        if (includeScope) {
            for (uint16_t i = 0; i < match.capture_count; ++i) {
                uint32_t size;
                const char *id = ts_query_capture_name_for_id(query, match.captures[i].index, &size);
                if (std::string_view(id, size) == "scope") { scope = match.captures[i].node; break; }
            }
            if (ts_node_is_null(scope)) continue;
            scopeEnd = callableEnd(_language, scope);
            if (!scopeEnd) continue;
        }
        for (uint16_t i = 0; i < match.capture_count; ++i) {
            const auto capture = match.captures[i];
            uint32_t length;
            const char *identifier = ts_query_capture_name_for_id(query, capture.index, &length);
            if (std::string_view(identifier, length) != "name") continue;
            auto start = ts_node_start_byte(capture.node), end = ts_node_end_byte(capture.node);
            if (end > start && !ts_node_has_error(capture.node)) ranges.emplace_back(start, end,
                includeScope ? ts_node_start_byte(scope) : start, includeScope ? scopeEnd : end);
        }
    }
    const bool truncated = ranges.size() > 10000 || ts_query_cursor_did_exceed_match_limit(cursor);
    ts_query_cursor_delete(cursor);
    ts_tree_delete(tree);
    ts_query_delete(query);
    if (progress.cancelled || truncated) return nil;
    std::sort(ranges.begin(), ranges.end());
    ranges.erase(std::unique(ranges.begin(), ranges.end()), ranges.end());
    NSMutableArray *result = [NSMutableArray arrayWithCapacity:ranges.size()];
    for (const auto &[start, end, outerStart, outerEnd] : ranges) {
        if (progress.cancelled) return nil;
        [result addObject:[NSValue valueWithRange:NSMakeRange(start, end - start)]];
        if (includeScope) [result addObject:[NSValue valueWithRange:NSMakeRange(outerStart, outerEnd - outerStart)]];
    }
    return result;
}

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
    std::vector<uint32_t> editorLines;
    for (uint32_t i = 0; i < length; ++i) {
        if ((i & 0xffff) == 0 && progress.cancelled) return nil;
        if (input.bytes[i] == '\r' && (i + 1 == length || input.bytes[i + 1] != '\n')) {
            if (editorLines.empty()) editorLines = lines;
            editorLines.push_back(i + 1);
        }
        if (input.bytes[i] == '\n') {
            lines.push_back(i + 1);
            if (!editorLines.empty()) editorLines.push_back(i + 1);
        }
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
    NSArray *folds = collectFolds(result, input, editorLines.empty() ? lines : editorLines, progress);
    if (!folds || progress.cancelled) { ts_tree_delete(result); return nil; }
    TTStructureSnapshot *snapshot = [[self alloc] initWithTree:result language:language length:length lines:std::move(lines) folds:folds progress:progress];
    if (snapshot && language == tree_sitter_json()) snapshot->_jsonHighlights = jsonHighlights(result, input, progress);
    if (snapshot && language != tree_sitter_json()) {
        snapshot->_colorSpans = TTHighlight::spans(result,{input.bytes ? input.bytes : "",length},progress);
    }
    return progress.cancelled ? nil : snapshot;
}

- (void)applyFoldLevelsTo:(Scintilla::IDocument *)document from:(Sci_Position)first through:(Sci_Position)last {
    auto next = std::upper_bound(_foldLevels.begin(), _foldLevels.end(), static_cast<NSUInteger>(first),
        [](NSUInteger line, const FoldLevelRun &run) { return line < run.start; });
    int level = next == _foldLevels.begin() ? SC_FOLDLEVELBASE : (next - 1)->level;
    for (Sci_Position line = first; line <= last; ++line) {
        if (next != _foldLevels.end() && next->start == static_cast<NSUInteger>(line)) level = (next++)->level;
        if (document->GetLevel(line) != level) document->SetLevel(line, level);
    }
}

// The caller uses UTF-8 byte offsets and strictly grows each step. Wrappers spanning
// the same bytes as their child do not introduce a duplicate selection.
- (NSRange)enclosingBytesFrom:(NSUInteger)start to:(NSUInteger)end {
    if (end < start || end > _byteLength || !_byteLength) return NSMakeRange(NSNotFound, 0);
    @synchronized (self) {
        const uint32_t first = static_cast<uint32_t>(std::min(start, _byteLength - 1));
        const uint32_t limit = std::max(first + 1, static_cast<uint32_t>(end));
        TSNode node = ts_node_named_descendant_for_byte_range(ts_tree_root_node(_tree), first, limit);
        while (!ts_node_is_null(node)) {
            const uint32_t left = ts_node_start_byte(node), right = ts_node_end_byte(node);
            if (!ts_node_is_error(node) && left <= start && right >= end && (left < start || right > end))
                return NSMakeRange(left, right - left);
            node = ts_node_parent(node);
        }
    }
    return NSMakeRange(NSNotFound, 0);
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
