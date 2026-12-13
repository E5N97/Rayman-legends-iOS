// ios_play.mm - Play Together through Helix (ios_play.h), in Helix's stream mode (Info.plist: mode "stream"). Helix
// does the streaming: it captures what the game presents to its CAMetalLayer and the sound SDL plays through
// AudioQueue, sends both to the guests, who watch in Helix without Rayman, and gives each guest's controller back
// to the game as a GameController whose name is "Helix Player N" (N = 2 for the first guest). Rayman only seats
// those controllers by their number (play_input.h) and renders at 16:9 while hosting.
#import <Foundation/Foundation.h>

#include <dlfcn.h>

#include <cstdio>

#include <rex/logging.h>

#include "HelixPlayTogether.h"
#include "ios_play.h"

namespace {

int (*hp_available)(void);
int (*hp_current_player)(void);
HelixPlayLaunch (*hp_launch_intent)(void);
void (*hp_log)(NSString *, ...);

// Into the log the user shares from Helix (Settings > Play Together > Share log), and Rayman's own.
void plog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
void plog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    if (hp_log)
        hp_log(@"Rayman: %@", line);
    REXLOG_INFO("Play Together: {}", line.UTF8String);
}

}  // namespace

void rl_play_init(void) {
    hp_available = (int (*)(void))dlsym(RTLD_DEFAULT, "HelixPlayAvailable");
    if (!hp_available || hp_available() < 3) {
        hp_available = nullptr;  // not in Helix, Play Together off there, or a Helix without stream mode
        return;
    }
    hp_current_player = (int (*)(void))dlsym(RTLD_DEFAULT, "HelixPlayCurrentPlayer");
    hp_launch_intent = (HelixPlayLaunch(*)(void))dlsym(RTLD_DEFAULT, "HelixPlayLaunchIntent");
    hp_log = (void (*)(NSString *, ...))dlsym(RTLD_DEFAULT, "HelixPlayTogetherLog");
    plog(@"available (Helix API %d, stream mode)", hp_available());
}

bool rl_play_hosting_at_launch(void) {
    if (!hp_available)
        return false;
    const bool hosting = (hp_current_player && hp_current_player() == 0) ||
                         (hp_launch_intent && hp_launch_intent() == HelixPlayLaunchHost);
    if (hosting)
        plog(@"hosting at launch: the game renders at 16:9 for every guest's screen");
    return hosting;
}

int rl_play_guest_seat(const char *name) {
    int n = 0;
    if (!name || std::sscanf(name, "Helix Player %d", &n) != 1 || n < 2 || n > 4)
        return -1;
    return n - 1;
}

void rl_play_log(const char *line) {
    if (hp_available)
        plog(@"%s", line);
}
