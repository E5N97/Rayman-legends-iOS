// ios_play.h - Play Together through Helix (HelixPlayTogether.h, ios_play.mm). Helix finds the players (nearby
// or over Tailscale) and connects them; Rayman streams: the host runs the game and sends its picture (HEVC) and
// sound (AAC-ELD) to the other players, whose controllers come back and play as players 2 to 4. A guest runs no
// game, only the viewer. Does nothing outside Helix or when Play Together is off there.
#pragma once

#include <cstdint>

// A guest's controller, as the host last received it (XInput layout: buttons, triggers 0-255, sticks).
struct RlRemotePad {
    uint16_t buttons;
    uint8_t left_trigger, right_trigger;
    int16_t lx, ly, rx, ry;
};

// Once, at startup (before the launcher): finds Helix's Play Together and registers with it.
void rl_play_init(void);

// A guest session is up and its viewer isn't showing: the launcher hands over to rl_play_run_viewer().
bool rl_play_guest_waiting(void);

// The guest's screen (the host's picture and sound, this device's controller sent back). Main thread; returns
// once the session ends.
void rl_play_run_viewer(void);

// Hosting as the game starts (opened by Helix to host, or hosting already): the game then renders at its own 16:9
// rather than this screen's shape, so guests on other shapes of screen (an iPad's 4:3, a phone's 19.5:9) lose
// little to bars or cropping. (The shape is fixed once the game starts.)
bool rl_play_hosting_at_launch(void);

// The host's game is running: start taking its picture and sound for guests that join.
void rl_play_host_attach(void);

// Players 1 to 3 (0 is the host): whether that guest is in the session and, when `out` isn't null, its controller.
// Any thread (the game's input polling).
bool rl_play_remote_pad(int player, RlRemotePad *out, uint32_t *packet);
