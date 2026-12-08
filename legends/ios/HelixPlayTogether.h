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
//      stream    Helix streams the host's game to guests who don't have it (not built yet).
//
//  These functions live in Helix (LiveContainerShared), so a game finds them at run time:
//
//      void (*reg)(const HelixPlayCallbacks *, void *) = dlsym(RTLD_DEFAULT, "HelixPlayRegister");
//      if (reg) reg(&callbacks, context);
//
//  Callbacks arrive on Helix's network queue, not the main thread. Players are numbered from 0 (the host).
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
#define HELIX_PLAY_API_VERSION 2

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
/// known yet. Helix measures it quietly every 5 seconds during a session, and the first value arrives about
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

// MARK: Stream games (not built yet)
//
// For games declaring mode "stream", Helix will capture the host's picture and sound and send them to the
// guests, who don't need the game installed, and feed each guest's controller back to the game as a
// virtual controller. These are placeholders so games can be written against them; for now they return -1.

typedef struct {
    int width, height, framesPerSecond;   // 0 for Helix's choice
    int audio;                            // 1 to stream sound too
} HelixPlayStreamOptions;

HELIX_PLAY_EXPORT int HelixPlayStreamStart(const HelixPlayStreamOptions *options);
HELIX_PLAY_EXPORT void HelixPlayStreamStop(void);
/// Which player a virtual controller belongs to, once guests' controllers are fed to the game.
HELIX_PLAY_EXPORT int HelixPlayStreamControllerPlayer(const void *controller);

#ifdef __cplusplus
}
#endif

#endif /* HELIX_PLAY_TOGETHER_H */
