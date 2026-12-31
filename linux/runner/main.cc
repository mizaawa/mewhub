#include <cstdio>
#include <unistd.h>

#include "my_application.h"

int main(int argc, char** argv) {
  my_application_configure_environment();
  MyApplication* app = my_application_new();
  int status = g_application_run(G_APPLICATION(app), argc, argv);
  g_clear_object(&app);
  std::fflush(nullptr);
  // After g_application_run and g_clear_object(&app) have cleanly torn down
  // GTK, FlView, Dart, and SQLite, _exit(status) avoids Mesa 25/26 libgallium
  // atexit/.fini_array destructors racing with Flutter's rasterizer thread.
  _exit(status);
}
