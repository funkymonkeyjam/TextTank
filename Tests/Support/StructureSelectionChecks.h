// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

@protocol TTStructureSelectionActions <NSObject>
- (BOOL)expandSelectionUsingStructure:(TTStructureSnapshot *)snapshot;
- (BOOL)canShrinkStructureSelection;
- (BOOL)shrinkStructureSelection;
@end

static void structureSelectionChecks() {
    NSString *source = @"int total() {\n    return price * count;\n}\n";
    NSData *bytes = [source dataUsingEncoding:NSUTF8StringEncoding];
    TTStructureSnapshot *tree = [TTStructureSnapshot parseGrammar:@"cpp" bytes:bytes previous:nil
        prefix:0 suffix:0 progress:[NSProgress progressWithTotalUnitCount:1]];
    TTEditor *editor = [[TTEditor alloc] initWithFrame:NSMakeRect(0, 0, 480, 320)];
    editor.text = source;
    id<TTStructureSelectionActions> actions = (id)editor;
    BOOL available = [actions respondsToSelector:@selector(expandSelectionUsingStructure:)] &&
        [actions respondsToSelector:@selector(canShrinkStructureSelection)] && [actions respondsToSelector:@selector(shrinkStructureSelection)];
    check(available, "the editor offers structural expansion and exact selection history");
    if (!available || !tree) return;
    [editor setSelectionAnchor:37 caret:25];
    NSArray *manual = editor.selectionSnapshot;
    check(![actions canShrinkStructureSelection] && ![actions shrinkStructureSelection] &&
          [manual isEqual:editor.selectionSnapshot], "a hand-drawn highlight is unchanged by a first Shrink");
    [editor setSelectionAnchor:26 caret:26];
    NSArray *caret = editor.selectionSnapshot;
    NSUInteger revision = editor.revision;
    check([actions expandSelectionUsingStructure:tree] && [editor.selectedText isEqual:@"price"],
          "the first Expand selects the word under the caret");
    check([actions expandSelectionUsingStructure:tree] && [editor.selectedText isEqual:@"price * count"],
          "a second Expand selects the containing expression");
    check([actions expandSelectionUsingStructure:tree] && [editor.selectedText isEqual:@"return price * count;"],
          "the next Expand selects the statement");
    check([actions expandSelectionUsingStructure:tree] && [editor.selectedText hasPrefix:@"{"] &&
          [editor.selectedText hasSuffix:@"}"], "Expand reaches the enclosing block");
    check([actions expandSelectionUsingStructure:tree] && [editor.selectedText hasPrefix:@"int total()"],
          "Expand reaches the enclosing function");
    for (int i = 0; i < 5; ++i) check([actions shrinkStructureSelection], "Shrink moves back by one expansion");
    check([caret isEqual:editor.selectionSnapshot] && ![actions canShrinkStructureSelection] && editor.revision == revision,
          "shrinking the full sequence restores the exact caret without editing");
    [editor setSelectionAnchor:29 caret:26];
    NSArray *backward = editor.selectionSnapshot;
    check([actions expandSelectionUsingStructure:tree] && [actions shrinkStructureSelection] &&
          [backward isEqual:editor.selectionSnapshot], "a backwards partial word returns with its original direction");
    [actions expandSelectionUsingStructure:tree];
    [editor setSelectionAnchor:3 caret:0];
    check(![actions canShrinkStructureSelection], "making a new manual selection ends expansion history");
    [editor setSelectionAnchor:26 caret:26];
    [actions expandSelectionUsingStructure:tree];
    [editor replaceSelection:@"different"];
    check(![actions canShrinkStructureSelection], "an edit invalidates the prior selection history");
    editor.text = source;
    [editor setSelectionRanges:@[[[TTSelectionRange alloc] initWithAnchor:30 caret:25],
                                [[TTSelectionRange alloc] initWithAnchor:33 caret:38]]];
    NSArray *multiple = editor.selectionSnapshot;
    editor.readOnly = YES;
    check([actions expandSelectionUsingStructure:tree] && editor.selectionCount == 1 &&
          [editor.selectedText isEqual:@"price * count"], "two words expand into one shared expression in read-only text");
    check([actions shrinkStructureSelection] && [multiple isEqual:editor.selectionSnapshot],
          "Shrink restores both original highlights and their directions");
    TTEditor *split = [[TTEditor alloc] initWithFrame:NSZeroRect];
    [split shareDocumentWith:editor];
    [actions expandSelectionUsingStructure:tree];
    check(![(id<TTStructureSelectionActions>)split canShrinkStructureSelection],
          "a second view of the same document has its own selection history");
    check(editor.readOnly && [editor.text isEqual:source], "structural selection preserves the read-only source");

}
