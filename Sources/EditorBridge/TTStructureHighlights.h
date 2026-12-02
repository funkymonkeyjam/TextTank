// SPDX-License-Identifier: GPL-3.0-or-later
// Queried on the parser worker. Spans use UTF-8 byte offsets in that immutable revision.
#pragma once
#import <Foundation/Foundation.h>
#include <algorithm>
#include <charconv>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <string_view>
#include <tuple>
#include <vector>
#include <tree_sitter/api.h>

namespace TTHighlight {
#include "TTHighlightQueries.inc"

struct Span { uint32_t start, end; std::string category; };
inline std::string_view category(std::string_view name) {
    auto base = name.substr(0, name.find('.'));
    if (name == "string.special.key" || name == "variable.member" || name == "markup.link" ||
        name == "text.reference" || name == "string.special.uri") return "property";
    if (name == "tag.attribute") return "attribute";
    if (name == "string.regex" || name == "string.escape" || base == "escape") return "escape";
    if (name == "keyword.directive" || base == "preproc" || base == "include" ||
        name == "constant.macro" || name == "function.macro") return "directive";
    if (base == "comment") return "comment";
    if (base == "string" || base == "character" || name == "markup.raw" || name == "text.literal") return "string";
    if (base == "tag" || base == "attribute" || base == "keyword" || base == "error") return base;
    if (base == "property" || base == "field" || base == "label") return "property";
    if (base == "type" || base == "namespace" || base == "module" || base == "constructor") return "type";
    if (base == "function" || base == "method") return "function";
    if (base == "boolean" || base == "number" || base == "float" || base == "constant" ||
        name == "identifier.constant") return "number";
    if (base == "variable" || base == "parameter" || name == "identifier.parameter") return "variable";
    if (base == "operator" || base == "delimiter" || base == "punctuation") return "operator";
    if (base == "repeat" || base == "conditional" || base == "exception" ||
        name.find("markup.heading") == 0 || name == "text.title") return "keyword";
    if (name == "text.danger") return "error";
    return {};
}

struct Query {
    TSQuery *compiled = nullptr;
    explicit Query(const TSLanguage *language) {
        const auto rules = sourceForHighlightQuery(language);
        uint32_t offset = 0;
        TSQueryError error;
        compiled = ts_query_new(language, rules.data(), static_cast<uint32_t>(rules.size()), &offset, &error);
    }
    ~Query() { if (compiled) ts_query_delete(compiled); }
    Query(const Query &) = delete;
};
inline const TSQuery *queryFor(const TSLanguage *language) {
    static std::mutex lock;
    static std::map<const TSLanguage *, std::unique_ptr<Query>> queries;
    std::lock_guard<std::mutex> guard(lock);
    auto &entry = queries[language];
    if (!entry) entry = std::make_unique<Query>(language);
    return entry->compiled;
}

inline std::string_view literal(const TSQuery *q, uint32_t id) {
    uint32_t size;
    auto bytes = ts_query_string_value_for_id(q, id, &size);
    return {bytes, size};
}
inline TSNode capturedNode(const TSQueryMatch &m, uint32_t id) {
    for (uint16_t j = 0; j < m.capture_count; ++j)
        if (m.captures[j].index == id) return m.captures[j].node;
    return {};
}
inline std::string_view nodeText(TSNode node, std::string_view source) {
    auto start = ts_node_start_byte(node), end = ts_node_end_byte(node);
    if (start > end || end > source.size()) return {};
    return source.substr(start, end-start);
}
inline NSString *string(std::string_view v) {
    return [[NSString alloc] initWithBytes:v.data() length:v.size() encoding:NSUTF8StringEncoding];
}
// A bounded candidate string avoids spending unbounded time in a regular expression.
// The only Lua patterns in these pinned inputs use anchors and ordinary character classes.
inline bool matches(std::string_view text, std::string_view pattern,
                    NSMutableDictionary<NSString *,NSRegularExpression *> *expressions) {
    if (text.size() > 8192) return false;
    NSString *key = string(pattern), *value = string(text);
    if (!key || !value) return false;
    NSRegularExpression *expression = expressions[key];
    if (!expression) {
        expression = [NSRegularExpression regularExpressionWithPattern:key options:0 error:nil];
        if (!expression) return false;
        expressions[key] = expression;
    }
    return [expression firstMatchInString:value options:0 range:NSMakeRange(0,value.length)] != nil;
}
inline bool accepts(const TSQuery *q, const TSQueryMatch &m, std::string_view source, int &priority,
                    NSMutableDictionary<NSString *,NSRegularExpression *> *expressions) {
    uint32_t length;
    const auto *steps = ts_query_predicates_for_pattern(q, m.pattern_index, &length);
    for (uint32_t i = 0; i < length;) {
        if (steps[i].type != TSQueryPredicateStepTypeString) return false;
        const auto op = literal(q, steps[i++].value_id);
        const auto first = i;
        while (i < length && steps[i].type != TSQueryPredicateStepTypeDone) ++i;
        if (i == length) return false;
        const auto last = i++;
        if (op == "set!") {
            if (last-first == 2 && steps[first].type == TSQueryPredicateStepTypeString &&
                literal(q, steps[first].value_id) == "priority" && steps[first+1].type == TSQueryPredicateStepTypeString) {
                const auto raw = literal(q, steps[first+1].value_id);
                if (std::from_chars(raw.data(), raw.data()+raw.size(), priority).ec != std::errc{}) return false;
            }
            continue;
        }
        // A local binding's scope cannot be inferred from a highlight match alone.
        // Leave that particular ambiguous capture to the native language profile.
        if (last-first < 2 || steps[first].type != TSQueryPredicateStepTypeCapture) return false;
        TSNode node = capturedNode(m, steps[first].value_id);
        if (ts_node_is_null(node)) return false;
        const auto actual = nodeText(node,source);
        bool accepted = false;
        for (uint32_t j=first+1; j<last; ++j) {
            std::string_view value;
            if (steps[j].type == TSQueryPredicateStepTypeCapture) {
                auto other = capturedNode(m, steps[j].value_id);
                if (ts_node_is_null(other)) return false;
                value = nodeText(other, source);
            } else value = literal(q, steps[j].value_id);
            if (op == "eq?" || op == "any-of?") accepted |= value == actual;
            else if (op == "match?" || op == "lua-match?") accepted |= matches(actual,value,expressions);
            else if (op == "has-ancestor?") {
                for (auto ancestor=ts_node_parent(node); !ts_node_is_null(ancestor); ancestor=ts_node_parent(ancestor))
                    if (value == ts_node_type(ancestor)) { accepted = true; break; }
            } else return false;
        }
        if (!accepted) return false;
    }
    return true;
}
struct Capture { uint32_t start, end, order; int priority; std::string_view type; };
inline std::vector<Span> spans(TSTree *tree, std::string_view text, NSProgress *progress) {
    const auto *q = queryFor(ts_tree_language(tree));
    if (!q || progress.cancelled) return {};
    auto *cursor = ts_query_cursor_new();
    ts_query_cursor_set_match_limit(cursor,10000);
    TSQueryCursorOptions options{(__bridge void *)progress, [](TSQueryCursorState *s){
        return (bool)[(__bridge NSProgress *)s->payload isCancelled]; }};
    ts_query_cursor_exec_with_options(cursor,q,ts_tree_root_node(tree),&options);
    auto *expressions = [NSMutableDictionary<NSString *,NSRegularExpression *> dictionary];
    std::vector<Capture> captures;
    TSQueryMatch match;
    size_t visited = 0;
    while (!progress.cancelled && visited < 100000 && ts_query_cursor_next_match(cursor,&match)) {
        visited += std::max<unsigned>(1,match.capture_count);
        int priority = 100;
        if (!accepts(q,match,text,priority,expressions)) continue;
        for (uint16_t j = 0; j < match.capture_count; ++j) {
            const auto &c = match.captures[j];
            if (ts_node_has_error(c.node)) continue;
            uint32_t size;
            const char *name = ts_query_capture_name_for_id(q,c.index,&size);
            auto type = category({name,size});
            auto start = ts_node_start_byte(c.node), end = ts_node_end_byte(c.node);
            if (!type.empty() && start < end && end <= text.size())
                captures.push_back({start,end,match.pattern_index,priority,type});
        }
    }
    const bool complete = visited < 100000 && !ts_query_cursor_did_exceed_match_limit(cursor);
    ts_query_cursor_delete(cursor);
    if (!complete || progress.cancelled) return {};
    // Sweep capture boundaries once. Prefer explicit priorities, then the narrower node;
    // for the same node, later patterns refine earlier general patterns.
    struct Boundary {uint32_t offset; size_t capture; bool opening;};
    std::vector<Boundary> edges;
    for (size_t j=0;j<captures.size();++j) {
        edges.push_back({captures[j].start,j,true});
        edges.push_back({captures[j].end,j,false});
    }
    std::sort(edges.begin(),edges.end(),[](auto a,auto b){return a.offset<b.offset;});
    auto rank=[&](size_t index){
        const auto &c=captures[index];
        return std::make_tuple(c.priority,UINT32_MAX-(c.end-c.start),c.order,index);
    };
    auto less=[&](size_t a,size_t b){return rank(a)<rank(b);};
    std::set<size_t,decltype(less)> active(less);
    std::vector<Span> result;
    uint32_t previous = 0;
    for (const auto &edge:edges) {
        if (progress.cancelled) return {};
        if (edge.offset>previous && !active.empty()) {
            const auto type=captures[*active.rbegin()].type;
            if (!result.empty() && result.back().end==previous && result.back().category==type)
                result.back().end=edge.offset;
            else result.push_back({previous,edge.offset,std::string(type)});
        }
        if (edge.opening) active.insert(edge.capture); else active.erase(edge.capture);
        previous=edge.offset;
    }
    return result;
}
}
