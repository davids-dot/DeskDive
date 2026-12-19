// System input method (IME) bridge for the macOS command pill.
//
// The pill's content view IS this NSImageView subclass, so the same bitmap
// still renders the pill while the view also speaks NSTextInputClient.
// keyDown feeds interpretKeyEvents:, which lets the active input method
// (Pinyin, Sogou, Japanese IME, ...) compose and commit text. Committed text,
// composition previews and editing commands are queued for Rust to drain.
#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#include <stdbool.h>
#include <stdint.h>

enum {
    DD_INPUT_NONE = 0,
    DD_INPUT_TEXT = 1,
    DD_INPUT_MARKED = 2,
    DD_INPUT_BACKSPACE = 3,
    DD_INPUT_ENTER = 4,
    DD_INPUT_ESCAPE = 5,
};

void dd_input_view_set_window_focus(void *handle);

@interface DDInputEvent : NSObject
@property(nonatomic) int32_t kind;
@property(nonatomic, copy) NSString *text;
@end
@implementation DDInputEvent
@end

@interface DDInputView : NSImageView <NSTextInputClient>
@property(nonatomic) BOOL editing;
@property(nonatomic) BOOL contextActive;
@property(nonatomic, copy) NSString *markedText;
@property(nonatomic, strong) NSMutableArray<DDInputEvent *> *queue;
@property(nonatomic, copy) NSString *lastPopped;
@property(nonatomic, strong) NSTextInputContext *imeContext;
@end

@implementation DDInputView

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _queue = [NSMutableArray array];
        _markedText = @"";
    }
    return self;
}

// NSView returns nil unless the view is editable. The pill is not an image
// editor, but it does implement NSTextInputClient, so own the context here.
- (NSTextInputContext *)inputContext {
    if (!self.imeContext) {
        self.imeContext = [[NSTextInputContext alloc] initWithClient:self];
    }
    return self.imeContext;
}

- (BOOL)acceptsFirstResponder {
    return YES;
}

- (void)push:(int32_t)kind text:(NSString *)text {
    DDInputEvent *event = [DDInputEvent new];
    event.kind = kind;
    event.text = text ?: @"";
    [self.queue addObject:event];
}

- (void)keyDown:(NSEvent *)event {
    if (!self.editing) return;
    [self interpretKeyEvents:@[event]];
}

// MARK: NSTextInputClient

- (void)insertText:(id)string replacementRange:(NSRange)replacementRange {
    NSString *text = [string isKindOfClass:[NSAttributedString class]]
        ? [(NSAttributedString *)string string]
        : (NSString *)string;
    self.markedText = @"";
    if (text.length > 0) {
        [self push:DD_INPUT_TEXT text:text];
    } else {
        [self push:DD_INPUT_MARKED text:@""];
    }
}

- (void)setMarkedText:(id)string
        selectedRange:(NSRange)selectedRange
     replacementRange:(NSRange)replacementRange {
    NSString *text = [string isKindOfClass:[NSAttributedString class]]
        ? [(NSAttributedString *)string string]
        : (NSString *)string;
    self.markedText = text ?: @"";
    [self push:DD_INPUT_MARKED text:self.markedText];
}

- (void)unmarkText {
    if (self.markedText.length == 0) return;
    self.markedText = @"";
    [self push:DD_INPUT_MARKED text:@""];
}

- (BOOL)hasMarkedText {
    return self.markedText.length > 0;
}

- (NSRange)markedRange {
    if (self.markedText.length > 0) {
        return NSMakeRange(0, self.markedText.length);
    }
    return NSMakeRange(NSNotFound, 0);
}

- (NSRange)selectedRange {
    return NSMakeRange(self.markedText.length, 0);
}

- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange)range
                                                actualRange:(NSRangePointer)actualRange {
    return nil;
}

- (NSArray<NSAttributedStringKey> *)validAttributesForMarkedText {
    return @[];
}

- (NSRect)firstRectForCharacterRange:(NSRange)range
                         actualRange:(NSRangePointer)actualRange {
    if (actualRange) *actualRange = range;
    NSWindow *window = self.window;
    if (!window) return NSZeroRect;
    // Screen coordinates for the candidate window: just below the pill's
    // caret, near its left edge. The pill is horizontal and short.
    NSRect frame = window.frame;
    return NSMakeRect(frame.origin.x + 16.0, frame.origin.y + 4.0, 1.0,
                      MAX(frame.size.height - 8.0, 1.0));
}

- (NSUInteger)characterIndexForPoint:(NSPoint)point {
    return 0;
}

- (void)doCommandBySelector:(SEL)selector {
    if (selector == @selector(insertNewline:) ||
        selector == @selector(insertNewlineIgnoringFieldEditor:) ||
        selector == @selector(insertLineBreak:)) {
        // While composing, Return belongs to the input method; some IMEs
        // still forward it, in which case commit the preview instead.
        if (self.markedText.length > 0) {
            NSString *text = self.markedText;
            self.markedText = @"";
            [self push:DD_INPUT_TEXT text:text];
        } else {
            [self push:DD_INPUT_ENTER text:@""];
        }
        return;
    }
    if (selector == @selector(deleteBackward:) ||
        selector == @selector(deleteForward:)) {
        if (self.markedText.length == 0) {
            [self push:DD_INPUT_BACKSPACE text:@""];
        }
        return;
    }
    if (selector == @selector(cancelOperation:)) {
        if (self.markedText.length > 0) {
            self.markedText = @"";
            [self push:DD_INPUT_MARKED text:@""];
        } else {
            [self push:DD_INPUT_ESCAPE text:@""];
        }
        return;
    }
    // Arrow keys / selection movement are not part of the single-line pill.
}

@end

void *dd_input_view_new(void) {
    DDInputView *view = [[DDInputView alloc] initWithFrame:NSMakeRect(0, 0, 1, 1)];
    return (__bridge_retained void *)view;
}

void dd_input_view_release(void *handle) {
    if (!handle) return;
    DDInputView *view = (__bridge_transfer DDInputView *)handle;
    (void)view;
}

static void dd_input_view_activate(DDInputView *view) {
    if (view.contextActive) return;
    NSTextInputContext *context = view.inputContext;
    if (!context) return;
    view.contextActive = YES;
    [context activate];
}

static void dd_input_view_deactivate(DDInputView *view) {
    view.contextActive = NO;
    [view.imeContext deactivate];
}

void dd_input_view_set_editing(void *handle, bool editing) {
    if (!handle) return;
    DDInputView *view = (__bridge DDInputView *)handle;
    if (view.editing == editing) return;
    view.editing = editing;
    if (editing) {
        dd_input_view_set_window_focus(handle);
    } else {
        dd_input_view_deactivate(view);
        view.markedText = @"";
        [view.queue removeAllObjects];
        if (view.window) [view.window makeFirstResponder:nil];
    }
}

void dd_input_view_set_window_focus(void *handle) {
    if (!handle) return;
    DDInputView *view = (__bridge DDInputView *)handle;
    if (!view.editing) return;
    // The non-activating panel becomes key on its own; activating the app
    // would steal focus from the app DeskDive is about to drive.
    if (view.window) {
        [view.window makeKeyWindow];
        [view.window makeFirstResponder:view];
    }
    dd_input_view_activate(view);
}

int32_t dd_input_view_pop_event(void *handle, const char **text) {
    if (text) *text = "";
    if (!handle) return DD_INPUT_NONE;
    DDInputView *view = (__bridge DDInputView *)handle;
    if (view.queue.count == 0) return DD_INPUT_NONE;
    DDInputEvent *event = view.queue.firstObject;
    [view.queue removeObjectAtIndex:0];
    view.lastPopped = event.text;
    if (text) *text = view.lastPopped.UTF8String;
    return event.kind;
}
