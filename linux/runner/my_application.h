#ifndef FLUTTER_MY_APPLICATION_H_
#define FLUTTER_MY_APPLICATION_H_

#include <gtk/gtk.h>

G_DECLARE_FINAL_TYPE(MyApplication,
                     my_application,
                     MY,
                     APPLICATION,
                     GtkApplication)

/**
 * my_application_new:
 *
 * Creates a new Flutter-based application.
 *
 * Returns: a new #MyApplication.
 */
MyApplication* my_application_new();

/**
 * my_application_restart_requested:
 *
 * Whether the app was started again while it was closing, so it must start
 * once more after it has ended.
 */
gboolean my_application_restart_requested(MyApplication* self);

#endif  // FLUTTER_MY_APPLICATION_H_
