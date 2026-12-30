#import "BloodViewController.h"
#import "BloodApp.h"
#import "../mac/ui_abi.h"
#import <QuartzCore/CAMetalLayer.h>
#include <math.h>

// HostEvent on the wire: points in sixteenths, time in monotonic ns.
enum { Tick = 1, Resize, Move, Down, Up, Scroll, Key };
// ui.ios.EV_SELECT: UTF-16 selection ends in a and b.
enum { Select = 256 };
// Internal EV_RESIZE mods bit matching ui.ios.RESIZE_KEEP_TOUCH in surface.blood.
enum { ResizeKeepTouch = 1u << 24 };
// Bit 3 (8) is reserved for host key-handled replies.
enum { WantsFrame = 1, WantsKeyboard = 2, Snapshot = 4, Dragging = 16, FieldTap = 32 };

// Matches UIScrollViewDecelerationRateNormal (0.998 per ms).
static const double kScrollDecelPerMs = 0.998;
static const double kScrollMinDt = 0.001;
static const double kScrollStaleDt = 0.1;
static const double kScrollMaxStepDt = 0.1;
static const double kScrollVelocityTau = 0.025;
static const double kScrollMinFlingVelocity = 50.0;
static const double kScrollStopVelocity = 10.0;
static const double kScrollMaxVelocity = 8000.0;

@class BloodElement;

@interface BloodSurface : UIView <UITextFieldDelegate>
@property(nonatomic) uint64_t handle;
@property(nonatomic) uint64_t field, mirrored;
@property(nonatomic) uint32_t fieldStamp, mirroredStamp;
@property(nonatomic, copy) NSString *fieldText;
@property(nonatomic) NSRange fieldSelection;
@property(nonatomic) UiMetal *renderer;
@property(nonatomic) NSURL *snapshotURL;
@property(nonatomic) CADisplayLink *link;
@property(nonatomic) UITextField *input;
@property(nonatomic) CGRect editorFrame;
@property(nonatomic) CGFloat editorFont;
@property(nonatomic) UIEditMenuInteraction *editMenu;
@property(nonatomic) BOOL fieldTap;
@property(nonatomic) NSUInteger editorBytes;
@property(nonatomic) uint16_t keyboardTraits, appliedKeyboardTraits;
@property(nonatomic) NSDictionary<NSNumber *, UIAccessibilityElement *> *elements;
@property(nonatomic, weak) BloodElement *inputElement;
@property(nonatomic, weak) UITouch *finger;
@property(nonatomic) CGPoint origin, previous, samplePoint;
@property(nonatomic) CGPoint velocity, flingVelocity, flingRemainder;
@property(nonatomic) NSTimeInterval lastSampleTime, lastMoveTime;
@property(nonatomic) CFTimeInterval flingTime;
@property(nonatomic) BOOL dragging, controlDrag, hasVelocity, flingActive, flingStarted;
@property(nonatomic) BOOL wantsKeyboard, wantsFrame, mirroring, suspended, retry, inFlight;
@property(nonatomic) BOOL pendingResize, flushingResize, deferResizeFlush;
@property(nonatomic) uint32_t pendingScrollEndMods;
@property(nonatomic) CGSize size, pendingSize;
@property(nonatomic) CGFloat scale, pendingScale;
- (BOOL)send:(uint32_t)kind mods:(uint32_t)mods a:(int32_t)a b:(int32_t)b text:(NSData *)text;
- (BOOL)send:(uint32_t)kind mods:(uint32_t)mods a:(int32_t)a b:(int32_t)b
        text:(NSData *)text atNs:(uint64_t)nowNs;
- (void)clearActiveTextInputResponder;
- (void)syncActiveTextInputResponder;
@end

// The scene owns normal touches, including pans beginning in a focused
// field. Leave only the native selection handles to UIKit's text gestures.
@interface BloodInput : UITextField
@end
@implementation BloodInput
- (BOOL)pointInside:(CGPoint)p withEvent:(UIEvent *)event {
    (void)event;
    UITextRange *r = self.selectedTextRange;
    if (!self.isFirstResponder || !r || r.isEmpty) return NO;
    CGRect start = [self caretRectForPosition:r.start];
    CGRect end = [self caretRectForPosition:r.end];
    return CGRectContainsPoint(CGRectInset(start, -12, -12), p) ||
           CGRectContainsPoint(CGRectInset(end, -12, -12), p);
}
@end

@interface BloodElement : UIAccessibilityElement
@property(nonatomic) uint64_t node;
@property(nonatomic) uint8_t role;
@property(nonatomic) BOOL readOnly;
@end

static UIAccessibilityTraits a11yTraitsForNode(const UiA11yNode *node) {
    UIAccessibilityTraits traits = UIAccessibilityTraitStaticText;
    if (node->role == UI_A11Y_ROLE_BUTTON || node->role == UI_A11Y_ROLE_SWITCH) {
        traits = UIAccessibilityTraitButton;
        if (node->role == UI_A11Y_ROLE_SWITCH) {
            if (@available(iOS 17.0, *)) {
                traits |= UIAccessibilityTraitToggleButton;
            }
        }
    } else if (node->role == UI_A11Y_ROLE_TEXT_FIELD && !(node->flags & UI_A11Y_FLAG_READ_ONLY)) {
        // Public UIKit defines no text-field trait; clear StaticText (leaving 0,
        // matching UIAccessibilityTraitNone) for editable fields only.
        traits &= ~UIAccessibilityTraitStaticText;
    }
    if (node->flags & UI_A11Y_FLAG_DISABLED) traits |= UIAccessibilityTraitNotEnabled;
    if (node->flags & (UI_A11Y_FLAG_SELECTED | UI_A11Y_FLAG_CHECKED)) traits |= UIAccessibilityTraitSelected;
    return traits;
}

static void setTextInputResponder(BloodElement *e, UITextField *input) {
#if defined(__IPHONE_OS_VERSION_MAX_ALLOWED) && __IPHONE_OS_VERSION_MAX_ALLOWED >= 180100
    if (@available(iOS 18.1, *)) {
        e.accessibilityTextInputResponder = input;
    }
#else
    (void)e;
    (void)input;
#endif
}

@implementation BloodElement
- (BOOL)accessibilityActivate {
    if (self.accessibilityTraits & UIAccessibilityTraitNotEnabled) return NO;
    uint32_t action = 0;
    if (self.accessibilityTraits & UIAccessibilityTraitButton) {
        action = UI_A11Y_ACT_PRESS;
    } else if (_role == UI_A11Y_ROLE_TEXT_FIELD && !_readOnly) {
        action = UI_A11Y_ACT_FOCUS;
    } else {
        return NO;
    }
    BloodSurface *surface = self.accessibilityContainer;
    if (surface.elements[@(_node)] != self) return NO;
    return [surface send:UI_EV_A11Y_ACTION mods:action
                       a:(int32_t)_node b:(int32_t)(_node >> 32) text:nil];
}
@end

// Active synchronous borrows keyed by Blood handle (main thread only).
// Never interpret a Blood integer as a native pointer.
static NSMapTable<NSNumber *, BloodSurface *> *activeSurfaces(void) {
    static NSMapTable<NSNumber *, BloodSurface *> *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = [NSMapTable strongToWeakObjectsMapTable];
    });
    return table;
}

static BloodSurface *surface(uint64_t h) {
    if (!h || !NSThread.isMainThread) return nil;
    BloodSurface *s = [activeSurfaces() objectForKey:@(h)];
    return s && s.inFlight && s.handle == h ? s : nil;
}

float blood_ui_measure_text(uint64_t h, const uint8_t *p, uint64_t n, float pt, uint64_t weight,
                            const uint8_t *family, uint64_t len) {
    return ui_metal_measure_text(surface(h).renderer, p, n, pt, (uint32_t)weight, family, len);
}

uint64_t blood_ui_font_metrics(uint64_t h, float size_pt, uint64_t face, float *out, uint64_t out_cap) {
    BloodSurface *s = surface(h);
    if (!s || !s.renderer || !out || out_cap < 4u || face > UINT32_MAX) return 0;
    float m[4] = { 0 };
    if (!ui_metal_font_metrics(s.renderer, size_pt, (uint32_t)face, m)) return 0;
    memcpy(out, m, sizeof m);
    return 4;
}

// Explicit clipboard actions only. A probe and its copy can see different
// contents, so report the current length and never copy a partial string.
uint64_t blood_ui_clipboard_read(uint64_t h, uint8_t *out, uint64_t cap) {
    if (!surface(h)) return 0;
    NSString *text = UIPasteboard.generalPasteboard.string;
    NSUInteger n = [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (!out || !n || n > cap) return n;
    return [text getBytes:out maxLength:n usedLength:NULL encoding:NSUTF8StringEncoding
                  options:0 range:NSMakeRange(0, text.length) remainingRange:NULL] ? n : 0;
}

uint64_t blood_ui_clipboard_write(uint64_t h, const uint8_t *text, uint64_t len) {
    if (!surface(h) || (len && !text)) return 0;
    UIPasteboard *board = UIPasteboard.generalPasteboard;
    if (!board) return 0;
    if (!len) {
        board.items = @[];
    } else {
        NSString *value = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
        if (!value) return 0;
        board.string = value;
    }
    return 1;
}

// Return 0 so pkg/ui/field/offsets.blood falls back to bidi_offsets over blood_ui_measure_text.
uint64_t blood_ui_field_offsets(uint64_t host, const uint8_t *text_ptr, uint64_t text_len,
                                float size_pt, uint64_t face, const uint64_t *bytes_ptr,
                                uint64_t bytes_len, float *out_ptr, uint64_t out_len) {
    (void)host; (void)text_ptr; (void)text_len; (void)size_pt; (void)face;
    (void)bytes_ptr; (void)bytes_len; (void)out_ptr; (void)out_len;
    return 0;
}

uint64_t blood_ui_toggle_fullscreen(uint64_t h) { (void)h; return 0; }

uint64_t blood_ui_image(uint64_t h, uint64_t image, const uint8_t *rgba, uint64_t len, uint64_t w, uint64_t height) {
    UiMetal *renderer = surface(h).renderer;
    if (!renderer || (image | w | height) > UINT32_MAX) return 0;
    return ui_metal_upload_image(renderer, (uint32_t)image, rgba, len, (uint32_t)w, (uint32_t)height);
}

uint64_t blood_ui_image_release(uint64_t h, uint64_t image) {
    UiMetal *renderer = surface(h).renderer;
    if (!renderer || !image || image > UI_MAX_IMAGES) return 0;
    ui_metal_release_image(renderer, (uint32_t)image);
    return 1;
}

uint64_t blood_ui_present_frame(uint64_t h, const QuadInst *q, uint64_t nq, const TriInst *tri, uint64_t nt,
    const IconRun *icons, uint64_t ni, const TextRun *runs, uint64_t nr, const uint8_t *bytes, uint64_t nb,
    const StrokeInst *lines, uint64_t nl, const ImageInst *images, uint64_t nm, const ClipRect *clips, uint64_t nc,
    uint64_t flags, uint64_t sidebar) {
    BloodSurface *s = surface(h);
    // Accept known PresentArgs.flags bits: active (0x1), frame kind (0x6), offscreen (0x8), sync tx (0x10).
    const uint64_t known_flags = 1uLL | 6uLL | (uint64_t)UI_PRESENT_OFFSCREEN | (uint64_t)UI_PRESENT_SYNC_TX;
    if (!s || (flags & ~known_flags) != 0uLL || sidebar || (nq | nt | ni | nr | nl | nm | nc) > UINT32_MAX) return 0;
    bool offscreen = (flags & UI_PRESENT_OFFSCREEN) != 0uLL;
    bool sync_tx = ((flags & UI_PRESENT_SYNC_TX) != 0uLL) && [NSThread isMainThread];
    // Extend a solid root behind the safe area, using the same linear sRGB as Metal.
    if (!offscreen && nq && q[0].fill[3] == 1 &&
        s.size.width > 0 && s.size.height > 0 &&
        q[0].rect[2] >= s.size.width && q[0].rect[3] >= s.size.height) {
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceLinearSRGB);
        CGFloat rgba[] = {q[0].fill[0], q[0].fill[1], q[0].fill[2], 1};
        CGColorRef color = CGColorCreate(space, rgba);
        s.superview.backgroundColor = [UIColor colorWithCGColor:color];
        CGColorRelease(color);
        CGColorSpaceRelease(space);
    }
    uint64_t dropped = ui_metal_dropped_frames(s.renderer);
    uint64_t us = ui_metal_render_frame(s.renderer, q, (uint32_t)nq, tri, (uint32_t)nt, icons, (uint32_t)ni,
        runs, (uint32_t)nr, bytes, nb, lines, (uint32_t)nl, images, (uint32_t)nm, clips, (uint32_t)nc,
        0, (sync_tx ? UI_METAL_FRAME_SYNC : 0u) | (offscreen ? UI_METAL_FRAME_OFFSCREEN : 0u));
    if (sync_tx) ui_metal_trace_sync_tx(s.renderer, 8u, false, 0uLL);
    s.retry = ui_metal_dropped_frames(s.renderer) != dropped;
    return us;
}

static NSString *span(const uint8_t *p, uint64_t n, uint32_t start, uint32_t size) {
    if (!size || start > n || size > n - start) return nil;
    return [[NSString alloc] initWithBytes:p + start length:size encoding:NSUTF8StringEncoding];
}

uint64_t blood_ui_a11y_update(uint64_t h, const UiA11yNode *nodes, uint64_t count,
    const uint64_t *removed, uint64_t removedCount, const uint8_t *p, uint64_t n, uint64_t focus, uint64_t focusChanged) {
    (void)removed; (void)focus; (void)focusChanged;
    BloodSurface *s = surface(h);
    // ui.ios.Surface.frame submits the full clipped visible() snapshot, so removed IDs are already absent from nodes.
    if (!s || count > UINT32_MAX || (count && !nodes) || (removedCount && !removed) || (n && !p)) return 0;
    // Only the private editor packet has a nonzero stamp. The separate
    // VoiceOver snapshot always uses the ordinary, zero-padded ABI.
    BOOL editor = count == 1 && nodes[0].role == UI_A11Y_ROLE_TEXT_FIELD && nodes[0].pad != 0;
    if (editor) {
        s.field = nodes[0].id;
        s.fieldStamp = nodes[0].pad;
        s.editorFrame = CGRectMake(nodes[0].x, nodes[0].y, nodes[0].w, nodes[0].h);
        s.editorFont = nodes[0].label_at / 64.0;
        s.fieldText = nodes[0].value_len ? (span(p, n, nodes[0].value_at, nodes[0].value_len) ?: @"") : @"";
        uint32_t lo = nodes[0].pos_in_set;
        uint32_t hi = nodes[0].set_size >= lo ? nodes[0].set_size : lo;
        s.fieldSelection = NSMakeRange(lo, hi - lo);
        s.keyboardTraits = nodes[0].reserved;
        return 1;
    }
    s.field = 0;
    s.fieldText = nil;
    s.fieldSelection = NSMakeRange(0, 0);
    NSArray *prevOrdered = s.accessibilityElements;
    BOOL layoutChanged = (prevOrdered == nil && count > 0) || (prevOrdered.count != count);
    NSMutableArray *ordered = [NSMutableArray arrayWithCapacity:(NSUInteger)count];
    NSMutableDictionary *next = [NSMutableDictionary dictionaryWithCapacity:(NSUInteger)count];
    for (uint64_t i = 0; i < count; i++) {
        const UiA11yNode *node = &nodes[i];
        NSNumber *key = @(node->id);
        BloodElement *existing = (BloodElement *)s.elements[key];
        BloodElement *e = existing ?: [[BloodElement alloc] initWithAccessibilityContainer:s];
        CGRect frame = CGRectMake(node->x, node->y, node->w, node->h);
        if (!layoutChanged && (!existing || prevOrdered[(NSUInteger)i] != e ||
            !CGRectEqualToRect(e.accessibilityFrameInContainerSpace, frame))) {
            layoutChanged = YES;
        }
        e.node = node->id;
        e.role = node->role;
        e.readOnly = (node->flags & UI_A11Y_FLAG_READ_ONLY) != 0;
        e.accessibilityLabel = span(p, n, node->label_at, node->label_len);
        e.accessibilityValue = span(p, n, node->value_at, node->value_len);
        e.accessibilityTraits = a11yTraitsForNode(node);
        e.accessibilityFrameInContainerSpace = frame;
        next[key] = e;
        [ordered addObject:e];
    }
    s.elements = next;
    s.accessibilityElements = ordered;
    if (layoutChanged) {
        UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification, nil);
    }
    return 1;
}

uint64_t blood_ui_a11y_announce(uint64_t h, const uint8_t *p, uint64_t n, uint64_t polite) {
    BloodSurface *s = surface(h);
    if (!s || !p || !n || n > UINT32_MAX) return 0;
    NSString *msg = span(p, n, 0, (uint32_t)n);
    if (!msg.length) return 0;
    NSAttributedString *attr = [[NSAttributedString alloc]
        initWithString:msg
            attributes:@{UIAccessibilitySpeechAttributeQueueAnnouncement: @(polite != 0)}];
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, attr);
    return 1;
}

uint64_t blood_ui_set_ime_cursor(uint64_t h, const UiImeCursor *cursor, uint64_t count) {
    BloodSurface *s = surface(h);
    if (!s || count != 1 || !cursor) return 0;
    if (cursor->active) {
        uint32_t lo = cursor->sel_start;
        uint32_t hi = cursor->sel_end >= lo ? cursor->sel_end : lo;
        s.fieldSelection = NSMakeRange(lo, hi - lo);
    }
    return 1;
}

static int32_t fixed(CGFloat x) {
    if (!isfinite(x)) return 0;
    double scaled = (double)x * 16.0;
    if (scaled >= (double)INT32_MAX) return INT32_MAX;
    if (scaled <= (double)INT32_MIN) return INT32_MIN;
    return (int32_t)lrint(scaled);
}

static uint32_t scrollMods(uint32_t phase, uint32_t momentumPhase) {
    return UI_WHEEL_PRECISE
        | (phase << UI_WHEEL_PHASE_SHIFT)
        | (momentumPhase << UI_WHEEL_MOMENTUM_SHIFT);
}

static BOOL validSurfaceGeometry(CGSize size, CGFloat scale) {
    return isfinite(size.width) && isfinite(size.height) &&
           size.width >= 1 && size.height >= 1 &&
           size.width <= (CGFloat)UINT32_MAX && size.height <= (CGFloat)UINT32_MAX &&
           isfinite((float)scale) && (float)scale > 0.0f;
}

// Mirrors ui.ios.keyboard_bits. Keep the same responder (including its
// selection and marked text) when the focused field changes keyboard.
static void applyKeyboardTraits(UITextField *input, uint16_t bits) {
    static const UIKeyboardType kinds[] = {
        UIKeyboardTypeDefault, UIKeyboardTypeURL, UIKeyboardTypeEmailAddress, UIKeyboardTypeWebSearch,
        UIKeyboardTypeASCIICapable, UIKeyboardTypePhonePad, UIKeyboardTypeNumberPad, UIKeyboardTypeDecimalPad
    };
    static const UITextAutocapitalizationType caps[] = {
        UITextAutocapitalizationTypeSentences, UITextAutocapitalizationTypeNone,
        UITextAutocapitalizationTypeWords, UITextAutocapitalizationTypeAllCharacters
    };
    static const UIReturnKeyType keys[] = {
        UIReturnKeyDone, UIReturnKeyGo, UIReturnKeySearch, UIReturnKeySend, UIReturnKeyNext, UIReturnKeyDefault
    };
    input.keyboardType = kinds[bits & 7u];
    input.autocapitalizationType = caps[(bits >> 3) & 3u];
    unsigned correction = (bits >> 5) & 3u;
    input.autocorrectionType = correction == 2 ? UITextAutocorrectionTypeDefault :
                               correction == 1 ? UITextAutocorrectionTypeYes : UITextAutocorrectionTypeNo;
    unsigned key = (bits >> 7) & 7u;
    input.returnKeyType = key < sizeof(keys) / sizeof(keys[0]) ? keys[key] : UIReturnKeyDone;
}

@implementation BloodSurface
+ (Class)layerClass { return CAMetalLayer.class; }
- (BOOL)canBecomeFirstResponder { return YES; }

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    // Blood paints the glyphs. UIKit supplies its keyboard, handles and edit actions.
    _input = [[BloodInput alloc] initWithFrame:CGRectZero];
    _input.textColor = UIColor.clearColor;
    applyKeyboardTraits(_input, 0);
    _input.isAccessibilityElement = NO;
    _input.delegate = self;
    _editMenu = [[UIEditMenuInteraction alloc] initWithDelegate:nil];
    [_input addInteraction:_editMenu];
    UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(holdField:)];
    hold.cancelsTouchesInView = NO;
    hold.allowableMovement = 7;
    [self addGestureRecognizer:hold];
    [self addSubview:_input];
    [self addGestureRecognizer:[[UIHoverGestureRecognizer alloc] initWithTarget:self action:@selector(hover:)]];
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(edited:) name:UITextFieldTextDidChangeNotification object:_input];
    [nc addObserver:self selector:@selector(suspend:) name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(resume:) name:UIApplicationDidBecomeActiveNotification object:nil];
    return self;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    [_link invalidate];
    _link = nil;
    if (!self.window) {
        [self clearActiveTextInputResponder];
        [self suspend:nil];
        return;
    }
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    _link.paused = YES;
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    [self resume:nil];
}

- (void)dealloc {
    [self clearActiveTextInputResponder];
    if (_handle) blood_ios_close(_handle);
    if (_renderer) ui_metal_destroy(_renderer);
}

- (void)clearFling {
    _flingActive = NO;
    _flingStarted = NO;
    _flingVelocity = CGPointZero;
    _flingRemainder = CGPointZero;
    _flingTime = 0;
}

// Returns NO only when a terminal Scroll was attempted and send: returned NO.
- (BOOL)stopFlingWithPhase:(uint32_t)momentumPhase atNs:(uint64_t)nowNs {
    BOOL notify = _flingActive && _flingStarted && momentumPhase != UI_WHEEL_PHASE_NONE;
    [self clearFling];
    if (!notify) {
        [self updateLinkPaused];
        return YES;
    }
    if (![self send:Scroll mods:scrollMods(UI_WHEEL_PHASE_NONE, momentumPhase)
                  a:0 b:0 text:nil atNs:nowNs]) {
        [self updateLinkPaused];
        return NO;
    }
    return YES;
}

- (void)updateLinkPaused {
    _link.paused = _suspended ||
        (!_retry && !_pendingResize && !_flingActive && !_wantsFrame);
}

// Returns NO only when a pending terminal Scroll was attempted and send: returned NO.
- (BOOL)flushPendingScrollEnd {
    uint32_t mods = _pendingScrollEndMods;
    if (!mods) return YES;
    _pendingScrollEndMods = 0;
    if (!_renderer) return YES;
    if (![self send:Scroll mods:mods a:0 b:0 text:nil]) {
        if (!_suspended && !blood_last_trap_code()) _pendingScrollEndMods = mods;
        return NO;
    }
    return YES;
}

- (void)suspend:(NSNotification *)notification {
    (void)notification;
    if (_dragging) {
        _pendingScrollEndMods = scrollMods(UI_WHEEL_PHASE_CANCELLED, UI_WHEEL_PHASE_NONE);
    } else if (_flingActive && _flingStarted) {
        _pendingScrollEndMods = scrollMods(UI_WHEEL_PHASE_NONE, UI_WHEEL_PHASE_ENDED);
    }
    _finger = nil;
    _controlDrag = NO;
    _dragging = NO;
    _hasVelocity = NO;
    _velocity = CGPointZero;
    _pendingResize = NO;
    _retry = NO;
    _wantsFrame = NO;
    [self clearFling];
    _suspended = YES;
    _link.paused = YES;
}

- (void)resume:(NSNotification *)notification {
    (void)notification;
    _suspended = NO;
    _size = CGSizeZero;
    [self setNeedsLayout];
}

- (void)applyResize:(CGSize)size scale:(CGFloat)scale {
    _pendingResize = NO;
    if (_suspended || !self.window || !validSurfaceGeometry(size, scale)) {
        [self updateLinkPaused];
        return;
    }
    if (!_handle) {
        NSData *data = [NSData dataWithContentsOfURL:_snapshotURL];
        _handle = blood_ios_open(data.bytes, data.length);
        if (!_handle) { NSLog(@"Cannot open Blood snapshot: %s", blood_last_trap_msg()); return; }
    }
    BOOL wasFlushing = _flushingResize;
    _flushingResize = YES;
    BOOL changed = !CGSizeEqualToSize(_size, size) || _scale != scale;
    // Release a scroll or fling interrupted by suspend before resizing or delivering Resize.
    if (_pendingScrollEndMods) {
        BOOL ok = [self flushPendingScrollEnd];
        if (!ok || _suspended || !self.window) {
            _flushingResize = wasFlushing;
            [self updateLinkPaused];
            return;
        }
        if (_pendingResize) {
            size = _pendingSize;
            scale = _pendingScale;
            _pendingResize = NO;
            if (!validSurfaceGeometry(size, scale)) {
                _flushingResize = wasFlushing;
                [self updateLinkPaused];
                return;
            }
            changed = !CGSizeEqualToSize(_size, size) || _scale != scale;
        }
    }
    // End any active fling before resizing Metal so its frame stays at the old viewport size.
    if (changed && _flingActive) {
        if (_renderer) {
            BOOL ok = [self stopFlingWithPhase:UI_WHEEL_PHASE_ENDED
                                          atNs:(uint64_t)(CACurrentMediaTime() * 1e9)];
            if (!ok || _suspended || !self.window) {
                _flushingResize = wasFlushing;
                [self updateLinkPaused];
                return;
            }
            if (_pendingResize) {
                size = _pendingSize;
                scale = _pendingScale;
                _pendingResize = NO;
                if (!validSurfaceGeometry(size, scale)) {
                    _flushingResize = wasFlushing;
                    [self updateLinkPaused];
                    return;
                }
                changed = !CGSizeEqualToSize(_size, size) || _scale != scale;
            }
        } else {
            [self clearFling];
        }
    }
    if (_renderer && !changed) {
        _flushingResize = wasFlushing;
        [self updateLinkPaused];
        return;
    }
    if (!_renderer) {
        _renderer = ui_metal_create((__bridge void *)self.layer, size.width, size.height, scale,
                                    false);
        if (!_renderer) {
            NSLog(@"Cannot initialize Metal");
            _flushingResize = wasFlushing;
            return;
        }
    } else {
        ui_metal_resize(_renderer, size.width, size.height, scale);
    }
    _size = size;
    _scale = scale;
    uint32_t mods = _finger ? ResizeKeepTouch : 0;
    if (![self send:Resize mods:mods a:fixed(size.width) b:fixed(size.height) text:nil] &&
        !_suspended && !blood_last_trap_code()) {
        _retry = YES;
    }
    _flushingResize = wasFlushing;
    if (_pendingResize && _handle && _renderer &&
        CGSizeEqualToSize(_size, _pendingSize) && _scale == _pendingScale) {
        _pendingResize = NO;
    }
    if (!wasFlushing) [self updateLinkPaused];
}

- (void)flushPendingResize {
    if (!_pendingResize || _inFlight || _suspended || _deferResizeFlush) return;
    [self applyResize:_pendingSize scale:_pendingScale];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGSize size = CGSizeMake(floor(self.bounds.size.width), floor(self.bounds.size.height));
    CGFloat scale = self.window.screen.scale;
    if (_suspended || !self.window || !validSurfaceGeometry(size, scale)) return;
    // Record reentrant geometry before the equality shortcut so A->B->A drops stale B.
    if (_inFlight || _flushingResize || _deferResizeFlush) {
        _pendingResize = YES;
        _pendingSize = size;
        _pendingScale = scale;
        return;
    }
    if (_handle && _renderer && CGSizeEqualToSize(_size, size) && _scale == scale) {
        _pendingResize = NO;
        return;
    }
    [self applyResize:size scale:scale];
}

- (void)stepFlingAt:(CFTimeInterval)now {
    if (!isfinite(now) || now <= 0) now = CACurrentMediaTime();
    if (!isfinite(_flingTime) || _flingTime <= 0 || now <= _flingTime) {
        _flingTime = now;
        [self updateLinkPaused];
        return;
    }
    double dt = now - _flingTime;
    _flingTime = now;
    if (dt > kScrollMaxStepDt) dt = kScrollMaxStepDt;

    const double lambda = -1000.0 * log(kScrollDecelPerMs);
    double factor = pow(kScrollDecelPerMs, dt * 1000.0);
    double vx0 = _flingVelocity.x;
    double vy0 = _flingVelocity.y;
    double vx1 = vx0 * factor;
    double vy1 = vy0 * factor;
    double dx = (vx0 - vx1) / lambda + _flingRemainder.x;
    double dy = (vy0 - vy1) / lambda + _flingRemainder.y;
    if (!isfinite(vx1) || !isfinite(vy1) || !isfinite(dx) || !isfinite(dy)) {
        [self stopFlingWithPhase:UI_WHEEL_PHASE_ENDED
                            atNs:(uint64_t)(CACurrentMediaTime() * 1e9)];
        return;
    }

    int32_t ax = fixed((CGFloat)dx);
    int32_t ay = fixed((CGFloat)dy);
    _flingRemainder = CGPointMake((CGFloat)(dx - (double)ax / 16.0),
                                  (CGFloat)(dy - (double)ay / 16.0));
    _flingVelocity = CGPointMake((CGFloat)vx1, (CGFloat)vy1);

    if (hypot(vx1, vy1) < kScrollStopVelocity) {
        BOOL wasStarted = _flingStarted;
        [self clearFling];
        BOOL sent = NO;
        if (wasStarted) {
            sent = [self send:Scroll mods:scrollMods(UI_WHEEL_PHASE_NONE, UI_WHEEL_PHASE_ENDED)
                            a:ax b:ay text:nil];
        } else if (ax != 0 || ay != 0) {
            sent = [self send:Scroll mods:scrollMods(UI_WHEEL_PHASE_NONE, UI_WHEEL_PHASE_BEGAN)
                            a:ax b:ay text:nil];
            if (sent) {
                sent = [self send:Scroll mods:scrollMods(UI_WHEEL_PHASE_NONE, UI_WHEEL_PHASE_ENDED)
                                a:0 b:0 text:nil];
            }
        } else {
            sent = [self send:Tick mods:0 a:fixed(_size.width) b:fixed(_size.height) text:nil];
        }
        if (!sent) [self updateLinkPaused];
        return;
    }

    BOOL sent = NO;
    if (ax != 0 || ay != 0) {
        uint32_t phase = _flingStarted ? UI_WHEEL_PHASE_CHANGED : UI_WHEEL_PHASE_BEGAN;
        _flingStarted = YES;
        sent = [self send:Scroll mods:scrollMods(UI_WHEEL_PHASE_NONE, phase) a:ax b:ay text:nil];
    } else {
        sent = [self send:Tick mods:0 a:fixed(_size.width) b:fixed(_size.height) text:nil];
    }
    if (!sent) [self updateLinkPaused];
}

- (void)tick:(CADisplayLink *)link {
    if (_pendingResize) {
        [self flushPendingResize];
        return;
    }
    if (_retry) {
        uint32_t mods = _finger ? ResizeKeepTouch : 0;
        [self send:Resize mods:mods a:fixed(_size.width) b:fixed(_size.height) text:nil];
        return;
    }
    if (_flingActive) {
        CFTimeInterval now = 0;
        if (link && isfinite(link.targetTimestamp) && link.targetTimestamp > 0) {
            now = link.targetTimestamp;
        } else if (link && isfinite(link.timestamp) && link.timestamp > 0) {
            now = link.timestamp;
        }
        [self stepFlingAt:now];
        return;
    }
    [self send:Tick mods:0 a:fixed(_size.width) b:fixed(_size.height) text:nil];
}

- (NSRange)selection {
    NSString *current = _input.text ?: @"";
    UITextRange *r = _input.selectedTextRange;
    if (!r) return NSMakeRange(current.length, 0);
    NSInteger start = [_input offsetFromPosition:_input.beginningOfDocument toPosition:r.start];
    NSInteger len = [_input offsetFromPosition:r.start toPosition:r.end];
    if (start < 0) start = 0;
    if (len < 0) len = 0;
    NSUInteger uStart = MIN((NSUInteger)start, current.length);
    NSUInteger uLen = MIN((NSUInteger)len, current.length - uStart);
    return NSMakeRange(uStart, uLen);
}

// Mirrors Blood's focused field text and selection into the hidden UITextField.
- (void)mirror:(BOOL)edited {
    if (!_fieldText) return;
    if (!CGRectEqualToRect(_input.frame, _editorFrame)) _input.frame = _editorFrame;
    if (_editorFont > 0 && _editorFont != _input.font.pointSize) {
        _input.font = [UIFont systemFontOfSize:_editorFont];
    }
    if (_mirrored != _field || CGRectIsEmpty(_editorFrame)) [_editMenu dismissMenu];
    if (_keyboardTraits != _appliedKeyboardTraits) {
        _appliedKeyboardTraits = _keyboardTraits;
        applyKeyboardTraits(_input, _keyboardTraits);
        if (_input.isFirstResponder) [_input reloadInputViews];
    }
    BOOL switched = _mirrored != _field;
    if (!switched && _mirroredStamp == _fieldStamp && _input.markedTextRange) return;
    NSString *current = _input.text ?: @"";
    NSRange at = _fieldSelection;
    if (edited && !switched) {
        // Keep UIKit's caret after an edit; if the app filtered the text, preserve distance from the end.
        at = [self selection];
        if (![current isEqualToString:_fieldText]) {
            NSUInteger tail = current.length >= NSMaxRange(at) ? current.length - NSMaxRange(at) : 0;
            at = NSMakeRange(_fieldText.length > tail ? _fieldText.length - tail : 0, 0);
        }
    }
    BOOL replaced = switched || ![current isEqualToString:_fieldText];
    if (replaced) _input.text = _fieldText;
    _mirrored = _field;
    _mirroredStamp = _fieldStamp;
    NSUInteger n = _fieldText.length;
    NSUInteger start = MIN(at.location, n);
    NSUInteger end = MIN(NSMaxRange(at), n);
    NSRange clamped = NSMakeRange(start, end >= start ? end - start : 0);
    if (!replaced && NSEqualRanges(clamped, [self selection])) return;
    UITextPosition *a = [_input positionFromPosition:_input.beginningOfDocument offset:(NSInteger)clamped.location];
    UITextPosition *b = [_input positionFromPosition:_input.beginningOfDocument offset:(NSInteger)NSMaxRange(clamped)];
    if (a && b) _input.selectedTextRange = [_input textRangeFromPosition:a toPosition:b];
}

- (void)clearActiveTextInputResponder {
    BloodElement *prev = _inputElement;
    if (!prev) return;
    setTextInputResponder(prev, nil);
    _inputElement = nil;
}

// Connects the hidden UITextField solely to the currently focused, mirrored,
// enabled, editable text-field element so inactive fields never share it.
- (void)syncActiveTextInputResponder {
    BloodElement *target = nil;
    if (self.window && _wantsKeyboard && _input.isFirstResponder && _field && _mirrored == _field) {
        BloodElement *candidate = (BloodElement *)_elements[@(_field)];
        if (candidate && candidate.role == UI_A11Y_ROLE_TEXT_FIELD && !candidate.readOnly &&
            !(candidate.accessibilityTraits & UIAccessibilityTraitNotEnabled)) {
            target = candidate;
        }
    }
    BloodElement *prev = _inputElement;
    if (prev == target) return;
    if (prev) setTextInputResponder(prev, nil);
    if (target) setTextInputResponder(target, _input);
    _inputElement = target;
}

// Defers opening/closing the software keyboard while a touch is active so
// keyboardLayoutGuide resizes never cancel an in-flight button press or drag.
- (void)syncKeyboard:(BOOL)edited {
    if (_wantsKeyboard) {
        _mirroring = YES;
        if (_input.isFirstResponder) {
            [self mirror:edited];
        } else if (!_finger) {
            [self mirror:NO];
            if ([_input becomeFirstResponder]) [self mirror:NO];
        }
        _mirroring = NO;
    } else if (!_finger && (_input.isFirstResponder || _input.hasText || _mirrored)) {
        _mirroring = YES;
        if (_input.isFirstResponder) [_input resignFirstResponder];
        _input.text = @"";
        _mirrored = 0;
        _input.frame = CGRectZero;
        [_editMenu dismissMenu];
        _mirroring = NO;
    }
    [self syncActiveTextInputResponder];
}

- (BOOL)send:(uint32_t)kind mods:(uint32_t)mods a:(int32_t)a b:(int32_t)b text:(NSData *)text {
    return [self send:kind mods:mods a:a b:b text:text
                 atNs:(uint64_t)(CACurrentMediaTime() * 1e9)];
}

- (BOOL)send:(uint32_t)kind mods:(uint32_t)mods a:(int32_t)a b:(int32_t)b
        text:(NSData *)text atNs:(uint64_t)nowNs {
    if (_suspended || !_renderer || !_handle || !NSThread.isMainThread) return NO;
    if (_inFlight) {
        if (kind == Resize) {
            _pendingResize = YES;
            _pendingSize = CGSizeMake((CGFloat)a / 16.0, (CGFloat)b / 16.0);
            _pendingScale = _scale;
        }
        return NO;
    }
    uint64_t handle = _handle;
    NSNumber *key = @(handle);
    NSMapTable<NSNumber *, BloodSurface *> *active = activeSurfaces();
    if ([active objectForKey:key]) return NO;
    if (kind == Resize) _retry = NO;
    _inFlight = YES;
    [active setObject:self forKey:key];
    uint32_t requests = blood_ios_event(handle, kind, mods, a, b, nowNs,
                                        UIAccessibilityIsReduceMotionEnabled(),
                                        text.bytes, text.length);
    if ([active objectForKey:key] == self) [active removeObjectForKey:key];
    _inFlight = NO;
    if (blood_last_trap_code()) {
        NSLog(@"Blood frame failed: %s", blood_last_trap_msg());
        [self clearActiveTextInputResponder];
        [self clearFling];
        _pendingResize = NO;
        _pendingScrollEndMods = 0;
        _retry = NO;
        _wantsFrame = NO;
        _link.paused = YES;
        return NO;
    }
    _wantsFrame = (requests & WantsFrame) != 0;
    [self updateLinkPaused];
    _fieldTap = _finger && (requests & FieldTap) != 0;
    if (kind == Down && _finger) _controlDrag = (requests & Dragging) != 0;
    else if (!_finger) _controlDrag = NO;
    if (requests & Snapshot) {
        NSMutableData *data = [NSMutableData dataWithLength:8192];
        uint64_t n = blood_ios_snapshot(_handle, data.mutableBytes, data.length);
        if (n > data.length) {
            data.length = n;
            n = blood_ios_snapshot(_handle, data.mutableBytes, data.length);
        }
        NSError *error = nil;
        if (n && n <= data.length) data.length = n;
        if (!n || n > data.length || ![data writeToURL:_snapshotURL options:NSDataWritingAtomic error:&error])
            NSLog(@"Cannot save Blood snapshot: %@", error);
    }
    _editorBytes = requests >> 8;
    _wantsKeyboard = (requests & WantsKeyboard) != 0;
    [self syncKeyboard:kind == UI_EV_COMMIT || kind == UI_EV_PREEDIT];
    if (_pendingResize && !_suspended && !_flushingResize && !_deferResizeFlush) {
        [self flushPendingResize];
    }
    return YES;
}

- (void)point:(uint32_t)kind at:(CGPoint)p {
    [self send:kind mods:0 a:fixed(p.x) b:fixed(p.y) text:nil];
}
- (void)hover:(UIHoverGestureRecognizer *)recognizer {
    if (!_finger) [self point:Move at:recognizer.state == UIGestureRecognizerStateEnded ? CGPointMake(-1, -1) : [recognizer locationInView:self]];
}
- (void)recordVelocityAt:(CGPoint)p time:(NSTimeInterval)t {
    if (!isfinite(t) || !isfinite(_lastSampleTime) || t < _lastSampleTime) {
        _velocity = CGPointZero;
        _hasVelocity = NO;
        if (isfinite(t)) {
            _samplePoint = p;
            _lastSampleTime = t;
        }
        return;
    }
    double dt = t - _lastSampleTime;
    if (dt > kScrollStaleDt) {
        _velocity = CGPointZero;
        _hasVelocity = NO;
        _samplePoint = p;
        _lastSampleTime = t;
        return;
    }
    if (dt < kScrollMinDt) return;
    double dx = p.x - _samplePoint.x;
    double dy = p.y - _samplePoint.y;
    if (dx == 0.0 && dy == 0.0) {
        if (!isfinite(_lastMoveTime) || t - _lastMoveTime > kScrollStaleDt) {
            _velocity = CGPointZero;
            _hasVelocity = NO;
        }
        return;
    }
    double vx = dx / dt;
    double vy = dy / dt;
    if (!isfinite(vx) || !isfinite(vy)) {
        _velocity = CGPointZero;
        _hasVelocity = NO;
        _samplePoint = p;
        _lastSampleTime = t;
        return;
    }
    double speed = hypot(vx, vy);
    if (speed > kScrollMaxVelocity) {
        double s = kScrollMaxVelocity / speed;
        vx *= s;
        vy *= s;
    }
    if (_hasVelocity) {
        double alpha = 1.0 - exp(-dt / kScrollVelocityTau);
        _velocity.x += (CGFloat)((vx - _velocity.x) * alpha);
        _velocity.y += (CGFloat)((vy - _velocity.y) * alpha);
    } else {
        _velocity = CGPointMake((CGFloat)vx, (CGFloat)vy);
        _hasVelocity = YES;
    }
    _samplePoint = p;
    _lastSampleTime = t;
    _lastMoveTime = t;
}
- (void)showFieldMenuAt:(CGPoint)point selectWord:(BOOL)selectWord {
    if (!_wantsKeyboard || !_input.isFirstResponder || !_field || _mirrored != _field ||
        _input.markedTextRange || CGRectIsEmpty(_input.frame)) return;
    if (selectWord && _input.hasText && ![self selection].length) [_input select:nil];
    CGPoint local = [_input convertPoint:point fromView:self];
    local.x = MAX(0, MIN(local.x, _input.bounds.size.width));
    local.y = CGRectGetMidY(_input.bounds);
    [_editMenu presentEditMenuWithConfiguration:
        [UIEditMenuConfiguration configurationWithIdentifier:nil sourcePoint:local]];
}

- (void)holdField:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan || !_finger || !_fieldTap ||
        _dragging || _controlDrag || _suspended) return;
    // Commit the deferred tap while still held. Its physical lift must not
    // deliver a second Up or undo the word selection.
    _finger = nil;
    if ([self send:Up mods:0 a:fixed(_origin.x) b:fixed(_origin.y) text:nil]) {
        [self showFieldMenuAt:_origin selectWord:NO];
    }
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    UITouch *touch = touches.anyObject;
    if (!touch) return;
    CGPoint p = [touch locationInView:self];
    if (!isfinite(p.x) || !isfinite(p.y)) return;
    _finger = touch;
    _origin = _previous = _samplePoint = p;
    _dragging = _controlDrag = _hasVelocity = NO;
    _velocity = CGPointZero;
    _lastSampleTime = _lastMoveTime = isfinite(touch.timestamp) ? touch.timestamp : 0;
    if (_pendingScrollEndMods) {
        [self flushPendingScrollEnd];
    }
    uint64_t nowNs = (uint64_t)(CACurrentMediaTime() * 1e9);
    if (_flingActive) {
        // Keep Cancelled and Down adjacent so a reentrant resize cannot disarm stop-tap absorption.
        BOOL wasDeferring = _deferResizeFlush;
        _deferResizeFlush = YES;
        [self stopFlingWithPhase:UI_WHEEL_PHASE_CANCELLED atNs:nowNs];
        _deferResizeFlush = wasDeferring;
    }
    [self send:Down mods:0 a:fixed(_origin.x) b:fixed(_origin.y) text:nil atNs:nowNs];
}
- (void)track:(UITouch *)touch ending:(BOOL)ending {
    CGPoint p = [touch locationInView:self];
    if (!isfinite(p.x) || !isfinite(p.y)) {
        _velocity = CGPointZero;
        _hasVelocity = NO;
        if (ending && _dragging) {
            [self send:Scroll mods:scrollMods(UI_WHEEL_PHASE_ENDED, UI_WHEEL_PHASE_NONE)
                     a:0 b:0 text:nil];
        }
        return;
    }
    if (_controlDrag) {
        if (!CGPointEqualToPoint(p, _previous)) {
            _previous = p;
            [self point:Move at:p];
        }
        return;
    }
    [self recordVelocityAt:p time:touch.timestamp];
    BOOL began = NO;
    if (!_dragging && hypot(p.x - _origin.x, p.y - _origin.y) > 7) {
        _dragging = YES;
        began = YES;
        [self point:UI_EV_BLUR at:_origin];
    }
    if (_dragging) {
        // EV_SCROLL uses content-motion sign (+a right, +b down, matching AppKit).
        int32_t ax = fixed(p.x - _previous.x);
        int32_t ay = fixed(p.y - _previous.y);
        _previous = p;
        if (ending) {
            if (began || ax != 0 || ay != 0) {
                uint32_t phase = began ? UI_WHEEL_PHASE_BEGAN : UI_WHEEL_PHASE_CHANGED;
                [self send:Scroll mods:scrollMods(phase, UI_WHEEL_PHASE_NONE)
                         a:ax b:ay text:nil];
            }
            [self send:Scroll mods:scrollMods(UI_WHEEL_PHASE_ENDED, UI_WHEEL_PHASE_NONE)
                     a:0 b:0 text:nil];
        } else {
            uint32_t phase = began ? UI_WHEEL_PHASE_BEGAN : UI_WHEEL_PHASE_CHANGED;
            [self send:Scroll mods:scrollMods(phase, UI_WHEEL_PHASE_NONE) a:ax b:ay text:nil];
        }
    }
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (_finger && [touches containsObject:_finger]) [self track:_finger ending:NO];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (!_finger || ![touches containsObject:_finger]) return;
    UITouch *touch = _finger;
    [self track:touch ending:YES];
    BOOL wasDragging = _dragging;
    BOOL hasVel = _hasVelocity;
    CGPoint vel = _velocity;
    NSTimeInterval lastMove = _lastMoveTime;
    NSTimeInterval endTime = touch.timestamp;
    BOOL doubleTap = _fieldTap && touch.tapCount == 2;
    _finger = nil;
    _controlDrag = NO;
    _dragging = NO;
    _hasVelocity = NO;
    _velocity = CGPointZero;
    if (!wasDragging) {
        CGPoint p = [touch locationInView:self];
        if ([self send:Up mods:0 a:fixed(p.x) b:fixed(p.y) text:nil] && doubleTap) {
            [self showFieldMenuAt:p selectWord:YES];
        }
        return;
    }
    BOOL fresh = hasVel && isfinite(endTime) && isfinite(lastMove) &&
                 endTime >= lastMove && (endTime - lastMove) <= kScrollStaleDt;
    if (fresh && isfinite(vel.x) && isfinite(vel.y) &&
        hypot(vel.x, vel.y) >= kScrollMinFlingVelocity &&
        !_suspended && _renderer && _handle && !blood_last_trap_code()) {
        _flingVelocity = vel;
        _flingRemainder = CGPointZero;
        _flingTime = endTime > 0 ? endTime : CACurrentMediaTime();
        _flingActive = YES;
        _flingStarted = NO;
        [self updateLinkPaused];
    }
    [self syncKeyboard:NO];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (!_finger || (touches && ![touches containsObject:_finger])) return;
    BOOL wasDragging = _dragging;
    _finger = nil;
    _controlDrag = NO;
    _dragging = NO;
    _hasVelocity = NO;
    _velocity = CGPointZero;
    [self clearFling];
    if (wasDragging) {
        [self send:Scroll mods:scrollMods(UI_WHEEL_PHASE_CANCELLED, UI_WHEEL_PHASE_NONE)
                 a:0 b:0 text:nil];
    }
    [self point:UI_EV_BLUR at:_origin];
}
- (BOOL)accessibilityScroll:(UIAccessibilityScrollDirection)direction {
    if (direction != UIAccessibilityScrollDirectionDown && direction != UIAccessibilityScrollDirectionUp) return NO;
    if (_flingActive) {
        BOOL ok = [self stopFlingWithPhase:UI_WHEEL_PHASE_ENDED
                                      atNs:(uint64_t)(CACurrentMediaTime() * 1e9)];
        if (!ok || _suspended) return NO;
    }
    [self point:Move at:CGPointMake(_size.width / 2, _size.height / 2)];
    CGFloat delta = _size.height / 3 * (direction == UIAccessibilityScrollDirectionDown ? -1 : 1);
    [self send:Scroll mods:0 a:0 b:fixed(delta) text:nil];
    UIAccessibilityPostNotification(UIAccessibilityPageScrolledNotification, nil);
    return YES;
}
- (void)textFieldDidChangeSelection:(UITextField *)field {
    if (_mirroring || _inFlight || !_wantsKeyboard || _mirrored != _field || !_fieldText || field.markedTextRange) return;
    NSString *current = field.text ?: @"";
    if (![current isEqualToString:_fieldText]) return;
    NSRange r = [self selection];
    if (!NSEqualRanges(r, _fieldSelection)) {
        _fieldSelection = r;
        [self send:Select mods:0 a:(int32_t)r.location b:(int32_t)NSMaxRange(r) text:nil];
    }
}
- (void)edited:(NSNotification *)notification {
    (void)notification;
    if (_mirroring || _inFlight || !_wantsKeyboard || !_field || _mirrored != _field ||
        _mirroredStamp != _fieldStamp) return;
    NSString *value = _input.text ?: @"";
    UITextRange *mark = _input.markedTextRange;
    if (mark) {
        NSInteger start = [_input offsetFromPosition:_input.beginningOfDocument toPosition:mark.start];
        NSInteger end = [_input offsetFromPosition:_input.beginningOfDocument toPosition:mark.end];
        if (start < 0 || end < start || (NSUInteger)end > value.length) return;
        NSString *marked = [value substringWithRange:NSMakeRange(start, end - start)];
        NSRange sel = [self selection];
        NSInteger lo = MAX(0, (NSInteger)sel.location - start);
        NSInteger hi = MAX(0, (NSInteger)NSMaxRange(sel) - start);
        [self send:UI_EV_PREEDIT mods:_mirroredStamp a:(int32_t)lo b:(int32_t)hi
              text:[marked dataUsingEncoding:NSUTF8StringEncoding]];
        return;
    }
    NSData *text = [value dataUsingEncoding:NSUTF8StringEncoding];
    if (!text || text.length > INT32_MAX) return;
    [self send:UI_EV_COMMIT mods:_mirroredStamp a:(int32_t)text.length b:0 text:text];
    [self textFieldDidChangeSelection:_input];
}
- (BOOL)textField:(UITextField *)field shouldChangeCharactersInRange:(NSRange)range replacementString:(NSString *)replacement {
    NSString *current = field.text ?: @"";
    if (range.location > current.length || range.length > current.length - range.location) return NO;
    // Match ui.field_single_line before checking the UTF-8 budget. Return
    // remains a key action in textFieldShouldReturn, separate from a paste.
    NSString *clean = [replacement stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    clean = [[clean componentsSeparatedByCharactersInSet:
              [NSCharacterSet characterSetWithCharactersInString:@"\r\n\t\u0085\u2028\u2029"]]
             componentsJoinedByString:@" "];
    NSString *value = [current stringByReplacingCharactersInRange:range withString:clean];
    NSUInteger oldBytes = [current lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    NSUInteger newBytes = [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (newBytes > _editorBytes && newBytes >= oldBytes) return NO;
    if ([clean isEqualToString:replacement]) return YES;
    if (_mirroring || _inFlight || field != _input || !_wantsKeyboard || !_field) return NO;
    // UITextField's delegate cannot substitute a string. Apply it once, restore
    // the post-insertion caret and suppress UIKit's original replacement.
    _mirroring = YES;
    field.text = value;
    UITextPosition *end = [field positionFromPosition:field.beginningOfDocument
                                              offset:(NSInteger)(range.location + clean.length)];
    if (end) field.selectedTextRange = [field textRangeFromPosition:end toPosition:end];
    _mirroring = NO;
    [self edited:nil];
    return NO;
}
- (BOOL)textFieldShouldReturn:(UITextField *)field {
    if (!field.markedTextRange) [self send:Key mods:0 a:UI_KEY_ENTER b:0 text:nil];
    return NO;
}
- (void)textFieldDidBeginEditing:(UITextField *)field {
    if (field == _input) [self syncActiveTextInputResponder];
}
- (void)textFieldDidEndEditing:(UITextField *)field {
    if (field == _input) [self clearActiveTextInputResponder];
}
- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    UIKey *key = presses.anyObject.key;
    if (key && (key.keyCode == UIKeyboardHIDUsageKeyboardEscape || key.keyCode == UIKeyboardHIDUsageKeyboardTab ||
                key.keyCode == UIKeyboardHIDUsageKeyboardReturnOrEnter)) {
        int code = key.keyCode == UIKeyboardHIDUsageKeyboardEscape ? UI_KEY_ESCAPE :
            key.keyCode == UIKeyboardHIDUsageKeyboardTab ? UI_KEY_TAB : UI_KEY_ENTER;
        [self send:Key mods:key.modifierFlags & UIKeyModifierShift ? 2 : 0 a:code b:0 text:nil];
    } else [super pressesBegan:presses withEvent:event];
}
@end

@implementation BloodViewController {
    NSURL *_url;
}
- (instancetype)initWithSnapshotURL:(NSURL *)url {
    if ((self = [super initWithNibName:nil bundle:nil])) _url = url;
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    BloodSurface *surface = [[BloodSurface alloc] initWithFrame:CGRectZero];
    surface.snapshotURL = _url;
    surface.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:surface];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [surface.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [surface.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [surface.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [surface.bottomAnchor constraintEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor]
    ]];
}
@end
