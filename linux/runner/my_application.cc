#include "my_application.h"

#include <cairo.h>
#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_WAYLAND
#include <gdk/gdkwayland.h>
#endif

#include <cstring>

#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  FlView* view;
  GtkWindow* window;
  guint reveal_timer_id;
  gboolean first_frame_received;
  gint last_opaque_width;
  gint last_opaque_height;
};

struct RevealContext {
  MyApplication* app;
  GWeakRef window_ref;
};

static bool env_contains_ci(const char* env_name, const char* needle) {
  const char* value = g_getenv(env_name);
  if (value == nullptr || *value == '\0' || needle == nullptr ||
      *needle == '\0') {
    return false;
  }
  g_autofree gchar* lower_value = g_ascii_strdown(value, -1);
  g_autofree gchar* lower_needle = g_ascii_strdown(needle, -1);
  return std::strstr(lower_value, lower_needle) != nullptr;
}

static bool env_is_truthy(const char* value) {
  if (value == nullptr || *value == '\0') {
    return false;
  }
  return g_ascii_strcasecmp(value, "1") == 0 ||
         g_ascii_strcasecmp(value, "true") == 0 ||
         g_ascii_strcasecmp(value, "yes") == 0 ||
         g_ascii_strcasecmp(value, "on") == 0;
}

static bool env_is_falsy(const char* value) {
  if (value == nullptr || *value == '\0') {
    return false;
  }
  return g_ascii_strcasecmp(value, "0") == 0 ||
         g_ascii_strcasecmp(value, "false") == 0 ||
         g_ascii_strcasecmp(value, "no") == 0 ||
         g_ascii_strcasecmp(value, "off") == 0;
}

static bool is_kde_plasma() {
  return env_contains_ci("XDG_CURRENT_DESKTOP", "kde") ||
         env_contains_ci("DESKTOP_SESSION", "plasma") ||
         env_contains_ci("DESKTOP_SESSION", "kde") ||
         g_getenv("KDE_FULL_SESSION") != nullptr ||
         g_getenv("KDE_SESSION_VERSION") != nullptr;
}

static bool is_wayland_display(GtkWidget* widget) {
#ifdef GDK_WINDOWING_WAYLAND
  GdkDisplay* display = widget != nullptr ? gtk_widget_get_display(widget)
                                          : gdk_display_get_default();
  if (display != nullptr) {
    return GDK_IS_WAYLAND_DISPLAY(display) != FALSE;
  }
#else
  (void)widget;
#endif
  return g_getenv("WAYLAND_DISPLAY") != nullptr ||
         env_contains_ci("XDG_SESSION_TYPE", "wayland");
}

static bool window_uses_csd(GtkWidget* window) {
  if (window == nullptr) {
    return false;
  }
  GtkStyleContext* context = gtk_widget_get_style_context(window);
  return context != nullptr &&
         gtk_style_context_has_class(context, GTK_STYLE_CLASS_CSD) != FALSE;
}

static bool prefers_dark_theme() {
  if (env_contains_ci("GTK_THEME", ":dark") ||
      env_contains_ci("GTK_THEME", "-dark")) {
    return true;
  }
  GtkSettings* settings = gtk_settings_get_default();
  if (settings != nullptr) {
    gboolean prefer_dark = FALSE;
    g_object_get(settings, "gtk-application-prefer-dark-theme", &prefer_dark,
                 nullptr);
    if (prefer_dark) {
      return true;
    }
    g_autofree gchar* theme_name = nullptr;
    g_object_get(settings, "gtk-theme-name", &theme_name, nullptr);
    if (theme_name != nullptr) {
      g_autofree gchar* lower = g_ascii_strdown(theme_name, -1);
      if (std::strstr(lower, "dark") != nullptr) {
        return true;
      }
    }
  }
  return false;
}

static gboolean should_enable_impeller() {
  const char* override_val = g_getenv("MEWHUB_LINUX_IMPELLER");
  if (env_is_truthy(override_val)) {
    return TRUE;
  }
  if (env_is_falsy(override_val)) {
    return FALSE;
  }
  // Under Flutter 3.47 on Linux, Impeller uses OpenGL ES rather than Vulkan,
  // which adds significant startup latency and causes frame stutter / driver
  // regressions on KDE Plasma Wayland, Mesa, NVIDIA, and virtualized GPUs.
  // Default to Skia OpenGL on Linux while allowing opt-in via
  // MEWHUB_LINUX_IMPELLER=1 (or `mewhub --impeller`).
  return FALSE;
}

static bool gdk_backend_selects_x11() {
  const char* backend = g_getenv("GDK_BACKEND");
  if (backend == nullptr || *backend == '\0') {
    return false;
  }
  g_autofree gchar* lower = g_ascii_strdown(backend, -1);
  char* comma = std::strchr(lower, ',');
  if (comma != nullptr) {
    *comma = '\0';
  }
  g_strstrip(lower);
  return std::strcmp(lower, "x11") == 0;
}

static bool is_wayland_session_env() {
  const char* wayland_display = g_getenv("WAYLAND_DISPLAY");
  const bool wayland_session =
      (wayland_display != nullptr && *wayland_display != '\0') ||
      env_contains_ci("XDG_SESSION_TYPE", "wayland");
  return wayland_session && !gdk_backend_selects_x11();
}

void my_application_configure_environment() {
  // Respect MEWHUB_LINUX_BACKEND / MEWHUB_GDK_BACKEND even when the binary is
  // launched directly without mewhub-launch.sh.
  if (g_getenv("GDK_BACKEND") == nullptr) {
    const char* backend = g_getenv("MEWHUB_LINUX_BACKEND");
    if (backend == nullptr || *backend == '\0') {
      backend = g_getenv("MEWHUB_GDK_BACKEND");
    }
    if (backend != nullptr && *backend != '\0' &&
        g_ascii_strcasecmp(backend, "auto") != 0) {
      g_setenv("GDK_BACKEND", backend, FALSE);
    }
  }

  // On KDE Plasma (especially Wayland), disable GTK3 client-side decorations
  // unless explicitly requested so KWin uses fast hardware server-side
  // decorations (SSD) instead of software-composited invisible CSD shadow
  // borders that severely degrade drag, resize, and frame pacing.
  if (is_kde_plasma() && g_getenv("GTK_CSD") == nullptr) {
    g_setenv("GTK_CSD", "0", FALSE);
  }

  // Under Wayland, FlView/GtkGLArea + GTK3 GdkFrameClock already synchronize
  // presentation to wl_surface_frame callbacks. Leaving Mesa/NVIDIA OpenGL
  // swap-interval vsync enabled causes a second blocking vblank wait that
  // halves frame rate on KDE Plasma Wayland (especially on high-refresh or
  // fractional-scaled monitors). Allow opt-in via MEWHUB_LINUX_VSYNC=1 and
  // never overwrite user-supplied driver env vars.
  if (is_wayland_session_env() &&
      !env_is_truthy(g_getenv("MEWHUB_LINUX_VSYNC"))) {
    if (g_getenv("vblank_mode") == nullptr) {
      g_setenv("vblank_mode", "0", FALSE);
    }
    if (g_getenv("__GL_SYNC_TO_VBLANK") == nullptr) {
      g_setenv("__GL_SYNC_TO_VBLANK", "0", FALSE);
    }
  }
}

static void set_gdk_window_opaque(GdkWindow* gdk_window, int width,
                                  int height) {
  if (gdk_window == nullptr || width <= 0 || height <= 0) {
    return;
  }
  cairo_rectangle_int_t rect = {0, 0, width, height};
  cairo_region_t* region = cairo_region_create_rectangle(&rect);
  gdk_window_set_opaque_region(gdk_window, region);
  cairo_region_destroy(region);
}

// Advertises a full-surface opaque region to KWin/Wayland (skipping unnecessary
// behind-window alpha blending & compositor blur) and disables GTK3's redundant
// CPU cairo_fill/pixman_fill background repaint once Flutter owns the canvas.
static void sync_surface_performance_hints(MyApplication* self, bool force) {
  if (self == nullptr || self->window == nullptr) {
    return;
  }
  GtkWidget* window_widget = GTK_WIDGET(self->window);
  if (!gtk_widget_get_realized(window_widget)) {
    return;
  }

  const bool csd = window_uses_csd(window_widget);
  if (!csd && self->first_frame_received) {
    // FlView renders 100% of the opaque client area. Marking the SSD toplevel
    // app-paintable stops gtk_window_draw() from clearing the entire backing
    // buffer with CPU pixman_fill on every Flutter frame (a major bottleneck on
    // Wayland fractional-scaled / HiDPI buffers).
    if (!gtk_widget_get_app_paintable(window_widget)) {
      gtk_widget_set_app_paintable(window_widget, TRUE);
    }
  }

  GtkAllocation alloc;
  gtk_widget_get_allocation(window_widget, &alloc);
  if (alloc.width <= 0 || alloc.height <= 0) {
    return;
  }
  if (!force && alloc.width == self->last_opaque_width &&
      alloc.height == self->last_opaque_height) {
    return;
  }

  GdkWindow* toplevel_gdk = gtk_widget_get_window(window_widget);
  if (!csd) {
    set_gdk_window_opaque(toplevel_gdk, alloc.width, alloc.height);
  }

  if (self->view != nullptr && gtk_widget_get_realized(GTK_WIDGET(self->view))) {
    GdkWindow* view_gdk = gtk_widget_get_window(GTK_WIDGET(self->view));
    if (view_gdk != nullptr && view_gdk != toplevel_gdk) {
      GtkAllocation view_alloc;
      gtk_widget_get_allocation(GTK_WIDGET(self->view), &view_alloc);
      set_gdk_window_opaque(view_gdk, view_alloc.width, view_alloc.height);
    }
  }

  self->last_opaque_width = alloc.width;
  self->last_opaque_height = alloc.height;
}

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
    sync_surface_performance_hints(ctx->app, true);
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

static void window_realize_cb(GtkWidget* /*widget*/, gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  sync_surface_performance_hints(self, true);
}

static void window_scale_factor_cb(GObject* /*object*/,
                                   GParamSpec* /*pspec*/,
                                   gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  sync_surface_performance_hints(self, true);
}

static gboolean window_map_event_cb(GtkWidget* /*widget*/,
                                    GdkEvent* /*event*/,
                                    gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  sync_surface_performance_hints(self, true);
  return FALSE;
}

static void window_size_allocate_cb(GtkWidget* /*widget*/,
                                    GtkAllocation* /*allocation*/,
                                    gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  sync_surface_performance_hints(self, false);
}

static void window_destroy_cb(GtkWidget* /*widget*/, gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  cancel_reveal_timer(self);
  self->first_frame_received = FALSE;
  self->last_opaque_width = 0;
  self->last_opaque_height = 0;
}

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  cancel_reveal_timer(self);
  self->first_frame_received = TRUE;
  GtkWidget* toplevel = gtk_widget_get_toplevel(GTK_WIDGET(view));
  if (toplevel != nullptr && !gtk_widget_get_visible(toplevel)) {
    gtk_widget_show(toplevel);
  }
  sync_surface_performance_hints(self, true);
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);

  cancel_reveal_timer(self);
  self->first_frame_received = FALSE;
  self->last_opaque_width = 0;
  self->last_opaque_height = 0;

  if (self->window != nullptr) {
    g_object_remove_weak_pointer(G_OBJECT(self->window),
                                 reinterpret_cast<gpointer*>(&self->window));
    self->window = nullptr;
  }

  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  gtk_window_set_default_size(window, 1280, 820);
  // Always keep native server-side decorations (no GtkHeaderBar CSD) so KDE
  // Plasma / KWin renders hardware-accelerated SSD without GTK3's heavy
  // software-composited invisible shadow borders.
  gtk_window_set_decorated(window, TRUE);

  // On X11 (non-Wayland), prefer the opaque system RGB visual over an RGBA
  // visual so the compositor skips alpha-blending the window surface. On
  // Wayland, the opaque region is advertised via gdk_window_set_opaque_region.
  if (!is_wayland_display(GTK_WIDGET(window))) {
    GdkScreen* screen = gtk_widget_get_screen(GTK_WIDGET(window));
    if (screen != nullptr) {
      GdkVisual* visual = gdk_screen_get_system_visual(screen);
      if (visual != nullptr) {
        gtk_widget_set_visual(GTK_WIDGET(window), visual);
      }
    }
  }

  self->window = window;
  g_object_add_weak_pointer(G_OBJECT(window),
                            reinterpret_cast<gpointer*>(&self->window));

  gtk_window_set_title(window, "MewHub");
  set_window_icon(window);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);
  fl_dart_project_set_enable_impeller(project, should_enable_impeller());

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Match MewHub's light cream (#FBF7F1) or night espresso (#16130F) opaque
  // canvas so startup never flashes black or requests an alpha-composited
  // Wayland surface.
  gdk_rgba_parse(&background_color,
                 prefers_dark_theme() ? "#16130F" : "#FBF7F1");
  background_color.alpha = 1.0;
  fl_view_set_background_color(view, &background_color);

  if (self->view != nullptr) {
    g_object_remove_weak_pointer(G_OBJECT(self->view),
                                 reinterpret_cast<gpointer*>(&self->view));
    self->view = nullptr;
  }
  self->view = view;
  g_object_add_weak_pointer(G_OBJECT(view),
                            reinterpret_cast<gpointer*>(&self->view));
  g_signal_connect(window, "realize", G_CALLBACK(window_realize_cb), self);
  g_signal_connect(window, "map-event", G_CALLBACK(window_map_event_cb), self);
  g_signal_connect(window, "notify::scale-factor",
                   G_CALLBACK(window_scale_factor_cb), self);
  g_signal_connect(window, "size-allocate",
                   G_CALLBACK(window_size_allocate_cb), self);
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
  self->first_frame_received = FALSE;
  self->last_opaque_width = 0;
  self->last_opaque_height = 0;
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
