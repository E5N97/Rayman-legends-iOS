// ios_play.h - Play Together through Helix (HelixPlayTogether.h, ios_play.mm), in Helix's stream mode: Helix
// streams the host's picture and sound to the guests, who watch in Helix and don't need Rayman, and gives their
// controllers back as GameControllers named "Helix Player N". Does nothing outside Helix or when Play Together is
// off there.
#pragma once

// Once, at startup (before the launcher): finds Helix's Play Together.
void rl_play_init(void);

// Hosting as the game starts (opened by Helix to host, or hosting already): the game then renders at its own 16:9
// rather than this screen's shape, so guests on other shapes of screen (an iPad's 4:3, a phone's 19.5:9) lose
// little to bars or cropping. (The shape is fixed once the game starts.)
bool rl_play_hosting_at_launch(void);

// A controller's name: the game's player index (1 to 3) for a guest's controller ("Helix Player 2" is player
// index 1, the game's player 2), -1 for any other.
int rl_play_guest_seat(const char *name);

// A line in the log the user shares from Helix (and Rayman's own); nothing outside Helix.
void rl_play_log(const char *line);
