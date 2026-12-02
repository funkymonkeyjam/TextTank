// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#import "TTEditor.h"
#include "ILexer.h"
#include <cstring>
#include <memory>
#include <string>

@interface TTStructureSnapshot (EditorFolding)
- (void)applyJSONColorsTo:(Scintilla::IDocument *)document from:(Sci_PositionU)start through:(Sci_PositionU)end;
- (void)displayColorsAt:(uintptr_t)start count:(uintptr_t)length into:(unsigned char *)styles
                 mapped:(NSDictionary<NSString *,NSNumber *> *)mapped categories:(NSDictionary<NSNumber *,NSString *> *)categories
              protected:(NSIndexSet *)protectedStyles;
- (void)applyFoldLevelsTo:(Scintilla::IDocument *)document from:(Sci_Position)first through:(Sci_Position)last;
@end

// Scintilla shares its lexer across views of a document. Both the lexer and
// the attached views refer to this state when the canonical view changes.
struct TTStructureFoldState {
    bool enabled = false;
    NSDictionary<NSString *,NSNumber *> *colors = @{};
    NSDictionary<NSNumber *,NSString *> *nativeCategories = @{};
    NSIndexSet *protectedStyles = [NSIndexSet indexSet];
    TTStructureSnapshot *snapshot = nil;
    NSHashTable<TTEditor *> *views = [NSHashTable weakObjectsHashTable];
};

// Lexilla continues to own colours, properties and keywords. Its Fold entry
// point is independent of Lex. Several native lexers ignore the "fold" property
// in Fold and would otherwise replace the structure map when a region repaints.
class TTStructureLexer final : public Scintilla::ILexer5 {
    Scintilla::ILexer5 *lexer;
    std::shared_ptr<TTStructureFoldState> folds;
    std::string configuredFold = "1";
public:
    TTStructureLexer(Scintilla::ILexer5 *source, std::shared_ptr<TTStructureFoldState> state)
        : lexer(source), folds(std::move(state)) {}
    int SCI_METHOD Version() const override { return lexer->Version(); }
    void SCI_METHOD Release() override { lexer->Release(); delete this; }
    const char *SCI_METHOD PropertyNames() override { return lexer->PropertyNames(); }
    int SCI_METHOD PropertyType(const char *name) override { return lexer->PropertyType(name); }
    const char *SCI_METHOD DescribeProperty(const char *name) override { return lexer->DescribeProperty(name); }
    Sci_Position SCI_METHOD PropertySet(const char *name, const char *value) override {
        if (!strcmp(name, "texttank.refresh.structure.folds")) {
            lexer->PropertySet("fold", folds->enabled ? "0" : configuredFold.c_str());
            return 0; // Scintilla invalidates styled positions and requests the visible portion.
        }
        if (!strcmp(name, "fold")) {
            configuredFold = value;
            if (folds->enabled) return lexer->PropertySet(name, "0");
        }
        return lexer->PropertySet(name, value);
    }
    const char *SCI_METHOD DescribeWordListSets() override { return lexer->DescribeWordListSets(); }
    Sci_Position SCI_METHOD WordListSet(int index, const char *words) override { return lexer->WordListSet(index, words); }
    void SCI_METHOD Lex(Sci_PositionU start, Sci_Position length, int style, Scintilla::IDocument *document) override {
        lexer->Lex(start, length, style, document);
        if (length > 0 && folds->snapshot && !strcmp(lexer->GetName(), "json"))
            [folds->snapshot applyJSONColorsTo:document from:start through:start + length];
    }
    void SCI_METHOD Fold(Sci_PositionU start, Sci_Position length, int style, Scintilla::IDocument *document) override {
        if (!folds->enabled) {
            lexer->Fold(start, length, style, document);
            return;
        }
        if (folds->snapshot && folds->snapshot.byteLength == (NSUInteger)document->Length())
            [folds->snapshot applyFoldLevelsTo:document from:document->LineFromPosition(start)
                                      through:document->LineFromPosition(start + length)];
    }
    void *SCI_METHOD PrivateCall(int op, void *ptr) override {
        if (op != 0x5454434C) return lexer->PrivateCall(op, ptr);
        if (ptr && folds->snapshot && folds->colors.count) {
            const auto *args = static_cast<const uintptr_t *>(ptr);
            [folds->snapshot displayColorsAt:args[0] count:args[1] into:reinterpret_cast<unsigned char *>(args[2])
                                      mapped:folds->colors categories:folds->nativeCategories protected:folds->protectedStyles];
        }
        return nullptr;
    }
    int SCI_METHOD LineEndTypesSupported() override { return lexer->LineEndTypesSupported(); }
    int SCI_METHOD AllocateSubStyles(int style, int count) override { return lexer->AllocateSubStyles(style, count); }
    int SCI_METHOD SubStylesStart(int style) override { return lexer->SubStylesStart(style); }
    int SCI_METHOD SubStylesLength(int style) override { return lexer->SubStylesLength(style); }
    int SCI_METHOD StyleFromSubStyle(int style) override { return lexer->StyleFromSubStyle(style); }
    int SCI_METHOD PrimaryStyleFromStyle(int style) override { return lexer->PrimaryStyleFromStyle(style); }
    void SCI_METHOD FreeSubStyles() override { lexer->FreeSubStyles(); }
    void SCI_METHOD SetIdentifiers(int style, const char *names) override { lexer->SetIdentifiers(style, names); }
    int SCI_METHOD DistanceToSecondaryStyles() override { return lexer->DistanceToSecondaryStyles(); }
    const char *SCI_METHOD GetSubStyleBases() override { return lexer->GetSubStyleBases(); }
    int SCI_METHOD NamedStyles() override { return lexer->NamedStyles(); }
    const char *SCI_METHOD NameOfStyle(int style) override { return lexer->NameOfStyle(style); }
    const char *SCI_METHOD TagsOfStyle(int style) override { return lexer->TagsOfStyle(style); }
    const char *SCI_METHOD DescriptionOfStyle(int style) override { return lexer->DescriptionOfStyle(style); }
    const char *SCI_METHOD GetName() override { return lexer->GetName(); }
    int SCI_METHOD GetIdentifier() override { return lexer->GetIdentifier(); }
    const char *SCI_METHOD PropertyGet(const char *name) override {
        if (!strcmp(name,"texttank.display.styles")) return (folds->snapshot && folds->colors.count) ? "1" : "0";
        return lexer->PropertyGet(name);
    }
};
