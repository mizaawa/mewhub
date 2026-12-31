#include "my_application.h"

#include <flutter_linux/flutter_linux.h>

#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  FlView* view;
  GtkWindow* window;
  guint reveal_timer_id;
};

struct RevealContext {
  MyApplication* app;
  GWeakRef window_ref;
};

static void reveal_context_free(gpointer data) {
  RevealContext* ctx = static_cast<RevealContext*>(data);
  g_weak_ref_clear(&ctx->window_ref);
  g_free(ctx);
}

static void cancel_reveal_timer(MyApplication* self) {
  if (self->reveal_timer_id != 0) {
    g_source_remove(self->reveal_timer_id);
    self->reveal_timer_id = 0;
  }
}

static gboolean reveal_window_timeout_cb(gpointer user_data) {
  RevealContext* ctx = static_cast<RevealContext*>(user_data);
  ctx->app->reveal_timer_id = 0;
  GtkWidget* window = GTK_WIDGET(g_weak_ref_get(&ctx->window_ref));
  if (window != nullptr) {
    if (!gtk_widget_get_visible(window)) {
      gtk_widget_show(window);
    }
    g_object_unref(window);
  }
  return G_SOURCE_REMOVE;
}

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Resolves mewhub.png relative to the executable and applies it as window icon.
static void set_window_icon(GtkWindow* window) {
  g_autofree gchar* exe_path = g_file_read_link("/proc/self/exe", nullptr);
  if (exe_path == nullptr) {
    return;
  }
  g_autofree gchar* exe_dir = g_path_get_dirname(exe_path);
  g_autofree gchar* data_icon =
      g_build_filename(exe_dir, "data", "mewhub.png", nullptr);
  g_autofree gchar* sibling_icon =
      g_build_filename(exe_dir, "mewhub.png", nullptr);
  g_autofree gchar* parent_icon =
      g_build_filename(exe_dir, "..", "mewhub.png", nullptr);
  const gchar* candidates[] = {data_icon, sibling_icon, parent_icon};
  for (const gchar* path : candidates) {
    if (g_file_test(path, G_FILE_TEST_IS_REGULAR)) {
      g_autoptr(GError) error = nullptr;
      if (gtk_window_set_icon_from_file(window, path, &error)) {
        return;
      }
      if (error != nullptr) {
        g_warning("Failed to set window icon from %s: %s", path,
                  error->message);
      }
    }
  }
}

static void window_destroy_cb(GtkWidget* /*widget*/, gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  cancel_reveal_timer(self);
}

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  cancel_reveal_timer(self);
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);

  cancel_reveal_timer(self);
  if (self->window != nullptr) {
    g_object_remove_weak_pointer(G_OBJECT(self->window),
                                 reinterpret_cast<gpointer*>(&self->window));
    self->window = nullptr;
  }

  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  gtk_window_set_default_size(window, 1280, 820);
  self->window = window;
  g_object_add_weak_pointer(G_OBJECT(window),
                            reinterpret_cast<gpointer*>(&self->window));

  // If you want to use a header bar, uncomment the following lines.
  // Header bars are commonly used in GNOME based desktop environments and
  // allow additional widgets to be added to the title bar.
  // See https://docs.gtk.org/gtk3/class.HeaderBar.html
  // GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
  // gtk_widget_show(GTK_WIDGET(header_bar));
  // gtk_header_bar_set_show_close_button(header_bar, TRUE);
  // gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));

  gtk_window_set_title(window, "MewHub");
  set_window_icon(window);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Match MewHub's warm cream light canvas instead of flashing black.
  gdk_rgba_parse(&background_color, "#FBF7F1");
  fl_view_set_background_color(view, &background_color);
  if (self->view != nullptr) {
    g_object_remove_weak_pointer(G_OBJECT(self->view),
                                 reinterpret_cast<gpointer*>(&self->view));
    self->view = nullptr;
  }
  self->view = view;
  g_object_add_weak_pointer(G_OBJECT(view),
                            reinterpret_cast<gpointer*>(&self->view));
  g_signal_connect(window, "destroy", G_CALLBACK(window_destroy_cb), self);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  gtk_widget_grab_focus(GTK_WIDGET(view));

  // Fail-safe reveal timer so slow Wayland/Mesa/NVIDIA first-frame signals
  // never leave an invisible ghost process.
  RevealContext* ctx = g_new0(RevealContext, 1);
  ctx->app = self;
  g_weak_ref_init(&ctx->window_ref, window);
  self->reveal_timer_id = g_timeout_add_full(
      G_PRIORITY_DEFAULT, 1200, reveal_window_timeout_cb, ctx,
      reveal_context_free);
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
  cancel_reveal_timer(self);

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  cancel_reveal_timer(self);
  if (self->window != nullptr) {
    g_object_remove_weak_pointer(G_OBJECT(self->window),
                                 reinterpret_cast<gpointer*>(&self->window));
    self->window = nullptr;
  }
  if (self->view != nullptr) {
    g_object_remove_weak_pointer(G_OBJECT(self->view),
                                 reinterpret_cast<gpointer*>(&self->view));
    self->view = nullptr;
  }
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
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

static void my_application_init(MyApplication* self) {
  self->view = nullptr;
  self->window = nullptr;
  self->reveal_timer_id = 0;
}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_NON_UNIQUE, nullptr));
}
