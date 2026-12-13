// play_input.h - the on-screen controls as a controller, and Play Together's guests seated by number (iOS,
// ios_play.h): Helix's "Helix Player N" controller is the game's player N, whatever the host's own pads are doing.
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

// The on-screen controls, while showing, as a controller for player 1 (synthetic devices feed guest user 0).
class RlTouchPadDriver final : public rex::input::InputDriver {
 public:
  RlTouchPadDriver() : InputDriver(nullptr, 0) {}

  static constexpr uint64_t kId = 0x504C4100;

  X_STATUS Setup() override { return X_STATUS_SUCCESS; }

  void EnumerateDevices(std::vector<rex::input::DeviceInfo>& out) override {
    if (!rl_touch_game_state(nullptr)) return;
    rex::input::DeviceInfo info;
    info.id = static_cast<rex::input::DeviceId>(kId);
    info.name = "On-screen controls";
    info.guid = "touch";
    info.synthetic = true;
    out.push_back(info);
  }

  X_RESULT GetDeviceState(rex::input::DeviceId, X_INPUT_STATE* out_state) override {
    RlTouchState touch;
    if (!rl_touch_game_state(&touch)) return X_ERROR_DEVICE_NOT_CONNECTED;
    if (out_state) {
      std::memset(out_state, 0, sizeof(*out_state));
      out_state->packet_number = ++packet_;
      out_state->gamepad.buttons = touch.buttons;
      out_state->gamepad.left_trigger = touch.left_trigger;
      out_state->gamepad.right_trigger = touch.right_trigger;
      out_state->gamepad.thumb_lx = touch.lx;
      out_state->gamepad.thumb_ly = touch.ly;
    }
    return X_ERROR_SUCCESS;
  }

  X_RESULT GetDeviceCapabilities(rex::input::DeviceId, uint32_t, X_INPUT_CAPABILITIES* out_caps) override {
    if (!rl_touch_game_state(nullptr)) return X_ERROR_DEVICE_NOT_CONNECTED;
    if (out_caps) {
      std::memset(out_caps, 0, sizeof(*out_caps));
      out_caps->type = 0x01;      // XINPUT_DEVTYPE_GAMEPAD
      out_caps->sub_type = 0x01;  // XINPUT_DEVSUBTYPE_GAMEPAD
      out_caps->gamepad.buttons = 0xFFFF;
      out_caps->gamepad.left_trigger = 0xFF;
      out_caps->gamepad.right_trigger = 0xFF;
      out_caps->gamepad.thumb_lx = static_cast<int16_t>(0x7FFF);
      out_caps->gamepad.thumb_ly = static_cast<int16_t>(0x7FFF);
    }
    return X_ERROR_SUCCESS;
  }

  X_RESULT SetDeviceVibration(rex::input::DeviceId, X_INPUT_VIBRATION*) override {
    return rl_touch_game_state(nullptr) ? X_ERROR_SUCCESS : X_ERROR_DEVICE_NOT_CONNECTED;
  }

  X_RESULT GetDeviceKeystroke(rex::input::DeviceId, uint32_t, X_INPUT_KEYSTROKE*) override {
    return X_ERROR_EMPTY;
  }

 private:
  uint32_t packet_ = 0;
};

// Helix's guest controllers ("Helix Player N") play as player N whatever else is connected; every other device
// goes by connection order, as before (SlotAssignment), so a guest never takes the host's seat when the host plays
// on touch or connects a pad late.
class RlPlayAssignment final : public rex::input::DeviceAssignment {
 public:
  void OnDevicesChanged(const std::vector<rex::input::DeviceInfo>& devices) override {
    std::vector<rex::input::DeviceInfo> local;
    std::string seen;
    for (auto& users : guests_) users.clear();
    for (const auto& device : devices) {
      const int seat = rl_play_guest_seat(device.name.c_str());
      if (seat >= 1 && seat < int(rex::input::kMaxGuestUsers)) {
        guests_[seat].push_back(device.id);
        seen += "\"" + device.name + "\" as player " + std::to_string(seat + 1) + "; ";
      } else {
        local.push_back(device);
        seen += "\"" + device.name + "\" by connection order; ";
      }
    }
    if (seen != last_) {
      last_ = seen;
      rl_play_log(("controllers: " + (seen.empty() ? std::string("none") : seen)).c_str());
    }
    slots_.OnDevicesChanged(local);
  }

  void DevicesForUser(uint32_t user_index, std::vector<rex::input::DeviceId>& out) const override {
    slots_.DevicesForUser(user_index, out);
    if (user_index < rex::input::kMaxGuestUsers)
      out.insert(out.end(), guests_[user_index].begin(), guests_[user_index].end());
  }

 private:
  rex::input::SlotAssignment slots_;
  std::vector<rex::input::DeviceId> guests_[rex::input::kMaxGuestUsers];
  std::string last_;
};

}  // namespace rl_play

// The default input system plus the on-screen controls, with Helix's guest controllers seated by number.
inline std::unique_ptr<rex::system::IInputSystem> RlCreatePlayInputSystem(bool tool_mode) {
  auto input = rex::input::CreateDefaultInputSystem(tool_mode);
  input->AddDriver(std::make_unique<rl_play::RlTouchPadDriver>());
  input->SetDeviceAssignment(std::make_unique<rl_play::RlPlayAssignment>());
  return input;
}
