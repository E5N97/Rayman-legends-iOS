// play_input.h - Play Together's guests as controllers (iOS, ios_play.h): guest N (Helix's player N, 1 to 3) is
// the game's player N + 1, whatever the host's own pads are doing. Every other device goes by connection order,
// as before (SlotAssignment).
#pragma once

#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

#include <rex/input/device_assignment.h>
#include <rex/input/input_driver.h>
#include <rex/input/input_system.h>

#include "ios_play.h"
#include "ios_touch.h"

namespace rl_play {

using namespace rex;
using namespace rex::input;

class RlPlayPadDriver final : public rex::input::InputDriver {
 public:
  RlPlayPadDriver() : InputDriver(nullptr, 0) {}

  static constexpr uint64_t kIdBase = 0x504C4100;  // "PLA" + player
  static constexpr const char* kGuidPrefix = "helix-play-";

  X_STATUS Setup() override { return X_STATUS_SUCCESS; }

  void EnumerateDevices(std::vector<rex::input::DeviceInfo>& out) override {
    // The on-screen controls, while showing: player 1 (synthetic devices feed guest user 0).
    if (rl_touch_game_state(nullptr)) {
      rex::input::DeviceInfo info;
      info.id = static_cast<rex::input::DeviceId>(kIdBase);
      info.name = "On-screen controls";
      info.guid = "touch";
      info.synthetic = true;
      out.push_back(info);
    }
    for (int player = 1; player <= 3; ++player) {
      if (!rl_play_remote_pad(player, nullptr, nullptr)) continue;
      rex::input::DeviceInfo info;
      info.id = static_cast<rex::input::DeviceId>(kIdBase + player);
      info.name = "Play Together player " + std::to_string(player + 1);
      info.guid = kGuidPrefix + std::to_string(player);
      info.synthetic = true;  // takes no connection-order slot from the host's own pads
      out.push_back(info);
    }
  }

  X_RESULT GetDeviceState(rex::input::DeviceId id, X_INPUT_STATE* out_state) override {
    if (Player(id) == 0) {
      RlTouchState touch;
      if (!rl_touch_game_state(&touch)) return X_ERROR_DEVICE_NOT_CONNECTED;
      if (out_state) {
        std::memset(out_state, 0, sizeof(*out_state));
        out_state->packet_number = ++touch_packet_;
        out_state->gamepad.buttons = touch.buttons;
        out_state->gamepad.left_trigger = touch.left_trigger;
        out_state->gamepad.right_trigger = touch.right_trigger;
        out_state->gamepad.thumb_lx = touch.lx;
        out_state->gamepad.thumb_ly = touch.ly;
      }
      return X_ERROR_SUCCESS;
    }
    RlRemotePad pad;
    uint32_t packet = 0;
    if (!rl_play_remote_pad(Player(id), &pad, &packet)) return X_ERROR_DEVICE_NOT_CONNECTED;
    if (out_state) {
      out_state->packet_number = packet;
      out_state->gamepad.buttons = pad.buttons;
      out_state->gamepad.left_trigger = pad.left_trigger;
      out_state->gamepad.right_trigger = pad.right_trigger;
      out_state->gamepad.thumb_lx = pad.lx;
      out_state->gamepad.thumb_ly = pad.ly;
      out_state->gamepad.thumb_rx = pad.rx;
      out_state->gamepad.thumb_ry = pad.ry;
    }
    return X_ERROR_SUCCESS;
  }

  X_RESULT GetDeviceCapabilities(rex::input::DeviceId id, uint32_t,
                                 X_INPUT_CAPABILITIES* out_caps) override {
    if (!Connected(Player(id))) return X_ERROR_DEVICE_NOT_CONNECTED;
    if (out_caps) {
      std::memset(out_caps, 0, sizeof(*out_caps));
      out_caps->type = 0x01;      // XINPUT_DEVTYPE_GAMEPAD
      out_caps->sub_type = 0x01;  // XINPUT_DEVSUBTYPE_GAMEPAD
      out_caps->gamepad.buttons = 0xFFFF;
      out_caps->gamepad.left_trigger = 0xFF;
      out_caps->gamepad.right_trigger = 0xFF;
      out_caps->gamepad.thumb_lx = static_cast<int16_t>(0x7FFF);
      out_caps->gamepad.thumb_ly = static_cast<int16_t>(0x7FFF);
      out_caps->gamepad.thumb_rx = static_cast<int16_t>(0x7FFF);
      out_caps->gamepad.thumb_ry = static_cast<int16_t>(0x7FFF);
    }
    return X_ERROR_SUCCESS;
  }

  X_RESULT SetDeviceVibration(rex::input::DeviceId id, X_INPUT_VIBRATION*) override {
    return Connected(Player(id)) ? X_ERROR_SUCCESS : X_ERROR_DEVICE_NOT_CONNECTED;
  }

  X_RESULT GetDeviceKeystroke(rex::input::DeviceId, uint32_t, X_INPUT_KEYSTROKE*) override {
    return X_ERROR_EMPTY;
  }

 private:
  uint32_t touch_packet_ = 0;
  static bool Connected(int player) {
    return player == 0 ? rl_touch_game_state(nullptr) : rl_play_remote_pad(player, nullptr, nullptr);
  }
  static int Player(rex::input::DeviceId id) {
    return int(static_cast<uint64_t>(id) - kIdBase);
  }
};

class RlPlayAssignment final : public rex::input::DeviceAssignment {
 public:
  void OnDevicesChanged(const std::vector<rex::input::DeviceInfo>& devices) override {
    std::vector<rex::input::DeviceInfo> local;
    for (auto& users : remote_) users.clear();
    for (const auto& device : devices) {
      if (device.guid.rfind(RlPlayPadDriver::kGuidPrefix, 0) == 0) {
        const int player = std::atoi(device.guid.c_str() + std::strlen(RlPlayPadDriver::kGuidPrefix));
        if (player >= 1 && player < int(rex::input::kMaxGuestUsers)) remote_[player].push_back(device.id);
      } else {
        local.push_back(device);
      }
    }
    slots_.OnDevicesChanged(local);
  }

  void DevicesForUser(uint32_t user_index, std::vector<rex::input::DeviceId>& out) const override {
    slots_.DevicesForUser(user_index, out);
    if (user_index < rex::input::kMaxGuestUsers)
      out.insert(out.end(), remote_[user_index].begin(), remote_[user_index].end());
  }

 private:
  rex::input::SlotAssignment slots_;
  std::vector<rex::input::DeviceId> remote_[rex::input::kMaxGuestUsers];
};

}  // namespace rl_play

// The default input system plus the guests' controllers.
inline std::unique_ptr<rex::system::IInputSystem> RlCreatePlayInputSystem(bool tool_mode) {
  auto input = rex::input::CreateDefaultInputSystem(tool_mode);
  input->AddDriver(std::make_unique<rl_play::RlPlayPadDriver>());
  input->SetDeviceAssignment(std::make_unique<rl_play::RlPlayAssignment>());
  return input;
}
