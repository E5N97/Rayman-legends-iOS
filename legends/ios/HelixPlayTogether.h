//
//  HelixPlayTogether.h
//  Helix
//
//  Play Together for games: Helix finds other players (nearby, or over Tailscale), handles hosting, joining
//  and Accept/Decline, and gives the game two channels to the other players: a reliable control channel
//  (TCP) and a fast data channel (UDP). The game only sends and receives bytes.
//
//  A game opts in with a key in its Info.plist:
//
//      <key>HelixPlayTogether</key>
//      <dict>
//          <key>mode</key>    <string>game</string>       <!-- "game", "lockstep" or "stream" -->
//          <key>players</key> <integer>2</integer>        <!-- 2 to 4 -->
//      </dict>
//
//  Modes:
//      game      The game does its own syncing or streaming over Helix's channels. Every player needs the
//                game; Helix opens it on the guest's side when they join.
//      lockstep  The same as "game" for Helix, for games that run in lockstep (send inputs, same frames).
//      stream    Helix streams the host's game to guests, who watch in Helix and don't need the game.
//
//  These functions live in Helix (LiveContainerShared), so a game finds them at run time:
//
//      void (*reg)(const HelixPlayCallbacks *, void *) = dlsym(RTLD_DEFAULT, "HelixPlayRegister");
//      if (reg) reg(&callbacks, context);
//
//  Callbacks arrive one at a time, in order, on a high-priority queue of Helix's own (not the main thread). Sending
//  never waits: data goes out from your thread. Players are numbered from 0 (the host).
//

#ifndef HELIX_PLAY_TOGETHER_H
#define HELIX_PLAY_TOGETHER_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define HELIX_PLAY_EXPORT __attribute__((visibility("default")))

/// Version of this API. Bumped when a function or callback changes.
#define HELIX_PLAY_API_VERSION 3

/// Send to every other player.
#define HELIX_PLAY_EVERYONE (-1)

typedef enum {
    HelixPlayRoleHost = 1,
    HelixPlayRoleGuest = 2,
} HelixPlayRole;

typedef enum {
    HelixPlayEndedLeft = 0,        // this player left
    HelixPlayEndedHostLeft = 1,    // the host ended the session
    HelixPlayEndedLostConnection = 2,
    HelixPlayEndedNotJoined = 3,   // this player never got in: the host declined, was full or couldn't be reached
} HelixPlayEndReason;

typedef struct {
    /// The session is up. The host gets this when it starts hosting, a guest once the host accepts it.
    void (*started)(HelixPlayRole role, int player, void *context);
    /// Someone joined (the host sees every guest; guests see each other).
    void (*playerJoined)(int player, const char *name, void *context);
    void (*playerLeft)(int player, void *context);
    /// Bytes another player sent on the control channel (reliable, in order).
    void (*receivedControl)(int fromPlayer, const void *bytes, size_t length, void *context);
    /// Bytes another player sent on the data channel (fast, may be lost or arrive out of order).
    void (*receivedData)(int fromPlayer, const void *bytes, size_t length, void *context);
    /// The session is over, or (HelixPlayEndedNotJoined) joining it failed.
    void (*ended)(HelixPlayEndReason reason, void *context);
} HelixPlayCallbacks;

/// The API version Helix provides (HELIX_PLAY_API_VERSION), or 0 when Play Together is switched off in Helix.
HELIX_PLAY_EXPORT int HelixPlayAvailable(void);

/// Why the game was opened (API version 2). Known as soon as the game starts, before any callback, so a guest
/// can skip booting the game (to show a stream instead, for example).
typedef enum {
    HelixPlayLaunchNone = 0,   // opened normally
    HelixPlayLaunchHost = 1,   // opened to host (Host Play Together)
    HelixPlayLaunchJoin = 2,   // opened to join another player; `started` follows once the host accepts
} HelixPlayLaunch;

HELIX_PLAY_EXPORT HelixPlayLaunch HelixPlayLaunchIntent(void);

/// Registers the game's callbacks. Call once, early. If a session is already up (the game was launched
/// hosting or joining), `started` is called straight away.
HELIX_PLAY_EXPORT void HelixPlayRegister(const HelixPlayCallbacks *callbacks, void *context);

/// This player's number in the session, or -1 when not in one.
HELIX_PLAY_EXPORT int HelixPlayCurrentPlayer(void);

/// The data channel's round trip to `player` in ms (a guest asks about player 0, the host), or -1 when it isn't
/// known yet. Helix measures it quietly every second during a session (the best of the last 5), and the first value can take up to
/// 5 seconds after the player joins. Added in Helix's Play Together API 2: look it up with dlsym, and treat a
/// missing symbol as "unknown".
HELIX_PLAY_EXPORT int HelixPlayRoundTrip(int player);

/// Sends on the control channel. Returns 0 when queued, -1 when not in a session or the player is unknown.
/// At most 1 MB per message.
HELIX_PLAY_EXPORT int HelixPlaySendControl(int toPlayer, const void *bytes, size_t length);

/// Sends on the data channel. Keep messages under 1,200 bytes so they fit in one packet.
HELIX_PLAY_EXPORT int HelixPlaySendData(int toPlayer, const void *bytes, size_t length);

/// Leaves the session (the host ending it ends it for everyone).
HELIX_PLAY_EXPORT void HelixPlayLeave(void);

// MARK: Stream games (mode "stream")
//
// Level 0, no code: declare mode "stream" in Info.plist. Helix captures what the game presents (its CAMetalLayer
// drawables) and its sound (its RemoteIO render callback or AudioQueue buffers), streams them to guests, who
// watch in Helix without the game, and feeds each guest's controller back as a virtual GCController whose
// playerIndex is the guest's slot (1-3). A game that supports a second controller for local co-op gets online
// co-op with no changes. If the host may play without a controller, map players by GCController.playerIndex (or
// SDL_GetGamepadPlayerIndex), not by "first controller found".
//
// Level 1, a few optional calls, for games that want more control:

typedef struct {
    int width, height, framesPerSecond;   // reserved: 0 for Helix's choice (720p, 60)
    int audio;                            // reserved
} HelixPlayStreamOptions;

/// Hand Helix the clean picture (before any overlay guests shouldn't see), each frame, before presenting:
/// an id<MTLCommandBuffer> and an id<MTLTexture> (bridged). Helix copies it on the GPU in that command buffer.
/// The first call turns off the automatic capture. Returns 0, or -1 when not a stream game.
HELIX_PLAY_EXPORT int HelixPlaySubmitVideo(void *commandBuffer, void *texture);
/// Hand Helix the game's final mix, interleaved float. The first call turns off the automatic capture.
HELIX_PLAY_EXPORT int HelixPlaySubmitAudio(const float *samples, int frames, int channels, int sampleRate);
/// Stream again after HelixPlayStreamStop (streaming starts by itself when a guest joins).
HELIX_PLAY_EXPORT int HelixPlayStreamStart(const HelixPlayStreamOptions *options);
/// Pause the stream, for example in a menu guests shouldn't see: guests see "The host paused the stream".
HELIX_PLAY_EXPORT void HelixPlayStreamStop(void);
/// Which player a GCController belongs to: 1-3 for a guest's virtual controller, -1 for any other.
HELIX_PLAY_EXPORT int HelixPlayStreamControllerPlayer(const void *controller);
/// What happens when a guest drops: 0 (default) their controller disconnects; reserved for more.
HELIX_PLAY_EXPORT void HelixPlaySetDropPolicy(int policy);

#ifdef __cplusplus
}
#endif

#endif /* HELIX_PLAY_TOGETHER_H */
