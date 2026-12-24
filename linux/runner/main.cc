#include <unistd.h>

#include <cerrno>

#include "my_application.h"

int main(int argc, char** argv) {
  MyApplication* app = my_application_new();
  int status = g_application_run(G_APPLICATION(app), argc, argv);
  gboolean restart = my_application_restart_requested(app);
  g_object_unref(app);
  if (restart) {
    // The app was started again while it was closing: start it afresh, the same program with the same arguments and
    // environment. The process stays the same, so an AppImage's mounted files stay in place.
    execv("/proc/self/exe", argv);
    g_warning("Could not start the app again: %s", g_strerror(errno));
  }
  return status;
}
