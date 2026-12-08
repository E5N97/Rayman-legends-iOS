// ios_touch.h - on-screen controls (ios_touch.mm): a stick on the left, the face buttons, run (R2) and Options on
// the right, in Liquid Glass. Shown when no controller or keyboard is connected: over the game (player 1) and over
// Play Together's viewer (that player's controller, sent to the host).
#pragma once

#include <cstdint>

// A controller state, XInput layout (buttons as X_INPUT_GAMEPAD_*, sticks -32767..32767, up positive).
struct RlTouchState {
    uint16_t buttons;
    uint8_t left_trigger, right_trigger;
    int16_t lx, ly;
};

// The game's on-screen controls: whether they're showing, and their state when `out` isn't null. Any thread.
bool rl_touch_game_state(RlTouchState *out);

// Over the game's window from now on (shown and hidden with the controllers and keyboard).
void rl_touch_attach_game(void *uiwindow);

#ifdef __OBJC__
#import <UIKit/UIKit.h>

@interface RLTouchPad : UIView
// Showing (no controller or keyboard connected). Follows connections by itself.
@property(nonatomic, readonly) BOOL active;
// The current state, any thread. All released while hidden.
- (RlTouchState)state;
@end
#endif
