#include "my_application.h"

#include <flutter_linux/flutter_linux.h>

#include <cstring>

#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  GtkWindow* window;
  GtkWidget* view;
  FlMethodChannel* instance_channel;
  // Set by the app once its window is closed and it is cleaning up before it ends.
  gboolean closing;
  // Another start came while closing: the app starts again once this one has ended.
  gboolean restart;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Gives up the app's name on the session bus and waits for the bus to confirm: a new start from now on becomes the
// running app instead of handing itself to this one.
static void release_name(GApplication* application) {
  GDBusConnection* bus = g_application_get_dbus_connection(application);
  if (bus == nullptr) return;
  GVariant* result = g_dbus_connection_call_sync(
      bus, "org.freedesktop.DBus", "/org/freedesktop/DBus",
      "org.freedesktop.DBus", "ReleaseName",
      g_variant_new("(s)", g_application_get_application_id(application)),
      nullptr, G_DBUS_CALL_FLAGS_NONE, -1, nullptr, nullptr);
  if (result != nullptr) g_variant_unref(result);
}

// "closing" from the app: its window is hidden and it is cleaning up before it ends. "release": the app is about to
// start a new copy of itself (after an update, or a folder move) and end, so the new copy must not hand itself to this
// one.
static void instance_method_cb(FlMethodChannel* channel, FlMethodCall* call,
                               gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  const gchar* name = fl_method_call_get_name(call);
  if (strcmp(name, "closing") == 0) {
    self->closing = TRUE;
    fl_method_call_respond_success(call, nullptr, nullptr);
  } else if (strcmp(name, "minSize") == 0) {
    // The window's smallest size, as GTK's own size request of the app's view: GTK keeps it (a hint set straight on
    // the GdkWindow is overwritten by GTK's own at the next maximize or resize) and widens a window that is smaller.
    FlValue* args = fl_method_call_get_args(call);
    FlValue* w = args == nullptr ? nullptr : fl_value_lookup_string(args, "width");
    FlValue* h = args == nullptr ? nullptr : fl_value_lookup_string(args, "height");
    if (self->view != nullptr && w != nullptr && h != nullptr && fl_value_get_type(w) == FL_VALUE_TYPE_FLOAT &&
        fl_value_get_type(h) == FL_VALUE_TYPE_FLOAT) {
      gtk_widget_set_size_request(self->view, static_cast<gint>(fl_value_get_float(w)),
                                  static_cast<gint>(fl_value_get_float(h)));
    }
    fl_method_call_respond_success(call, nullptr, nullptr);
  } else if (strcmp(name, "release") == 0) {
    self->closing = TRUE;
    release_name(G_APPLICATION(self));
    fl_method_call_respond_success(call, nullptr, nullptr);
  } else {
    fl_method_call_respond_not_implemented(call, nullptr);
  }
}

// The window is going, so the app is ending. The channel goes first, while the engine it talks through still runs.
static void window_destroy_cb(MyApplication* self) {
  self->window = nullptr;
  self->view = nullptr;
  self->closing = TRUE;
  g_clear_object(&self->instance_channel);
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  // A second start of the app (same data folder) activates this one instead of opening another window.
  if (self->closing) {
    g_debug("started again while closing: starts afresh once closed");
    self->restart = TRUE;
    return;
  }
  if (self->window != nullptr) {
    g_debug("activated by another start of the app");
    gtk_window_present(self->window);
    return;
  }
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  self->window = window;
  g_signal_connect_swapped(window, "destroy", G_CALLBACK(window_destroy_cb),
                           self);

  // No system title bar: the app draws its own top row (lib/ui/title_bar.dart). An empty title bar that
  // is never shown keeps GTK drawing the window's shadow and resize edges, on every desktop.
  gtk_window_set_titlebar(window, gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0));
  gtk_window_set_title(window, "Run My AI");

  gtk_window_set_default_size(window, 1280, 720);

  // A see-through window, so the app can round its corners (lib/ui/title_bar.dart, WindowShape): GTK paints no
  // background of its own, and the shadow it draws around the window follows the same rounding (8 px; none when
  // maximized, which GTK handles itself).
  GdkScreen* screen = gtk_window_get_screen(window);
  GdkVisual* visual = gdk_screen_get_rgba_visual(screen);
  if (visual != nullptr && gdk_screen_is_composited(screen)) {
    gtk_widget_set_visual(GTK_WIDGET(window), visual);
  }
  GtkCssProvider* css = gtk_css_provider_new();
  gtk_css_provider_load_from_data(
      css, "window.background { background-color: transparent; } decoration { border-radius: 8px; }", -1,
      nullptr);
  gtk_style_context_add_provider_for_screen(screen, GTK_STYLE_PROVIDER(css),
                                            GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
  g_object_unref(css);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // See-through (the app paints its own background, with rounded corners).
  gdk_rgba_parse(&background_color, "#00000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));
  self->view = GTK_WIDGET(view);

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->instance_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "runmyai/instance", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      self->instance_channel, instance_method_cb, self, nullptr);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  // Started again while closing: give up the app's name now, so the new start (main.cc) becomes the running app
  // instead of handing itself to this ending one.
  if (self->restart) release_name(application);

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  g_clear_object(&self->instance_channel);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

gboolean my_application_restart_requested(MyApplication* self) {
  return self->restart;
}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  // One running app per data folder: a second start activates the first. The default data folder keeps the plain id
  // (the data folder's own path is made from it); a data folder set by RUNMYAI_DATA_DIR gets an id of its own, so a
  // copy of the app with its own data runs beside the usual one.
  const gchar* data_dir = g_getenv("RUNMYAI_DATA_DIR");
  g_autofree gchar* id = nullptr;
  if (data_dir != nullptr) {
    g_autofree gchar* path = g_canonicalize_filename(data_dir, nullptr);
    g_autofree gchar* sum =
        g_compute_checksum_for_string(G_CHECKSUM_SHA256, path, -1);
    id = g_strdup_printf("%s.d%.16s", APPLICATION_ID, sum);
  } else {
    id = g_strdup(APPLICATION_ID);
  }

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", id, "flags",
                                     static_cast<GApplicationFlags>(0), nullptr));
}
