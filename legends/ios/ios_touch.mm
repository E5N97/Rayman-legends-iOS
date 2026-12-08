// ios_touch.mm - on-screen controls (ios_touch.h). The left half of the screen is the stick: it appears where the
// thumb lands and follows it. On the right, ✕ ○ □ △ (the game shows PlayStation prompts), R2 (run) and Options.
// A thumb can slide from one button to the next. Touches anywhere else pass through to what's under.
#import <GameController/GameController.h>
#import <UIKit/UIKit.h>

#include <algorithm>
#include <atomic>
#include <cmath>

#include "ios_touch.h"

namespace {

constexpr uint16_t kA = 0x1000, kB = 0x2000, kX = 0x4000, kY = 0x8000, kStart = 0x0010;
constexpr uint16_t kRunTrigger = 0xFFFF;  // R2: a trigger, not a button bit
constexpr CGFloat kStickRadius = 56;

bool input_device_connected() {
    for (GCController *c in GCController.controllers)
        if (c.extendedGamepad)
            return true;
    return GCKeyboard.coalescedKeyboard != nil;
}

UIVisualEffectView *glass(CGFloat size) {
    UIVisualEffect *effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
    if (@available(iOS 26.0, *)) {
        UIGlassEffect *g = [UIGlassEffect effectWithStyle:UIGlassEffectStyleClear];
        g.interactive = YES;
        effect = g;
    }
    UIVisualEffectView *v = [[UIVisualEffectView alloc] initWithEffect:effect];
    v.frame = CGRectMake(0, 0, size, size);
    v.layer.cornerRadius = size / 2;
    v.layer.cornerCurve = kCACornerCurveContinuous;
    v.clipsToBounds = YES;
    v.userInteractionEnabled = NO;
    return v;
}

}  // namespace

@interface RLTouchButton : NSObject
@property(nonatomic) uint16_t mask;
@property(nonatomic, strong) UIVisualEffectView *view;
@end
@implementation RLTouchButton
@end

@implementation RLTouchPad {
    NSArray<RLTouchButton *> *_buttons;
    UIVisualEffectView *_stickBase, *_stickKnob;
    UITouch *_stickTouch;
    CGPoint _stickOrigin;
    NSMapTable<UITouch *, RLTouchButton *> *_held;
    std::atomic<uint16_t> _pressed;
    std::atomic<uint8_t> _run;
    std::atomic<int16_t> _lx, _ly;
    std::atomic<bool> _shown;
    NSTimer *_watchdog;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame]))
        return nil;
    self.multipleTouchEnabled = YES;
    self.backgroundColor = UIColor.clearColor;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _held = [NSMapTable strongToStrongObjectsMapTable];
    _pressed = 0;
    _run = 0;
    _lx = 0;
    _ly = 0;
    _shown = false;

    _stickBase = glass(kStickRadius * 2);
    _stickKnob = glass(52);
    _stickKnob.alpha = 0.95;
    [self addSubview:_stickBase];
    [self addSubview:_stickKnob];

    NSMutableArray *buttons = [NSMutableArray array];
    auto add = [&](uint16_t mask, NSString *symbol, NSString *text, CGFloat size) {
        RLTouchButton *b = [RLTouchButton new];
        b.mask = mask;
        b.view = glass(size);
        UIImageView *icon = nil;
        UILabel *label = nil;
        if (symbol) {
            icon = [[UIImageView alloc]
                initWithImage:[UIImage systemImageNamed:symbol
                                      withConfiguration:[UIImageSymbolConfiguration
                                                            configurationWithPointSize:size * 0.36
                                                                                weight:UIImageSymbolWeightBold]]];
            icon.tintColor = UIColor.whiteColor;
            icon.center = CGPointMake(size / 2, size / 2);
            [b.view.contentView addSubview:icon];  // never the effect view itself (UIKit throws)
        } else {
            label = [UILabel new];
            label.text = text;
            label.font = [UIFont systemFontOfSize:size * 0.3 weight:UIFontWeightBold];
            label.textColor = UIColor.whiteColor;
            [label sizeToFit];
            label.center = CGPointMake(size / 2, size / 2);
            [b.view.contentView addSubview:label];
        }
        [self addSubview:b.view];
        [buttons addObject:b];
    };
    add(kA, @"xmark", nil, 72);
    add(kB, @"circle", nil, 72);
    add(kX, @"square", nil, 72);
    add(kY, @"triangle", nil, 72);
    add(kRunTrigger, nil, @"R2", 60);
    add(kStart, @"line.3.horizontal", nil, 44);
    _buttons = buttons;

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    for (NSNotificationName n in @[ GCControllerDidConnectNotification, GCControllerDidDisconnectNotification,
                                     GCKeyboardDidConnectNotification, GCKeyboardDidDisconnectNotification ])
        [nc addObserver:self selector:@selector(refresh) name:n object:nil];
    // Leaving the app (the Helix bar, Control Center, a call) lets go of everything held.
    for (NSNotificationName n in @[ UIApplicationWillResignActiveNotification, UISceneWillDeactivateNotification ])
        [nc addObserver:self selector:@selector(releaseAll) name:n object:nil];
    [self refresh];
    // A touch whose end never reaches us (a gesture recognizer or the system took it) would hold the stick or a
    // button for good: 15 times a second, anything we hold that is no longer on the screen is let go.
    __weak RLTouchPad *weak = self;
    _watchdog = [NSTimer timerWithTimeInterval:1.0 / 15 repeats:YES block:^(NSTimer *timer) {
        RLTouchPad *pad = weak;
        if (!pad) {
            [timer invalidate];
            return;
        }
        [pad dropGoneTouches:nil];
    }];
    [NSRunLoop.mainRunLoop addTimer:_watchdog forMode:NSRunLoopCommonModes];
    return self;
}

static bool touch_gone(UITouch *t, NSSet<UITouch *> *live) {
    if (live && ![live containsObject:t])
        return true;
    return !t.window || t.phase == UITouchPhaseEnded || t.phase == UITouchPhaseCancelled;
}

// `live`: every touch on the screen now (an event's allTouches), or nil to judge by each touch's own phase.
- (void)dropGoneTouches:(NSSet<UITouch *> *)live {
    bool changed = false;
    if (_stickTouch && touch_gone(_stickTouch, live)) {
        _stickTouch = nil;
        _lx = 0;
        _ly = 0;
        [self setNeedsLayout];
        changed = true;
    }
    NSMutableArray<UITouch *> *gone = nil;
    for (UITouch *t in _held)
        if (touch_gone(t, live)) {
            if (!gone)
                gone = [NSMutableArray array];
            [gone addObject:t];
        }
    for (UITouch *t in gone)
        [_held removeObjectForKey:t];
    if (changed || gone)
        [self updateButtons];
}

- (void)dealloc {
    [_watchdog invalidate];
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (BOOL)active {
    return _shown.load();
}

- (void)refresh {
    const bool show = !input_device_connected();
    _shown = show;
    self.hidden = !show;
    if (!show)
        [self releaseAll];
}

- (void)releaseAll {
    [_held removeAllObjects];
    _stickTouch = nil;
    _pressed = 0;
    _run = 0;
    _lx = 0;
    _ly = 0;
    [self layoutSubviews];
    for (RLTouchButton *b in _buttons)
        b.view.transform = CGAffineTransformIdentity;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    const CGRect safe = UIEdgeInsetsInsetRect(self.bounds, self.safeAreaInsets);
    const CGFloat right = CGRectGetMaxX(safe) - 24, bottom = CGRectGetMaxY(safe) - 24;
    // The diamond: ✕ bottom, ○ right, □ left, △ top.
    const CGFloat gap = 76;
    const CGPoint centre = CGPointMake(right - 36 - gap, bottom - 36 - gap);
    const CGPoint at[] = {CGPointMake(centre.x, centre.y + gap), CGPointMake(centre.x + gap, centre.y),
                          CGPointMake(centre.x - gap, centre.y), CGPointMake(centre.x, centre.y - gap),
                          CGPointMake(right - 30, CGRectGetMinY(safe) + 110),
                          CGPointMake(right - 22, CGRectGetMinY(safe) + 34)};
    for (NSUInteger i = 0; i < _buttons.count; ++i)
        _buttons[i].view.center = at[i];
    // The stick rests at the bottom left; while held it sits where the thumb landed.
    const CGPoint rest = CGPointMake(CGRectGetMinX(safe) + 40 + kStickRadius, bottom - 20 - kStickRadius);
    const CGPoint base = _stickTouch ? _stickOrigin : rest;
    _stickBase.center = base;
    _stickBase.alpha = _stickTouch ? 0.9 : 0.55;
    _stickKnob.center = CGPointMake(base.x + _lx.load() / 32767.0 * kStickRadius,
                                    base.y - _ly.load() / 32767.0 * kStickRadius);
}

- (RLTouchButton *)buttonAt:(CGPoint)p {
    RLTouchButton *best = nil;
    CGFloat best_distance = 0;
    for (RLTouchButton *b in _buttons) {
        const CGFloat d = hypot(p.x - b.view.center.x, p.y - b.view.center.y);
        if (d <= b.view.bounds.size.width / 2 + 12 && (!best || d < best_distance)) {
            best = b;
            best_distance = d;
        }
    }
    return best;
}

// Touches on the stick's half or a button are ours; the rest pass through.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden)
        return nil;
    if (point.x < self.bounds.size.width * 0.45 || [self buttonAt:point])
        return self;
    return nil;
}

- (void)updateButtons {
    uint16_t pressed = 0;
    bool run = false;
    for (UITouch *t in _held) {
        RLTouchButton *b = [_held objectForKey:t];
        if (b.mask == kRunTrigger)
            run = true;
        else
            pressed |= b.mask;
    }
    _pressed = pressed;
    _run = run ? 255 : 0;
    for (RLTouchButton *b in _buttons) {
        const bool down = b.mask == kRunTrigger ? run : (pressed & b.mask) != 0;
        b.view.transform = down ? CGAffineTransformMakeScale(0.9, 0.9) : CGAffineTransformIdentity;
        b.view.alpha = down ? 1.0 : 0.8;
    }
}

- (void)moveStick:(CGPoint)p {
    CGFloat dx = p.x - _stickOrigin.x, dy = p.y - _stickOrigin.y;
    const CGFloat length = hypot(dx, dy);
    if (length > kStickRadius) {
        dx *= kStickRadius / length;
        dy *= kStickRadius / length;
    }
    _lx = int16_t(std::clamp(dx / kStickRadius, -1.0, 1.0) * 32767);
    _ly = int16_t(std::clamp(-dy / kStickRadius, -1.0, 1.0) * 32767);
    [self setNeedsLayout];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self dropGoneTouches:event.allTouches];
    for (UITouch *t in touches) {
        const CGPoint p = [t locationInView:self];
        if (RLTouchButton *b = [self buttonAt:p]) {
            [_held setObject:b forKey:t];
        } else if (!_stickTouch && p.x < self.bounds.size.width * 0.45) {
            _stickTouch = t;
            _stickOrigin = p;
            [self moveStick:p];
        }
    }
    [self updateButtons];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *t in touches) {
        const CGPoint p = [t locationInView:self];
        if (t == _stickTouch) {
            [self moveStick:p];
        } else if ([_held objectForKey:t]) {
            if (RLTouchButton *b = [self buttonAt:p])  // slid onto another button
                [_held setObject:b forKey:t];
        }
    }
    [self updateButtons];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *t in touches) {
        if (t == _stickTouch) {
            _stickTouch = nil;
            _lx = 0;
            _ly = 0;
            [self setNeedsLayout];
        }
        [_held removeObjectForKey:t];
    }
    [self updateButtons];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self touchesEnded:touches withEvent:event];
}

- (RlTouchState)state {
    RlTouchState s{};
    if (!_shown.load())
        return s;
    s.buttons = _pressed.load();
    s.right_trigger = _run.load();
    s.lx = _lx.load();
    s.ly = _ly.load();
    return s;
}
@end

namespace {
RLTouchPad *g_game_pad;
std::atomic<void *> g_game_pad_ptr{nullptr};  // the same, for other threads (kept alive by g_game_pad)
}  // namespace

void rl_touch_attach_game(void *uiwindow) {
    UIWindow *window = (__bridge UIWindow *)uiwindow;
    if (!window)
        return;
    if (!g_game_pad) {
        g_game_pad = [[RLTouchPad alloc] initWithFrame:window.bounds];
        g_game_pad_ptr = (__bridge void *)g_game_pad;
    }
    g_game_pad.frame = window.bounds;
    UIView *host = window.rootViewController.view ?: window;
    [host addSubview:g_game_pad];
}

bool rl_touch_game_state(RlTouchState *out) {
    RLTouchPad *pad = (__bridge RLTouchPad *)g_game_pad_ptr.load();
    if (!pad || !pad.active)
        return false;
    if (out)
        *out = [pad state];
    return true;
}
