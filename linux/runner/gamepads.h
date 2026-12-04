#ifndef RUNNER_GAMEPADS_H_
#define RUNNER_GAMEPADS_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// Game controllers for lib/dpad/gamepad.dart, on the "vyse/gamepad" channel: what each one's
// buttons, D-pad, left stick and triggers do, while Settings has controllers on and VyseTV's
// window is the active one. Read from the kernel's joystick devices (/dev/input/js*), which
// every controller Linux has a driver for gets: Xbox, PlayStation, Switch Pro, plain USB ones.
typedef struct _VyseGamepads VyseGamepads;

VyseGamepads* vyse_gamepads_new(FlBinaryMessenger* messenger, GtkWindow* window);

void vyse_gamepads_free(VyseGamepads* gamepads);

#endif  // RUNNER_GAMEPADS_H_
