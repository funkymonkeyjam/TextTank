// SPDX-License-Identifier: GPL-3.0-or-later
// Dispatch only into the fixture's own window. The source stores logical UTF-8.
static void TTCheckBidiKeyboard(void) {
    TTEditor *editor = [[TTEditor alloc] initWithFrame:NSMakeRect(0, 0, 300, 160)];
    NSWindow *window = [[NSWindow alloc] initWithContentRect:editor.bounds styleMask:NSWindowStyleMaskTitled
                                                      backing:NSBackingStoreBuffered defer:NO];
    window.contentView = editor;
    ScintillaView *engine = (id)editor.subviews.firstObject;
    SCIContentView *input = engine.content;
    [window makeFirstResponder:input];
    auto key = [&](unichar value, unsigned short code, NSEventModifierFlags flags) {
        NSString *s = [NSString stringWithCharacters:&value length:1];
        [window sendEvent:[NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:flags
                    timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber context:nil
                   characters:s charactersIgnoringModifiers:s isARepeat:NO keyCode:code]];
    };
    auto arrow = [&](bool right, bool extend) {
        key(right ? NSRightArrowFunctionKey : NSLeftArrowFunctionKey, right ? 124 : 123,
            NSEventModifierFlagFunction | NSEventModifierFlagNumericPad | (extend ? NSEventModifierFlagShift : 0));
    };
    NSString *text = @"abc אבגד 42 سلام xyz\r\n";
    [editor loadDocumentText:text];
    [editor layoutSubtreeIfNeeded];
    NSInteger interior = [@"abc אב" lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    [editor setSelectionAnchor:interior caret:interior];
    auto x = [&](NSInteger pos) { return [engine message:SCI_POINTXFROMPOSITION wParam:0 lParam:pos]; };
    const auto before = x(interior);
    arrow(false, false);
    check(editor.selectionCaret == interior+2 && x(editor.selectionCaret) < before,
          "plain Left moves visually left inside a Hebrew run");
    [editor setSelectionAnchor:interior caret:interior];
    arrow(true, true);
    check(editor.selectionAnchor == interior && editor.selectionCaret == interior-2 && [editor.selectedText isEqual:@"ב"],
          "Shift-Right selects the glyph on the right of a mixed-direction insertion point");
    key(0x7f, 51, 0);
    check([editor.text isEqual:[text stringByReplacingOccurrencesOfString:@"ב" withString:@""]],
          "Backspace removes only the selected right-hand glyph");
    [editor executeCommand:@"undo"];
    check([editor.text isEqual:text], "one Undo restores the complete mixed-direction CRLF text");

    // Long bidi lines are partitioned into shaped visual tiles. Exercise a tile
    // boundary inside one Hebrew run, not just a caret near the beginning.
    NSString *many = [@"ABC " stringByAppendingString:
        [@"" stringByPaddingToLength:15000 withString:@"אבגד" startingAtIndex:0]];
    [editor loadDocumentText:many];
    BOOL acrossTiles = YES;
    for (NSInteger pos=8188; pos<=8212; pos+=2) {
        [editor setSelectionAnchor:pos caret:pos];
        arrow(false, false);
        acrossTiles &= editor.selectionCaret == pos+2;
        arrow(true, false);
        acrossTiles &= editor.selectionCaret == pos;
    }
    check(acrossTiles, "visual arrows remain reversible across long Hebrew tile boundaries");

    // A composed glyph and the two halves of a CRLF never become separate stops.
    NSString *row = @"ab 12 אֶב سلام 34 👩🏽‍💻 cd ";
    NSString *wrapped = [row stringByAppendingString:[row stringByAppendingString:@"suffix\r\nZ"]];
    [editor loadDocumentText:wrapped];
    editor.wrap = YES;
    [editor layoutSubtreeIfNeeded];
    [engine message:SCI_SCROLLCARET];
    NSMutableIndexSet *expected = [NSMutableIndexSet indexSetWithIndex:0];
    NSUInteger bytes = 0;
    for (NSUInteger idx=0; idx<wrapped.length;) {
        NSRange unit = [wrapped rangeOfComposedCharacterSequenceAtIndex:idx];
        if ([wrapped characterAtIndex:idx] == '\r' && NSMaxRange(unit) < wrapped.length &&
            [wrapped characterAtIndex:NSMaxRange(unit)] == '\n') ++unit.length;
        bytes += [[wrapped substringWithRange:unit] lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        [expected addIndex:bytes];
        idx = NSMaxRange(unit);
    }
    NSMutableIndexSet *seen = [NSMutableIndexSet indexSet];
    [editor setSelectionAnchor:0 caret:0];
    while (![seen containsIndex:editor.selectionCaret] && seen.count <= expected.count) {
        [seen addIndex:editor.selectionCaret];
        arrow(true, false);
    }
    BOOL hasWrap = [engine message:SCI_WRAPCOUNT wParam:0] > 1;
    if (!hasWrap || ![expected isEqual:seen] || editor.selectionCaret!=(NSInteger)bytes) {
        NSMutableIndexSet *missing=[expected mutableCopy], *extra=[seen mutableCopy];
        [missing removeIndexes:seen]; [extra removeIndexes:expected];
        printf("wraps=%ld stopped=%ld bytes=%ld missing=%s extra=%s\n", (long)[engine message:SCI_WRAPCOUNT wParam:0],
               (long)editor.selectionCaret, (long)bytes, missing.description.UTF8String, extra.description.UTF8String);
    }
    check(hasWrap && [expected isEqual:seen] && editor.selectionCaret==(NSInteger)bytes,
          "Right visits every visible insertion stop across wrapped LTR-base mixed rows and CRLF exactly once");

    // Step over physical lines in each base direction. Neither half of a
    // supplementary character nor the middle of a CRLF is a legal destination.
    NSString *lines = @"A😀\r\nאבגד\r\nZ";
    [editor loadDocumentText:lines];
    [editor setSelectionAnchor:5 caret:5];
    arrow(true, false);
    check(editor.selectionCaret==7, "Right at the end of LTR enters the next RTL paragraph at its logical start");
    // Lexing or recolouring while the key repeats does not move the source caret.
    [engine message:SCI_STARTSTYLING wParam:0];
    [engine message:SCI_SETSTYLING wParam:1 lParam:1];
    arrow(true, false);
    check(editor.selectionCaret==7, "repeating Right after a style update stays at the leading RTL edge");
    arrow(false, false);
    check(editor.selectionCaret==9, "Left then advances into the RTL paragraph");
    [editor setSelectionAnchor:15 caret:15];
    arrow(false, false);
    check(editor.selectionCaret==17, "Left at the trailing RTL edge enters the next LTR line at its start");
    arrow(false, false);
    check(editor.selectionCaret==17, "repeating Left at the leading LTR edge cannot bounce to the previous RTL line");
    arrow(true, false);
    check(editor.selectionCaret==18, "Right then advances into the LTR paragraph");

    [editor loadDocumentText:@"אבגד אֶבג"];
    [engine message:SCI_SETMULTIPLESELECTION wParam:1];
    [editor setSelectionAnchor:4 caret:4];
    [engine message:SCI_ADDSELECTION wParam:9 lParam:9];
    [engine message:SCI_CHARLEFTEXTEND];
    check([engine message:SCI_GETSELECTIONS]==2 &&
          [engine message:SCI_GETSELECTIONNCARET wParam:0]==6 &&
          [engine message:SCI_GETSELECTIONNCARET wParam:1]==13,
          "mixed graphemes preserve independent logical anchor and caret for each selection");

    [editor loadDocumentText:@"שלום ABC 42 סוף"];
    [editor setSelectionAnchor:2 caret:4];
    [editor replaceSelection:@"א"];
    NSData *edited = editor.utf8Data;
    TTEditor *clone = [[TTEditor alloc] initWithFrame:editor.frame];
    [clone shareDocumentWith:editor];
    ScintillaView *cloneEngine = (id)clone.subviews.firstObject;
    NSUInteger revision = editor.revision;
    const auto anchor=editor.selectionAnchor, caret=editor.selectionCaret;
    const auto autoX=x(0);
    NSEvent *event=[NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:NSMakePoint(10,10)
        modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber
        context:nil eventNumber:1 clickCount:1 pressure:1];
    auto directionMenu = [&]() { return [[input menuForEvent:event] itemWithTitle:@"Source Display Direction"].submenu; };
    NSMenu *menu = directionMenu();
    check(menu.numberOfItems == 3 && [menu itemWithTitle:@"Automatic"].state == NSControlStateValueOn,
          "source context menu offers automatic, left-to-right and right-to-left direction");
    if (!menu) return;
    [window makeFirstResponder:nil];
    [menu performActionForItemAtIndex:[menu indexOfItemWithTitle:@"Left to Right"]];
    check([engine message:SCI_GETBIDIRECTIONAL] != SC_BIDIRECTIONAL_L2R,
          "an old direction menu cannot change a pane after its responder changes");
    [window makeFirstResponder:input];
    [menu performActionForItemAtIndex:[menu indexOfItemWithTitle:@"Left to Right"]];
    check([engine message:SCI_GETBIDIRECTIONAL] == SC_BIDIRECTIONAL_L2R &&
          [directionMenu() itemWithTitle:@"Left to Right"].state == NSControlStateValueOn && autoX != x(0),
          "choosing Left to Right overrides the first strong character and updates the native checkmark");
    [menu performActionForItemAtIndex:[menu indexOfItemWithTitle:@"Right to Left"]];
    check([engine message:SCI_GETBIDIRECTIONAL] == SC_BIDIRECTIONAL_R2L && x(0) == autoX &&
          [cloneEngine message:SCI_GETBIDIRECTIONAL] != SC_BIDIRECTIONAL_R2L,
          "forced RTL reproduces the RTL paragraph geometry and leaves the other view independent");
    [menu performActionForItemAtIndex:[menu indexOfItemWithTitle:@"Automatic"]];
    check(window.firstResponder == input && editor.revision==revision && editor.selectionAnchor==anchor &&
          editor.selectionCaret==caret && [editor.utf8Data isEqual:edited] && [clone.utf8Data isEqual:edited],
          "display direction preserves source, clone, selection, responder and revision");
    [clone executeCommand:@"undo"];
    check([editor.text isEqual:@"שלום ABC 42 סוף"], "one shared Undo restores the edit made before direction changes");
}
