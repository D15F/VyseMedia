#ifndef RUNNER_GAMEPADS_H_
#define RUNNER_GAMEPADS_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <cstdint>
#include <memory>
#include <string>

// Game controllers for lib/dpad/gamepad.dart, on the "vyse/gamepad" channel: what each one's
// buttons, D-pad, left stick and triggers do, while Settings has controllers on and VyseTV's
// window is in front.
//
// Xbox controllers, and the many others that speak XInput, are read through XInput. PlayStation
// (DualShock 4, DualSense), Switch Pro and plain USB controllers don't, and are read through the
// older joystick API (winmm) instead. Neither tells the app anything by itself, so they are read
// on a timer: every 16 ms while a controller is connected, four times a second while none is.
// Looking for a controller that isn't there is the slow part of both, so slots with nothing in
// them are looked at in turn, a few each half second, never all at once.
class Gamepads {
 public:
  Gamepads(flutter::BinaryMessenger* messenger, HWND window);
  ~Gamepads();

  Gamepads(const Gamepads&) = delete;
  Gamepads& operator=(const Gamepads&) = delete;

  // The window's WM_TIMER with this id is Poll's.
  static constexpr UINT_PTR kTimerId = 0x5650;

  // Reads the controllers and tells the app what changed.
  void Poll();

 private:
  static constexpr int kXInputSlots = 4;
  static constexpr UINT kJoysticks = 16;

  struct Joystick {
    bool connected = false;
    WORD maker = 0;
    UINT x_min = 0, x_max = 65535, y_min = 0, y_max = 65535;
  };

  void SetOn(bool on);
  void SetInterval(UINT ms);
  // Everything up and the stick back in the middle, in the app and here.
  void LetGo();
  void Probe(bool all);
  bool ProbeJoystick(UINT id);
  void Send(const char* method, flutter::EncodableValue args);

  HWND window_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  HMODULE xinput_ = nullptr;
  HMODULE winmm_ = nullptr;
  FARPROC xinput_get_state_ = nullptr;
  FARPROC joy_get_pos_ex_ = nullptr;
  FARPROC joy_get_dev_caps_ = nullptr;

  bool on_ = false;
  bool in_front_ = false;
  // back in front: what is held at that moment was pressed for another window, so it is taken
  // as the resting state rather than as new presses
  bool rebaseline_ = false;
  UINT interval_ = 0;
  ULONGLONG next_probe_ = 0;
  int probe_round_ = 0;

  bool xinput_connected_[kXInputSlots] = {};
  bool xinput_lt_[kXInputSlots] = {};
  bool xinput_rt_[kXInputSlots] = {};
  Joystick joysticks_[kJoysticks];

  uint32_t held_ = 0;
  double stick_x_ = 0, stick_y_ = 0;
  std::string connected_;
};

#endif  // RUNNER_GAMEPADS_H_
