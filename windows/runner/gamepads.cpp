#include "gamepads.h"

#include <flutter/standard_method_codec.h>
#include <mmsystem.h>
#include <xinput.h>

#include <algorithm>
#include <cmath>
#include <utility>

namespace {

// Both libraries are loaded when controllers are turned on, not linked: XInput comes in two
// versions (1.4 from Windows 8, 9.1.0 before), and nothing of either is needed with them off.
using XInputGetStateFn = DWORD(WINAPI*)(DWORD, XINPUT_STATE*);
using JoyGetPosExFn = MMRESULT(WINAPI*)(UINT, LPJOYINFOEX);
using JoyGetDevCapsFn = MMRESULT(WINAPI*)(UINT_PTR, LPJOYCAPSW, UINT);

// The buttons, by the names lib/dpad/gamepad.dart knows them by (GamepadButton).
enum Button { kUp, kDown, kLeft, kRight, kA, kB, kX, kY, kLb, kRb, kLt, kRt, kStart, kSelect, kButtons };
const char* const kNames[kButtons] = {"up", "down", "left", "right", "a", "b", "x", "y",
                                      "lb", "rb", "lt", "rt", "start", "select"};

constexpr uint32_t Bit(Button b) { return 1u << b; }

// USB makers, as the joystick API reports them
constexpr WORD kMicrosoft = 0x045E;
constexpr WORD kSony = 0x054C;
constexpr WORD kNintendo = 0x057E;

flutter::EncodableValue Value(const char* text) { return flutter::EncodableValue(text); }

// A trigger goes down past half way and comes up under a quarter, so one held near the middle
// cannot flicker.
bool Trigger(bool was, int value, int full) { return was ? value * 4 >= full : value * 2 > full; }

// An axis of the joystick API, from its own range to -1 (left, up) to 1 (right, down).
double Axis(DWORD value, UINT min, UINT max) {
  if (max <= min) return 0;
  const double t = (static_cast<double>(value) - min) / (static_cast<double>(max) - min);
  return std::clamp(t * 2 - 1, -1.0, 1.0);
}

// A joystick-API D-pad (its "point of view" hat), in hundredths of a degree clockwise from up;
// centred is 0xFFFF (or all ones, from some drivers). A diagonal holds both of its arrows.
uint32_t Hat(DWORD pov) {
  if (pov > 35999) return 0;
  uint32_t mask = 0;
  if (pov >= 31500 || pov <= 4500) mask |= Bit(kUp);
  if (pov >= 4500 && pov <= 13500) mask |= Bit(kRight);
  if (pov >= 13500 && pov <= 22500) mask |= Bit(kDown);
  if (pov >= 22500 && pov <= 31500) mask |= Bit(kLeft);
  return mask;
}

// A joystick-API controller's buttons, by where they are. Its own numbering differs by maker in
// the four face buttons: PlayStation controllers (and most plain USB ones, which copy them) go
// Square, Cross, Circle, Triangle; a Switch Pro B, A, Y, X. Both go on with L1, R1, L2, R2, then
// Share (Minus) and Options (Plus).
uint32_t JoystickButtons(DWORD buttons, WORD maker) {
  static const Button kPlayStationFace[4] = {kX, kA, kB, kY};
  static const Button kSwitchFace[4] = {kA, kB, kX, kY};
  static const Button kRest[6] = {kLb, kRb, kLt, kRt, kSelect, kStart};
  const Button* face = maker == kNintendo ? kSwitchFace : kPlayStationFace;
  uint32_t mask = 0;
  for (int i = 0; i < 4; i++) {
    if (buttons & (1u << i)) mask |= Bit(face[i]);
  }
  for (int i = 0; i < 6; i++) {
    if (buttons & (1u << (i + 4))) mask |= Bit(kRest[i]);
  }
  return mask;
}

}  // namespace

Gamepads::Gamepads(flutter::BinaryMessenger* messenger, HWND window) : window_(window) {
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "vyse/gamepad", &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        if (call.method_name() != "enable") return result->NotImplemented();
        const auto* on = std::get_if<bool>(call.arguments());
        SetOn(on != nullptr && *on);
        result->Success();
      });
}

Gamepads::~Gamepads() {
  if (window_) KillTimer(window_, kTimerId);
  channel_->SetMethodCallHandler(nullptr);
  if (xinput_) FreeLibrary(xinput_);
  if (winmm_) FreeLibrary(winmm_);
}

void Gamepads::SetOn(bool on) {
  if (on == on_) return;
  on_ = on;
  if (!on) {
    // (the app lets go of what was held itself)
    KillTimer(window_, kTimerId);
    interval_ = 0;
    in_front_ = false;
    held_ = 0;
    stick_x_ = stick_y_ = 0;
    connected_.clear();
    for (int i = 0; i < kXInputSlots; i++) xinput_connected_[i] = xinput_lt_[i] = xinput_rt_[i] = false;
    for (Joystick& j : joysticks_) j.connected = false;
    return;
  }
  if (!xinput_) {
    xinput_ = LoadLibraryW(L"xinput1_4.dll");
    if (!xinput_) xinput_ = LoadLibraryW(L"xinput9_1_0.dll");
    if (xinput_) xinput_get_state_ = GetProcAddress(xinput_, "XInputGetState");
  }
  if (!winmm_) {
    winmm_ = LoadLibraryW(L"winmm.dll");
    if (winmm_) {
      joy_get_pos_ex_ = GetProcAddress(winmm_, "joyGetPosEx");
      joy_get_dev_caps_ = GetProcAddress(winmm_, "joyGetDevCapsW");
    }
  }
  // the controllers connected already are found at once; later ones within two seconds
  Probe(true);
  next_probe_ = GetTickCount64() + 500;
  SetInterval(16);
}

void Gamepads::SetInterval(UINT ms) {
  if (ms == interval_) return;
  interval_ = ms;
  SetTimer(window_, kTimerId, ms, nullptr);
}

void Gamepads::Send(const char* method, flutter::EncodableValue args) {
  channel_->InvokeMethod(method, std::make_unique<flutter::EncodableValue>(std::move(args)));
}

void Gamepads::LetGo() {
  held_ = 0;
  stick_x_ = stick_y_ = 0;
  for (int i = 0; i < kXInputSlots; i++) xinput_lt_[i] = xinput_rt_[i] = false;
  Send("reset", flutter::EncodableValue());
}

void Gamepads::Probe(bool all) {
  auto get_state = reinterpret_cast<XInputGetStateFn>(xinput_get_state_);
  for (int i = 0; i < kXInputSlots; i++) {
    if (xinput_connected_[i] || !get_state) continue;
    if (!all && i != probe_round_ % kXInputSlots) continue;
    XINPUT_STATE state = {};
    if (get_state(static_cast<DWORD>(i), &state) == ERROR_SUCCESS) {
      xinput_connected_[i] = true;
      xinput_lt_[i] = xinput_rt_[i] = false;
    }
  }
  for (UINT id = 0; id < kJoysticks; id++) {
    if (joysticks_[id].connected) continue;
    if (!all && static_cast<int>(id % 4) != probe_round_ % 4) continue;
    ProbeJoystick(id);
  }
  probe_round_++;
}

bool Gamepads::ProbeJoystick(UINT id) {
  auto caps_of = reinterpret_cast<JoyGetDevCapsFn>(joy_get_dev_caps_);
  auto pos_of = reinterpret_cast<JoyGetPosExFn>(joy_get_pos_ex_);
  if (!caps_of || !pos_of) return false;
  JOYCAPSW caps = {};
  if (caps_of(id, &caps, static_cast<UINT>(sizeof(caps))) != JOYERR_NOERROR) return false;
  // an Xbox controller is here too: XInput reads it, with its triggers apart
  if (caps.wMid == kMicrosoft) return false;
  JOYINFOEX info = {};
  info.dwSize = static_cast<DWORD>(sizeof(info));
  info.dwFlags = JOY_RETURNALL;
  if (pos_of(id, &info) != JOYERR_NOERROR) return false;
  Joystick& j = joysticks_[id];
  j.connected = true;
  j.maker = caps.wMid;
  j.x_min = caps.wXmin;
  j.x_max = caps.wXmax;
  j.y_min = caps.wYmin;
  j.y_max = caps.wYmax;
  return true;
}

void Gamepads::Poll() {
  if (!on_) return;
  // Only the window in front takes a controller. Behind another, what was held goes up in the
  // app; back in front, what is held at that moment (B, say, that closed the Game Bar) was
  // pressed for the other window and is not pressed again here.
  if (GetForegroundWindow() != window_) {
    if (in_front_) {
      in_front_ = false;
      LetGo();
    }
    SetInterval(250);
    return;
  }
  if (!in_front_) {
    in_front_ = true;
    rebaseline_ = true;
  }

  const ULONGLONG now = GetTickCount64();
  if (now >= next_probe_) {
    Probe(false);
    next_probe_ = now + 500;
  }

  uint32_t mask = 0;
  double sx = 0, sy = 0;
  const char* name = nullptr;
  // with several controllers, the stick pushed furthest
  auto stick = [&sx, &sy](double x, double y) {
    if (std::abs(x) + std::abs(y) > std::abs(sx) + std::abs(sy)) {
      sx = x;
      sy = y;
    }
  };

  bool any_xinput = false;
  auto get_state = reinterpret_cast<XInputGetStateFn>(xinput_get_state_);
  for (int i = 0; i < kXInputSlots; i++) {
    if (!xinput_connected_[i] || !get_state) continue;
    XINPUT_STATE state = {};
    if (get_state(static_cast<DWORD>(i), &state) != ERROR_SUCCESS) {
      xinput_connected_[i] = false;
      continue;
    }
    any_xinput = true;
    if (!name) name = "Xbox controller";
    const XINPUT_GAMEPAD& pad = state.Gamepad;
    const WORD b = pad.wButtons;
    if (b & XINPUT_GAMEPAD_DPAD_UP) mask |= Bit(kUp);
    if (b & XINPUT_GAMEPAD_DPAD_DOWN) mask |= Bit(kDown);
    if (b & XINPUT_GAMEPAD_DPAD_LEFT) mask |= Bit(kLeft);
    if (b & XINPUT_GAMEPAD_DPAD_RIGHT) mask |= Bit(kRight);
    if (b & XINPUT_GAMEPAD_A) mask |= Bit(kA);
    if (b & XINPUT_GAMEPAD_B) mask |= Bit(kB);
    if (b & XINPUT_GAMEPAD_X) mask |= Bit(kX);
    if (b & XINPUT_GAMEPAD_Y) mask |= Bit(kY);
    if (b & XINPUT_GAMEPAD_LEFT_SHOULDER) mask |= Bit(kLb);
    if (b & XINPUT_GAMEPAD_RIGHT_SHOULDER) mask |= Bit(kRb);
    if (b & XINPUT_GAMEPAD_START) mask |= Bit(kStart);
    if (b & XINPUT_GAMEPAD_BACK) mask |= Bit(kSelect);
    xinput_lt_[i] = Trigger(xinput_lt_[i], pad.bLeftTrigger, 255);
    xinput_rt_[i] = Trigger(xinput_rt_[i], pad.bRightTrigger, 255);
    if (xinput_lt_[i]) mask |= Bit(kLt);
    if (xinput_rt_[i]) mask |= Bit(kRt);
    stick(std::clamp(pad.sThumbLX / 32767.0, -1.0, 1.0), std::clamp(pad.sThumbLY / 32767.0, -1.0, 1.0));
  }

  auto pos_of = reinterpret_cast<JoyGetPosExFn>(joy_get_pos_ex_);
  for (UINT id = 0; id < kJoysticks; id++) {
    Joystick& j = joysticks_[id];
    if (!j.connected || !pos_of) continue;
    // Most controllers that switch between the two kinds show up in both: with an XInput one
    // connected, only the joystick API's PlayStation and Switch controllers are read here.
    if (any_xinput && j.maker != kSony && j.maker != kNintendo) continue;
    JOYINFOEX info = {};
    info.dwSize = static_cast<DWORD>(sizeof(info));
    info.dwFlags = JOY_RETURNBUTTONS | JOY_RETURNPOVCTS | JOY_RETURNX | JOY_RETURNY;
    if (pos_of(id, &info) != JOYERR_NOERROR) {
      j.connected = false;
      continue;
    }
    if (!name) {
      name = j.maker == kSony ? "PlayStation controller" : (j.maker == kNintendo ? "Switch controller" : "Game controller");
    }
    mask |= Hat(info.dwPOV) | JoystickButtons(info.dwButtons, j.maker);
    // (the joystick API's y grows downwards; the app's goes up)
    stick(Axis(info.dwXpos, j.x_min, j.x_max), -Axis(info.dwYpos, j.y_min, j.y_max));
  }

  const std::string connected = name ? name : "";
  if (connected != connected_) {
    connected_ = connected;
    Send("connected", connected_.empty() ? flutter::EncodableValue() : flutter::EncodableValue(connected_));
  }
  SetInterval(connected_.empty() ? 250 : 16);

  if (rebaseline_) {
    rebaseline_ = false;
    held_ = mask;
    stick_x_ = sx;
    stick_y_ = sy;
    return;
  }

  const uint32_t changed = mask ^ held_;
  held_ = mask;
  for (int b = 0; b < kButtons; b++) {
    const uint32_t bit = 1u << b;
    if ((changed & bit) == 0) continue;
    Send("button", flutter::EncodableValue(flutter::EncodableMap{
                       {Value("name"), Value(kNames[b])},
                       {Value("down"), flutter::EncodableValue((mask & bit) != 0)},
                   }));
  }

  // the stick once it has moved a little from where it was last sent
  if (std::abs(sx - stick_x_) > 0.02 || std::abs(sy - stick_y_) > 0.02) {
    stick_x_ = sx;
    stick_y_ = sy;
    Send("stick", flutter::EncodableValue(flutter::EncodableMap{
                      {Value("x"), flutter::EncodableValue(sx)},
                      {Value("y"), flutter::EncodableValue(sy)},
                  }));
  }
}
