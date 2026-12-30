#include "my_application.h"

#include <unistd.h>

int main(int argc, char** argv) {
  g_autoptr(MyApplication) app = my_application_new();
  // The engine may still draw here, and the exit handlers of the graphics
  // driver would crash it.
  _exit(g_application_run(G_APPLICATION(app), argc, argv));
}
