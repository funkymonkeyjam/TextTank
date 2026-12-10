// SPDX-License-Identifier: GPL-3.0-or-later
// Drive the native NSTextInputClient directly. System input-source UI is covered separately.
static void compositionChecks() {
    const NSRange implicit = NSMakeRange(NSNotFound, 0);
    NSString *prefix = @"🖋é";
    NSString *source = [prefix stringByAppendingString:@"OLD\r\nend"];
    NSUInteger start = [prefix lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    for (NSString *phrase in @[@"日本語", @"中文", @"한글", @"e\u0301"]) {
        TTEditor *editor = [[TTEditor alloc] initWithFrame:NSMakeRect(0, 0, 420, 220)];
        editor.text = source;
        [editor resetUndoHistory];
        [editor setSelectionAnchor:start + 3 caret:start];
        SCIContentView *input = ((ScintillaView *)editor.subviews.firstObject).content;
        [input setMarkedText:@"x" selectedRange:NSMakeRange(1, 0) replacementRange:implicit];
        [input setMarkedText:phrase selectedRange:NSMakeRange(0, 0) replacementRange:implicit];
        check(NSEqualRanges(input.markedRange, NSMakeRange(prefix.length, phrase.length)),
              "composition marks the current phrase using UTF-16 after a supplementary character");
        check(NSEqualRanges(input.selectedRange, NSMakeRange(prefix.length, 0)),
              "composition honors the IME's zero-length caret inside the phrase");
        [input insertText:[[NSAttributedString alloc] initWithString:phrase] replacementRange:implicit];
        NSString *expected = [[prefix stringByAppendingString:phrase] stringByAppendingString:@"\r\nend"];
        check(!input.hasMarkedText && [editor.utf8Data isEqual:[expected dataUsingEncoding:NSUTF8StringEncoding]],
              "composition commits the exact phrase bytes and preserves text outside the selection");
        [editor executeCommand:@"undo"];
        check([editor.utf8Data isEqual:[source dataUsingEncoding:NSUTF8StringEncoding]],
              "one Undo restores the complete pre-composition selection and surrounding bytes");
        [editor executeCommand:@"redo"];
        check([editor.utf8Data isEqual:[expected dataUsingEncoding:NSUTF8StringEncoding]],
              "one Redo reapplies the committed phrase without intermediate candidates");
    }
    TTEditor *editor = [[TTEditor alloc] initWithFrame:NSMakeRect(0, 0, 420, 220)];
    editor.text = @"x";
    [editor setSelectionAnchor:1 caret:1];
    SCIContentView *input = ((ScintillaView *)editor.subviews.firstObject).content;
    [input insertText:@"a" replacementRange:implicit];
    [input insertText:@"á" replacementRange:NSMakeRange(1, 1)];
    [editor executeCommand:@"undo"];
    check([editor.text isEqual:@"xa"], "one Undo restores the letter replaced by the accent chooser");
    [editor executeCommand:@"undo"];
    check([editor.text isEqual:@"x"], "the preceding typed letter retains its own Undo");

    editor.text = @"before OLD after";
    [editor resetUndoHistory];
    [editor setSelectionAnchor:10 caret:7];
    [input setMarkedText:@"仮" selectedRange:NSMakeRange(0, 1) replacementRange:implicit];
    [input setMarkedText:@"" selectedRange:NSMakeRange(0, 0) replacementRange:implicit];
    check(!input.hasMarkedText && [editor.text isEqual:@"before OLD after"] &&
          editor.selectionAnchor == 10 && editor.selectionCaret == 7,
          "cancelling provisional input restores the original bytes and reversed selection");
    [input setMarkedText:@"仮名" selectedRange:NSMakeRange(1, 0) replacementRange:implicit];
    [input unmarkText];
    check(!input.hasMarkedText && [editor.text isEqual:@"before 仮名 after"],
          "unmark accepts an input method's pending phrase");
    [editor executeCommand:@"undo"];
    check([editor.text isEqual:@"before OLD after"], "unmarked composition shares one undoable replacement");

    for (NSNumber *position in @[@0, @5]) {
        for (NSNumber *updateMark in @[@YES, @NO]) {
            editor.text = @"abcdOLDend";
            [editor resetUndoHistory];
            [editor setSelectionAnchor:4 caret:7];
            [input setMarkedText:@"xyz" selectedRange:NSMakeRange(1, 0) replacementRange:implicit];
            const NSRange segment = NSMakeRange(position.unsignedIntegerValue, 1);
            if (updateMark.boolValue) {
                [input setMarkedText:@"Q" selectedRange:NSMakeRange(1, 0) replacementRange:segment];
                check(NSEqualRanges(input.markedRange, segment),
                      "explicit partial IME updates mark only their new segment");
                [input insertText:@"Q" replacementRange:implicit];
            } else {
                [input insertText:@"Q" replacementRange:segment];
            }
            NSString *expected = [@"abcdxyzend" stringByReplacingCharactersInRange:segment withString:@"Q"];
            check(!input.hasMarkedText && [editor.text isEqual:expected],
                  "a partial or disjoint candidate replaces the same visible UTF-16 span as NSTextView");
            [editor executeCommand:@"undo"];
            check([editor.text isEqual:@"abcdOLDend"], "one Undo restores the text before a multi-segment composition");
        }
    }
    editor.text = @"before OLD after";
    [editor setSelectionAnchor:10 caret:7];
    [input setMarkedText:@"編" selectedRange:NSMakeRange(1, 0) replacementRange:implicit];
    [editor executeCommand:@"undo"];
    check(!input.hasMarkedText && [editor.text isEqual:@"before OLD after"],
          "a document Undo clears native marked state and restores the entire selection");
    [editor executeCommand:@"redo"];
    check([editor.text isEqual:@"before 編 after"], "redo history survives marking and direct Undo");
    [editor executeCommand:@"undo"];
    editor.readOnly = YES;
    [input setMarkedText:@"試" selectedRange:NSMakeRange(1, 0) replacementRange:implicit];
    [input insertText:@"試" replacementRange:NSMakeRange(0, 1)];
    check(!input.hasMarkedText && [editor.text isEqual:@"before OLD after"],
          "marked and committed input leave a read-only document intact");
    editor.readOnly = NO;

    [editor setSelectionAnchor:10 caret:7];
    [input setMarkedText:@"候補" selectedRange:NSMakeRange(0, 2) replacementRange:implicit];
    TTEditor *clone = [[TTEditor alloc] initWithFrame:editor.frame];
    [clone shareDocumentWith:editor];
    [clone setSelectionAnchor:0 caret:0];
    [clone replaceSelection:@"X"];
    NSData *afterClone = editor.utf8Data;
    [input insertText:@"再" replacementRange:implicit];
    check(!input.hasMarkedText && [afterClone isEqual:editor.utf8Data] && [afterClone isEqual:clone.utf8Data],
          "a late IME commit preserves the edit made in a cloned view");

    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(170, 150, 420, 220)
                              styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
    window.contentView = editor;
    [window.contentView layoutSubtreeIfNeeded];
    editor.text = @"日語";
    [editor setSelectionAnchor:3 caret:3];
    [input setMarkedText:@"かな" selectedRange:NSMakeRange(0, 1) replacementRange:implicit];
    const NSRect anchor = [input firstRectForCharacterRange:input.selectedRange actualRange:nil];
    const NSRect screenBounds = [window convertRectToScreen:[editor convertRect:editor.bounds toView:nil]];
    check(anchor.size.height > 0 && NSIntersectsRect(anchor, screenBounds),
          "the candidate rectangle for marked Japanese text falls inside the editor in screen coordinates");
    [input unmarkText];
}
