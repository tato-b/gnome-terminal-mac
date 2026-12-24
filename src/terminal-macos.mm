/*
 * Copyright © 2026 tato-b
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <http://www.gnu.org/licenses/>.
 */

#include "config.h"

#import <Cocoa/Cocoa.h>
#import <CoreSpotlight/CoreSpotlight.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <crt_externs.h>
#include <langinfo.h>
#include <xlocale.h>
#include <libproc.h>
#include <initializer_list>
#include <locale.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <spawn.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/un.h>
#include <unistd.h>

#include <glib/gi18n.h>
#include <glib/gstdio.h>
#include <glib-unix.h>

#ifndef TERMINAL_CLIENT
#include <gtk/gtk.h>
#include <gdk/gdkquartz.h>
G_BEGIN_DECLS /* it lacks this */
#include <gdk/quartz/gdkquartz-cocoa-access.h>
G_END_DECLS
#include <vte/vte.h>
#endif

#include "terminal-macos.hh"
#include "terminal-defines.hh"
#include "terminal-libgsystem.hh"
#include "terminal-client-utils.hh"

#ifdef TERMINAL_SERVER
#include "terminal-app.hh"
#include "terminal-screen.hh"
#include "terminal-screen-container.hh"
#include "terminal-window.hh"
#endif

#define ENV_RUNTIME_DIR "GNOME_TERMINAL_MACOS_RUNTIME_DIR"
/* Launch test instances like the real app, not just as a program */
#define ENV_LAUNCH_APP "GNOME_TERMINAL_MACOS_LAUNCH_APP"
#define BUNDLE_ID "io.github.tato-b.GnomeTerminal"
#define DBUS_NAME "org.freedesktop.DBus"
#define DBUS_PATH "/org/freedesktop/DBus"

/* How long to wait for the app to come up */
#define LAUNCH_TIMEOUT_US (20 * G_USEC_PER_SEC)
#define RELAUNCH_TIMEOUT_US (3 * G_USEC_PER_SEC)

static char** child_environ;
static char* bundle_path; /* …/GNOME Terminal.app, or nullptr if not in an app */

static char* bin_dir;
static char* data_dir;
static char* libexec_dir;
static char* locale_dir;
static char* pkglib_dir;

char const* terminal_macos_get_bindir(void) { return bin_dir; }
char const* terminal_macos_get_datadir(void) { return data_dir; }
char const* terminal_macos_get_libexecdir(void) { return libexec_dir; }
char const* terminal_macos_get_localedir(void) { return locale_dir; }
char const* terminal_macos_get_pkglibdir(void) { return pkglib_dir; }

/* Directories */

static char*
dup_exe_path(void)
{
  char buf[PROC_PIDPATHINFO_MAXSIZE];
  if (proc_pidpath(getpid(), buf, sizeof(buf)) > 0)
    return realpath(buf, nullptr);

  uint32_t size = sizeof(buf);
  if (_NSGetExecutablePath(buf, &size) == 0)
    return realpath(buf, nullptr);

  return nullptr;
}

/* The preferences are an app inside the app, so look for the outermost one */
static char*
find_bundle(char const* exe)
{
  char* found = nullptr;
  gs_free char* dir = g_path_get_dirname(exe);
  while (!g_str_equal(dir, "/") && !g_str_equal(dir, ".")) {
    if (g_str_has_suffix(dir, ".app")) {
      gs_free char* probe = g_build_filename(dir, "Contents", "Resources", "share", "gnome-terminal", nullptr);
      if (g_file_test(probe, G_FILE_TEST_IS_DIR)) {
        g_free(found);
        found = g_strdup(dir);
      }
    }

    char* parent = g_path_get_dirname(dir);
    g_free(dir);
    dir = parent;
  }

  return found;
}

static void
init_directories(void)
{
  char* exe = dup_exe_path();
  if (exe)
    bundle_path = find_bundle(exe);
  free(exe);

  if (bundle_path) {
    bin_dir = g_build_filename(bundle_path, "Contents", "MacOS", nullptr);
    data_dir = g_build_filename(bundle_path, "Contents", "Resources", "share", nullptr);
    libexec_dir = g_build_filename(bundle_path, "Contents", "Helpers",
                                   "GNOME Terminal Preferences.app", "Contents", "MacOS", nullptr);
    locale_dir = g_build_filename(data_dir, "locale", nullptr);
    pkglib_dir = g_build_filename(data_dir, "gnome-terminal", nullptr);
  } else {
    /* Installed with "meson install" */
    bin_dir = g_strdup(TERM_STATIC_BINDIR);
    data_dir = g_strdup(TERM_STATIC_DATADIR);
    libexec_dir = g_strdup(TERM_STATIC_LIBEXECDIR);
    locale_dir = g_strdup(TERM_STATIC_LOCALEDIR);
    pkglib_dir = g_strdup(TERM_STATIC_PKGLIBDIR);
  }
}

/* Environment */

static bool
locale_is_utf8(char const* locale)
{
  auto const loc = newlocale(LC_CTYPE_MASK, locale, nullptr);
  if (!loc)
    return false;

  auto const codeset = nl_langinfo_l(CODESET, loc);
  auto const utf8 = codeset && g_ascii_strcasecmp(codeset, "UTF-8") == 0;
  freelocale(loc);
  return utf8;
}

/* Apps started from the Dock or Finder get no locale at all in the environment,
 * so derive it from the system settings, like Terminal.app does.
 */
static char*
dup_system_locale(void)
{
  @autoreleasepool {
    NSString* language = NSLocale.preferredLanguages.firstObject ?: @"en-US";
    NSLocale* locale = [NSLocale localeWithLocaleIdentifier:language];
    NSString* lang = locale.languageCode ?: @"en";
    NSString* region = locale.countryCode;
    NSString* system_region = NSLocale.currentLocale.countryCode;

    for (NSString* r in @[region ?: @"", system_region ?: @""]) {
      if (r.length == 0)
        continue;

      gs_free char* candidate = g_strdup_printf("%s_%s.UTF-8", lang.UTF8String, r.UTF8String);
      if (locale_is_utf8(candidate))
        return reinterpret_cast<char*>(g_steal_pointer(&candidate));
    }
  }

  return g_strdup("en_US.UTF-8");
}

static void
init_locale(void)
{
  char const* locale = nullptr;
  for (auto name : {"LC_ALL", "LC_CTYPE", "LANG"}) {
    locale = g_getenv(name);
    if (locale && locale[0])
      break;
    locale = nullptr;
  }

  if (locale && locale_is_utf8(locale))
    return;

  gs_free char* system = dup_system_locale();
  if (!locale) {
    /* Not set at all: programs in the terminal need this as well */
    g_setenv("LANG", system, true);
    child_environ = g_environ_setenv(child_environ, "LANG", system, true);
  } else {
    /* Set, but to something we cannot work with. Only change it for this process. */
    g_unsetenv("LC_ALL");
    g_setenv("LC_CTYPE", system, true);
  }
}

static void
prepend_path(char const* variable,
             char const* dir,
             char const* fallback)
{
  auto const old = g_getenv(variable);
  gs_free char* value = g_strjoin(":", dir, old && old[0] ? old : fallback, nullptr);
  g_setenv(variable, value, true);
}

static char const* get_runtime_dir(void);

static char*
dup_bus_path(void)
{
  return g_build_filename(get_runtime_dir(), "bus", nullptr);
}

#if defined(TERMINAL_SERVER) || defined(TERMINAL_PREFERENCES)

/* Makes the fonts in the app available to this process */
static void
register_fonts(void)
{
  @autoreleasepool {
    auto const dir = [[NSString stringWithUTF8String:data_dir] stringByAppendingPathComponent:@"fonts"];
    auto const urls = [NSFileManager.defaultManager contentsOfDirectoryAtURL:[NSURL fileURLWithPath:dir]
                                                  includingPropertiesForKeys:nil
                                                                     options:0
                                                                       error:nil];
    for (NSURL* url in urls)
      CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, kCTFontManagerScopeProcess, nullptr);
  }
}

#endif

void
terminal_macos_early_init(void)
{
  child_environ = g_get_environ();

  init_directories();
  init_locale();

  if (bundle_path) {
    prepend_path("XDG_DATA_DIRS", data_dir, "/usr/local/share:/usr/share");

    gs_free char* schemas = g_build_filename(data_dir, "glib-2.0", "schemas", nullptr);
    g_setenv("GSETTINGS_SCHEMA_DIR", schemas, true);

    gs_free char* loaders = g_build_filename(pkglib_dir, "loaders.cache", nullptr);
    g_setenv("GDK_PIXBUF_MODULE_FILE", loaders, true);

    gs_free char* resources = g_build_filename(bundle_path, "Contents", "Resources", nullptr);
    g_setenv("GTK_DATA_PREFIX", resources, true);
    g_setenv("GTK_EXE_PREFIX", resources, true);

#if defined(TERMINAL_SERVER) || defined(TERMINAL_PREFERENCES)
    // Before anything looks for fonts, since Pango does that only once
    register_fonts();
#endif
  }

  /* There is no dconf service on macOS. Without this, glib would use
   * NSUserDefaults, which knows nothing about the types of the keys and does
   * not notice changes. The key file is ~/.config/glib-2.0/settings/keyfile.
   */
  g_setenv("GSETTINGS_BACKEND", "keyfile", false);

#ifndef TERMINAL_CLIENT
  // All windows have a header bar, like on Wayland
  g_setenv("GTK_CSD", "1", true);
#endif

  /* All D-Bus users in this process talk to our own bus */
  gs_free char* bus = dup_bus_path();
  gs_free char* escaped = g_dbus_address_escape_value(bus);
  gs_free char* address = g_strdup_printf("unix:path=%s", escaped);
  g_setenv("DBUS_SESSION_BUS_ADDRESS", address, true);
}

char**
terminal_macos_dup_child_environ(void)
{
  return g_strdupv(child_environ);
}

/* Private bus */

static bool
is_test_instance(void)
{
  auto const dir = g_getenv(ENV_RUNTIME_DIR);
  return dir && dir[0];
}

static char const*
get_runtime_dir(void)
{
  static char* dir;
  if (dir)
    return dir;

  if (is_test_instance()) {
    dir = g_strdup(g_getenv(ENV_RUNTIME_DIR));
  } else {
    /* This is private to the user, and short enough for a socket */
    char buf[PATH_MAX];
    auto const r = confstr(_CS_DARWIN_USER_CACHE_DIR, buf, sizeof(buf));
    if (r > 0 && r <= sizeof(buf))
      dir = g_build_filename(buf, "gnome-terminal", nullptr);
    else
      dir = g_build_filename(g_get_user_cache_dir(), "gnome-terminal", nullptr);
  }

  g_mkdir_with_parents(dir, 0700);
  return dir;
}

static int
lock_runtime_file(char const* name)
{
  gs_free char* path = g_build_filename(get_runtime_dir(), name, nullptr);
  auto const fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
  if (fd == -1)
    return -1;

  while (flock(fd, LOCK_EX) == -1 && errno == EINTR)
    ;
  return fd;
}

static bool
bus_is_alive(void)
{
  gs_free char* path = dup_bus_path();
  struct sockaddr_un addr{};
  addr.sun_family = AF_UNIX;
  if (g_strlcpy(addr.sun_path, path, sizeof(addr.sun_path)) >= sizeof(addr.sun_path))
    return false;

  auto const fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd == -1)
    return false;

  auto const r = connect(fd, reinterpret_cast<struct sockaddr*>(&addr), sizeof(addr));
  close(fd);
  return r == 0;
}

/* A connection of our own, since the shared one from g_bus_get_sync()
 * would exit the process when the bus goes away.
 */
static GDBusConnection*
bus_connect(GError** error)
{
  auto const connection =
    g_dbus_connection_new_for_address_sync(g_getenv("DBUS_SESSION_BUS_ADDRESS"),
                                           GDBusConnectionFlags(G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
                                                                G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION),
                                           nullptr, nullptr, error);
  if (connection)
    g_dbus_connection_set_exit_on_close(connection, false);
  return connection;
}

static bool
bus_name_has_owner(GDBusConnection* connection,
                   char const* name)
{
  gs_unref_variant auto reply =
    g_dbus_connection_call_sync(connection, DBUS_NAME, DBUS_PATH, DBUS_NAME,
                                "NameHasOwner", g_variant_new("(s)", name),
                                G_VARIANT_TYPE("(b)"),
                                G_DBUS_CALL_FLAGS_NONE, 2000, nullptr, nullptr);
  gboolean has_owner = false;
  if (reply)
    g_variant_get(reply, "(b)", &has_owner);
  return has_owner;
}

static bool
server_is_running(char const* app_id)
{
  if (!bus_is_alive())
    return false;

  gs_unref_object GDBusConnection* connection = bus_connect(nullptr);
  return connection && bus_name_has_owner(connection, app_id);
}

/* Starting programs */

static bool
spawn_detached(char const* const* argv,
               char const* const* envv,
               int inherit_fd,
               GError** error)
{
  posix_spawnattr_t attr;
  posix_spawnattr_init(&attr);
  posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT |
                           POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK);
  sigset_t set;
  sigfillset(&set);
  posix_spawnattr_setsigdefault(&attr, &set);
  sigemptyset(&set);
  posix_spawnattr_setsigmask(&attr, &set);

  posix_spawn_file_actions_t actions;
  posix_spawn_file_actions_init(&actions);
  posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0);
  if (is_test_instance()) {
    posix_spawn_file_actions_addinherit_np(&actions, 1);
    posix_spawn_file_actions_addinherit_np(&actions, 2);
  } else {
    posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0);
  }
  if (inherit_fd != -1)
    posix_spawn_file_actions_addinherit_np(&actions, inherit_fd);

  pid_t pid;
  auto const r = posix_spawn(&pid, argv[0], &actions, &attr,
                             const_cast<char**>(argv),
                             const_cast<char**>(envv));
  posix_spawn_file_actions_destroy(&actions);
  posix_spawnattr_destroy(&attr);

  if (r != 0) {
    g_set_error(error, G_IO_ERROR, g_io_error_from_errno(r),
                "Failed to run %s: %s", argv[0], g_strerror(r));
    return false;
  }

  return true;
}

static NSURL*
app_url(void)
{
  return bundle_path ? [NSURL fileURLWithPath:@(bundle_path) isDirectory:YES] : nil;
}

static bool
use_launch_services(void)
{
  return bundle_path && (!is_test_instance() || g_getenv(ENV_LAUNCH_APP));
}

static bool
open_app(bool launch,
         bool activate,
         GError** error)
{
  NSWorkspaceOpenConfiguration* config = [NSWorkspaceOpenConfiguration configuration];
  config.activates = activate;
  config.addsToRecentItems = NO;
  if (launch)
    config.arguments = @[@"--no-window"];
  if (is_test_instance()) {
    auto const env = [NSMutableDictionary<NSString*, NSString*> dictionary];
    for (auto name : {ENV_RUNTIME_DIR, "XDG_CONFIG_HOME", "HISTFILE"}) {
      if (auto const value = g_getenv(name))
        env[@(name)] = @(value);
    }
    config.environment = env;
  }

  /* The handler is called on another queue */
  __block NSError* open_error = nil;
  auto const done = dispatch_semaphore_create(0);
  [NSWorkspace.sharedWorkspace openApplicationAtURL:app_url()
                                      configuration:config
                                  completionHandler:^(NSRunningApplication* app, NSError* err) {
      open_error = [err retain];
      dispatch_semaphore_signal(done);
    }];
  auto const timed_out =
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC)) != 0;
  if (timed_out || open_error) {
    g_set_error(error, G_IO_ERROR, timed_out ? G_IO_ERROR_TIMED_OUT : G_IO_ERROR_FAILED,
                "Failed to open %s: %s", bundle_path,
                timed_out ? "timed out" : open_error.localizedDescription.UTF8String);
    return false;
  }

  return true;
}

static bool
launch_server(char const* app_id,
              GError** error)
{
  if (use_launch_services() && g_str_equal(app_id, TERMINAL_APPLICATION_ID))
    return open_app(true, true, error);

  /* A second instance, for development and tests */
  gs_free char* exe = bundle_path
    ? g_build_filename(bin_dir, "gnome-terminal-server", nullptr)
    : g_build_filename(libexec_dir, "gnome-terminal-server", nullptr);
  char const* const argv[] = { exe, "--no-window", "--app-id", app_id, nullptr };
  return spawn_detached(argv, child_environ, -1, error);
}

static bool server_launched;

gboolean
terminal_macos_ensure_server(char const* app_id,
                             GError** error)
{
  if (!app_id)
    app_id = TERMINAL_APPLICATION_ID;

  /* When run many times at once, only one must launch the app */
  auto const lock = lock_runtime_file("launch.lock");
  bool ok = true;

  @autoreleasepool {
    if (!server_is_running(app_id)) {
      server_launched = true;
      ok = launch_server(app_id, error);

      auto const start = g_get_monotonic_time();
      auto const deadline = start + LAUNCH_TIMEOUT_US;
      auto retry = start + RELAUNCH_TIMEOUT_US;
      while (ok && !server_is_running(app_id)) {
        if (g_get_monotonic_time() > deadline) {
          g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_TIMED_OUT,
                              "Timed out waiting for GNOME Terminal to start");
          ok = false;
          break;
        }
        if (g_get_monotonic_time() > retry) {
          /* It may have been about to quit, so that it wasn't launched again */
          ok = launch_server(app_id, error);
          retry += RELAUNCH_TIMEOUT_US;
        }
        g_usleep(10 * 1000);
      }
    }
  }

  if (lock != -1)
    close(lock);
  return ok;
}

void
terminal_macos_activate_server(void)
{
  /* A new one activates itself. Doing it here, too, makes the focus jump. */
  if (!use_launch_services() || server_launched)
    return;

  @autoreleasepool {
    open_app(false, true, nullptr);
  }
}

#if defined(TERMINAL_SERVER) || defined(TERMINAL_PREFERENCES)

/* Appearance */

static struct {
  TerminalMacosAppearanceFunc func;
  void* user_data;
} appearance;

gboolean
terminal_macos_get_system_is_dark(void)
{
  @autoreleasepool {
    /* Not NSApp.effectiveAppearance, since we override that */
    CFPreferencesAppSynchronize(kCFPreferencesAnyApplication);
    NSString* style = [NSUserDefaults.standardUserDefaults stringForKey:@"AppleInterfaceStyle"];
    return style && [style caseInsensitiveCompare:@"Dark"] == NSOrderedSame;
  }
}

static gboolean
appearance_changed_idle_cb(void* user_data)
{
  if (appearance.func)
    appearance.func(appearance.user_data);
  return G_SOURCE_REMOVE;
}

void
terminal_macos_watch_appearance(TerminalMacosAppearanceFunc func,
                                void* user_data)
{
  appearance.func = func;
  appearance.user_data = user_data;

  static id observer;
  if (observer)
    return;

  observer = [[NSDistributedNotificationCenter.defaultCenter
                addObserverForName:@"AppleInterfaceThemeChangedNotification"
                            object:nil
                             queue:nil
                        usingBlock:^(NSNotification* notification) {
        g_idle_add(appearance_changed_idle_cb, nullptr);
      }] retain];
}

void
terminal_macos_init_gtk(void)
{
  // The libraries look for their translations where they have been installed
  // when the app was built. They set that up when first used, so this needs to
  // come after that.
  auto const klass = g_type_class_ref(VTE_TYPE_TERMINAL);
  g_type_class_unref(klass);
  for (auto const domain : {"gtk30", "gtk30-properties", "vte-2.91", "libhandy", "glib20"}) {
    bindtextdomain(domain, terminal_macos_get_localedir());
    bind_textdomain_codeset(domain, "UTF-8");
  }

  // GTK uses 72 dpi here, but one point is 1/72 inch only on paper: everywhere
  // else it assumes 96 dpi. Use that, so that font sizes mean the same as they
  // do on Linux.
  auto const settings = gtk_settings_get_default();
  g_object_set(settings, "gtk-xft-dpi", 96 * PANGO_SCALE, nullptr);

  terminal_macos_window_init();
}

void
terminal_macos_set_option_as_alt(TerminalMacosOptionAsAlt mode)
{
  gdk_quartz_set_option_is_alt((mode & TERMINAL_MACOS_OPTION_AS_ALT_LEFT) != 0,
                               (mode & TERMINAL_MACOS_OPTION_AS_ALT_RIGHT) != 0);
}

void
terminal_macos_set_dark(gboolean dark)
{
  @autoreleasepool {
    NSApp.appearance = [NSAppearance appearanceNamed:dark ? NSAppearanceNameDarkAqua
                                                          : NSAppearanceNameAqua];
  }
}

/* Default terminal */

/* What opens a shell script or program that is double-clicked in Finder */
static NSArray<UTType*>*
default_types(void)
{
  auto const types = [NSMutableArray<UTType*> array];
  for (NSString* identifier in @[@"com.apple.terminal.shell-script", @"public.unix-executable"]) {
    UTType* type = [UTType typeWithIdentifier:identifier];
    if (type)
      [types addObject:type];
  }
  return types;
}

gboolean
terminal_macos_is_default(void)
{
  if (!bundle_path)
    return true; /* cannot change it anyway */

  @autoreleasepool {
    for (UTType* type in default_types()) {
      NSURL* url = [NSWorkspace.sharedWorkspace URLForApplicationToOpenContentType:type];
      NSString* identifier = url ? [NSBundle bundleWithURL:url].bundleIdentifier : nil;
      if (![identifier isEqualToString:@BUNDLE_ID])
        return false;
    }
  }

  return true;
}

gboolean
terminal_macos_make_default(void)
{
  if (!bundle_path || is_test_instance())
    return false;

  @autoreleasepool {
    auto const group = dispatch_group_create();
    __block bool ok = true;
    for (UTType* type in default_types()) {
      dispatch_group_enter(group);
      [NSWorkspace.sharedWorkspace setDefaultApplicationAtURL:app_url()
                                            toOpenContentType:type
                                            completionHandler:^(NSError* error) {
          if (error) {
            g_printerr("Failed to become the default terminal: %s\n",
                       error.localizedDescription.UTF8String);
            ok = false;
          }
          dispatch_group_leave(group);
        }];
    }

    /* The system may ask the user, so do not wait forever */
    dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
    return ok;
  }
}

/* Opening links */

/* Whether opening @url would run something. Text printed by a program in the
 * terminal can contain a link to any file, so those are only shown in Finder.
 */
static bool
url_is_dangerous(NSURL* url)
{
  NSNumber* is_directory = nil;
  NSNumber* is_package = nil;
  NSNumber* is_executable = nil;
  UTType* type = nil;
  [url getResourceValue:&is_directory forKey:NSURLIsDirectoryKey error:nil];
  [url getResourceValue:&is_package forKey:NSURLIsPackageKey error:nil];
  [url getResourceValue:&is_executable forKey:NSURLIsExecutableKey error:nil];
  [url getResourceValue:&type forKey:NSURLContentTypeKey error:nil];

  if (is_directory.boolValue)
    return is_package.boolValue;

  if (is_executable.boolValue)
    return true;

  for (UTType* t in @[UTTypeExecutable, UTTypeScript, UTTypeApplication]) {
    if ([type conformsToType:t])
      return true;
  }

  for (NSString* ext in @[@"command", @"tool", @"terminal", @"pkg", @"mpkg", @"dmg", @"webloc",
                          @"inetloc", @"fileloc", @"workflow", @"action", @"mobileconfig", @"jar"]) {
    if ([url.pathExtension caseInsensitiveCompare:ext] == NSOrderedSame)
      return true;
  }

  return false;
}

gboolean
terminal_macos_open_uri(char const* uri,
                        GError** error)
{
  @autoreleasepool {
    NSURL* url = [NSURL URLWithString:@(uri)];
    if (!url) {
      gs_free char* escaped = g_uri_escape_string(uri, G_URI_RESERVED_CHARS_ALLOWED_IN_PATH "?#[]%", false);
      url = [NSURL URLWithString:@(escaped)];
    }
    if (!url || !url.scheme) {
      g_set_error(error, G_IO_ERROR, G_IO_ERROR_INVALID_ARGUMENT, "Invalid address “%s”", uri);
      return false;
    }

    if (url.isFileURL) {
      url = [NSURL fileURLWithPath:url.path.stringByResolvingSymlinksInPath];
      if (![url checkResourceIsReachableAndReturnError:nil]) {
        g_set_error(error, G_IO_ERROR, G_IO_ERROR_NOT_FOUND, "No such file or directory: %s", url.path.UTF8String);
        return false;
      }
      if (url_is_dangerous(url)) {
        [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[url]];
        return true;
      }
    }

    if (![NSWorkspace.sharedWorkspace URLForApplicationToOpenURL:url]) {
      g_set_error(error, G_IO_ERROR, G_IO_ERROR_NOT_SUPPORTED,
                  "No application is installed for “%s” links", url.scheme.UTF8String);
      return false;
    }

    if (![NSWorkspace.sharedWorkspace openURL:url]) {
      g_set_error(error, G_IO_ERROR, G_IO_ERROR_FAILED, "Failed to open “%s”", uri);
      return false;
    }
  }

  return true;
}

/* The manual is converted to HTML at build time, see macos/build.sh */
gboolean
terminal_macos_show_help(char const* topic,
                         GError** error)
{
  gs_free char* page = g_strdup_printf("%s.html", topic ? topic : "index");

  for (auto langs = g_get_language_names(); langs && *langs; ++langs) {
    gs_free char* path = g_build_filename(data_dir, "help", *langs, "gnome-terminal", page, nullptr);
    if (!g_file_test(path, G_FILE_TEST_EXISTS))
      continue;

    @autoreleasepool {
      if ([NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:@(path)]])
        return true;
    }
  }

  gs_free char* path = g_build_filename(data_dir, "help", "C", "gnome-terminal", page, nullptr);
  @autoreleasepool {
    if (g_file_test(path, G_FILE_TEST_EXISTS) &&
        [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:@(path)]])
      return true;
  }

  g_set_error(error, G_IO_ERROR, G_IO_ERROR_NOT_FOUND, "Help page not found: %s", path);
  return false;
}

#endif /* TERMINAL_SERVER || TERMINAL_PREFERENCES */

#ifdef TERMINAL_SERVER

/* Processes */

char*
terminal_macos_dup_process_cwd(int pid)
{
  struct proc_vnodepathinfo info;
  if (proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, sizeof(info)) != sizeof(info) ||
      info.pvi_cdir.vip_path[0] != '/')
    return nullptr;

  return g_strdup(info.pvi_cdir.vip_path);
}

/* Returns the same as /proc/PID/cmdline on Linux: the
 * arguments, each terminated with a nul byte.
 */
char*
terminal_macos_dup_process_args(int pid,
                                gsize* len)
{
  int mib[3] = { CTL_KERN, KERN_PROCARGS2, pid };
  size_t size = 0;
  if (sysctl(mib, 3, nullptr, &size, nullptr, 0) == 0 && size > sizeof(int)) {
    gs_free auto buf = reinterpret_cast<char*>(g_malloc0(size + 1));
    if (sysctl(mib, 3, buf, &size, nullptr, 0) == 0 && size > sizeof(int)) {
      /* argc, the path of the program, padding, then argv and the environment */
      int argc;
      memcpy(&argc, buf, sizeof(argc));
      auto const end = buf + size;
      auto p = buf + sizeof(argc);
      while (p < end && *p)
        ++p;
      while (p < end && !*p)
        ++p;

      auto q = p;
      for (int i = 0; i < argc && q < end; ++i)
        q += strlen(q) + 1;
      if (q > end)
        q = end;
      if (q > p) {
        *len = q - p;
        auto const args = reinterpret_cast<char*>(g_malloc0(*len + 1));
        memcpy(args, p, *len);
        return args;
      }
    }
  }

  /* Not allowed for processes of other users, e.g. sudo */
  struct proc_bsdshortinfo info;
  if (proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, sizeof(info)) == sizeof(info)) {
    auto const name = g_strndup(info.pbsi_comm, sizeof(info.pbsi_comm));
    *len = strlen(name) + 1;
    return name;
  }

  return nullptr;
}

/* Bus server */

static int
read_bus_pid(void)
{
  gs_free char* path = g_build_filename(get_runtime_dir(), "bus.pid", nullptr);
  gs_free char* contents = nullptr;
  if (!g_file_get_contents(path, &contents, nullptr, nullptr))
    return -1;

  auto const pid = int(g_ascii_strtoll(contents, nullptr, 10));
  char exe[PROC_PIDPATHINFO_MAXSIZE];
  if (pid <= 1 || proc_pidpath(pid, exe, sizeof(exe)) <= 0 ||
      !g_str_has_suffix(exe, "/dbus-daemon"))
    return -1;

  return pid;
}

/* Called with the lock held */
static bool
start_bus(GError** error)
{
  if (bus_is_alive())
    return true;

  gs_free char* socket = dup_bus_path();
  gs_free char* config = g_build_filename(get_runtime_dir(), "bus.conf", nullptr);
  gs_free char* pid = g_build_filename(get_runtime_dir(), "bus.pid", nullptr);
  gs_free char* address = g_markup_escape_text(g_getenv("DBUS_SESSION_BUS_ADDRESS"), -1);
  gs_free char* pid_escaped = g_markup_escape_text(pid, -1);

  /* Like the standard session bus, but without any services that it could start */
  gs_free char* contents =
    g_strdup_printf("<!DOCTYPE busconfig PUBLIC \"-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN\"\n"
                    " \"http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd\">\n"
                    "<busconfig>\n"
                    "  <type>session</type>\n"
                    "  <listen>%s</listen>\n"
                    "  <auth>EXTERNAL</auth>\n"
                    "  <pidfile>%s</pidfile>\n"
                    "  <policy context=\"default\">\n"
                    "    <allow send_destination=\"*\" eavesdrop=\"true\"/>\n"
                    "    <allow eavesdrop=\"true\"/>\n"
                    "    <allow own=\"*\"/>\n"
                    "  </policy>\n"
                    "  <limit name=\"max_incoming_bytes\">1000000000</limit>\n"
                    "  <limit name=\"max_outgoing_bytes\">1000000000</limit>\n"
                    "  <limit name=\"max_message_size\">1000000000</limit>\n"
                    "</busconfig>\n",
                    address, pid_escaped);
  if (!g_file_set_contents(config, contents, -1, error))
    return false;

  g_unlink(socket);
  g_unlink(pid);

  gs_free char* exe = bundle_path
    ? g_build_filename(bundle_path, "Contents", "Helpers", "dbus-daemon", nullptr)
    : g_find_program_in_path("dbus-daemon");
  if (!exe) {
    g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_NOT_FOUND, "dbus-daemon not found");
    return false;
  }

  int fds[2];
  if (pipe(fds) == -1) {
    g_set_error_literal(error, G_IO_ERROR, g_io_error_from_errno(errno), g_strerror(errno));
    return false;
  }
  fcntl(fds[0], F_SETFD, FD_CLOEXEC);

  gs_free char* config_arg = g_strconcat("--config-file=", config, nullptr);
  gs_free char* address_arg = g_strdup_printf("--print-address=%d", fds[1]);
  char const* const argv[] = { exe, config_arg, "--nofork", "--nosyslog", address_arg, nullptr };
  char const* const envv[] = { "PATH=/usr/bin:/bin", nullptr };
  auto const spawned = spawn_detached(argv, envv, fds[1], error);
  close(fds[1]);

  /* It prints the address when it is ready, or closes the pipe when it fails */
  char c;
  ssize_t r = 0;
  if (spawned) {
    do {
      r = read(fds[0], &c, 1);
    } while (r == -1 && errno == EINTR);
  }
  close(fds[0]);

  if (spawned && r != 1)
    g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_FAILED, "dbus-daemon failed to start");
  return spawned && r == 1;
}

/* Stops the bus, unless another instance still uses it */
static void
stop_bus(void)
{
  auto const lock = lock_runtime_file("bus.lock");
  auto const pid = read_bus_pid();
  gs_unref_object GDBusConnection* connection = pid != -1 ? bus_connect(nullptr) : nullptr;
  bool idle = false;

  /* Give the clients the time to receive the last messages, and to go away */
  for (int i = 0; connection && !idle && i < 25; ++i) {
    gs_unref_variant auto reply =
      g_dbus_connection_call_sync(connection, DBUS_NAME, DBUS_PATH, DBUS_NAME, "ListNames",
                                  nullptr, G_VARIANT_TYPE("(as)"),
                                  G_DBUS_CALL_FLAGS_NONE, 1000, nullptr, nullptr);
    if (!reply)
      break;

    gs_unref_variant auto names = g_variant_get_child_value(reply, 0);
    idle = g_variant_n_children(names) <= 2; /* the bus itself, and @connection */
    if (!idle)
      g_usleep(20 * 1000);
  }

  if (idle) {
    gs_free char* socket = dup_bus_path();
    g_unlink(socket);
    kill(pid, SIGTERM);
  }

  if (lock != -1)
    close(lock);
}

/* Set while we own the name on the bus */
static bool stop_bus_at_exit;

/* The default action would leave the bus running, since it skips atexit().
 * After a crash that can't be helped; the next server uses, and stops, that bus.
 */
static gboolean
exit_signal_cb(void* user_data)
{
  g_settings_sync();
  exit(128 + GPOINTER_TO_INT(user_data));
  return G_SOURCE_REMOVE;
}

static void
stop_bus_atexit(void)
{
  if (!stop_bus_at_exit)
    return;
  stop_bus_at_exit = false;

  /* Drop the shared connection first, since stop_bus() waits for that */
  gs_unref_object GDBusConnection* connection = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
  if (connection) {
    g_dbus_connection_set_exit_on_close(connection, false);
    g_dbus_connection_flush_sync(connection, nullptr, nullptr);
    g_dbus_connection_close_sync(connection, nullptr, nullptr);
  }
  stop_bus();
}

static bool open_window_on_launch;

gboolean
terminal_macos_server_init(char const* app_id,
                           gboolean open_window,
                           int* exit_status)
{
  if (!app_id)
    app_id = TERMINAL_APPLICATION_ID;

  open_window_on_launch = open_window;

  gs_free_error GError* error = nullptr;
  auto const lock = lock_runtime_file("bus.lock");
  auto const started = start_bus(&error);
  if (lock != -1)
    close(lock);

  if (!started) {
    g_printerr("Failed to start the message bus: %s\n", error->message);
    *exit_status = EXIT_FAILURE;
    return false;
  }

  if (server_is_running(app_id)) {
    /* Another copy of the app is running already, let that one open the window */
    *exit_status = EXIT_SUCCESS;
    if (open_window) {
      gs_free char* exe = g_build_filename(bin_dir, "gnome-terminal", nullptr);
      char const* const argv[] = { exe, "--app-id", app_id, nullptr };
      if (!spawn_detached(argv, child_environ, -1, &error)) {
        g_printerr("%s\n", error->message);
        *exit_status = EXIT_FAILURE;
      }
    }
    return false;
  }

  stop_bus_at_exit = true;
  atexit(stop_bus_atexit);
  for (auto sig : {SIGHUP, SIGINT, SIGTERM})
    g_unix_signal_add(sig, exit_signal_cb, GINT_TO_POINTER(sig));
  return true;
}

/* New terminals. This does the same as the client. */

struct NewTerminalData {
  char* cwd;
  char** argv;
};

static void
new_terminal_exec_cb(GObject* source,
                     GAsyncResult* result,
                     void* user_data)
{
  gs_free_error GError* error = nullptr;
  gs_unref_variant auto reply =
    g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), result, &error);
  if (!reply)
    g_printerr("Error: %s\n", error->message);

  g_application_release(g_application_get_default());
}

static void
new_terminal_created_cb(GObject* source,
                        GAsyncResult* result,
                        void* user_data)
{
  auto const data = reinterpret_cast<NewTerminalData*>(user_data);
  gs_free_error GError* error = nullptr;
  gs_unref_variant auto reply =
    g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), result, &error);
  if (reply) {
    char const* path;
    g_variant_get(reply, "(&o)", &path);

    GVariantBuilder options;
    g_variant_builder_init(&options, G_VARIANT_TYPE("a{sv}"));
    terminal_client_append_exec_options(&options, true /* pass environment */, data->cwd,
                                        nullptr, 0, data->argv == nullptr);

    auto const argc = data->argv ? int(g_strv_length(data->argv)) : 0;
    g_dbus_connection_call(G_DBUS_CONNECTION(source),
                           g_dbus_connection_get_unique_name(G_DBUS_CONNECTION(source)),
                           path, TEMRINAL_RECEIVER_INTERFACE_NAME, "Exec",
                           g_variant_new("(@a{sv}@aay)",
                                         g_variant_builder_end(&options),
                                         g_variant_new_bytestring_array(data->argv, argc)),
                           nullptr, G_DBUS_CALL_FLAGS_NONE, -1, nullptr,
                           new_terminal_exec_cb, nullptr);
  } else {
    g_printerr("Error creating terminal: %s\n", error->message);
    g_application_release(g_application_get_default());
  }

  g_free(data->cwd);
  g_strfreev(data->argv);
  g_free(data);
}

void
terminal_macos_new_terminal(char const* cwd,
                            char const* const* argv,
                            gboolean in_tab)
{
  open_window_on_launch = false; /* there is a window now */

  auto const app = g_application_get_default();
  auto const connection = g_application_get_dbus_connection(app);
  g_return_if_fail(connection != nullptr);

  auto const data = g_new0(NewTerminalData, 1);
  data->cwd = g_strdup(cwd ? cwd : g_get_home_dir());
  data->argv = g_strdupv(const_cast<char**>(argv));

  GVariantBuilder options;
  g_variant_builder_init(&options, G_VARIANT_TYPE("a{sv}"));
  g_variant_builder_add(&options, "{sv}", "encoding", g_variant_new_string("UTF-8"));
  g_variant_builder_add(&options, "{sv}", "active", g_variant_new_boolean(true));
  g_variant_builder_add(&options, "{sv}", "present-window", g_variant_new_boolean(true));

  auto const window = in_tab ? gtk_application_get_active_window(GTK_APPLICATION(app)) : nullptr;
  if (window && GTK_IS_APPLICATION_WINDOW(window))
    g_variant_builder_add(&options, "{sv}", "window-id",
                          g_variant_new_uint32(gtk_application_window_get_id(GTK_APPLICATION_WINDOW(window))));

  g_application_hold(app);
  g_dbus_connection_call(connection, g_dbus_connection_get_unique_name(connection),
                         TERMINAL_FACTORY_OBJECT_PATH, TERMINAL_FACTORY_INTERFACE_NAME,
                         "CreateInstance",
                         g_variant_new("(@a{sv})", g_variant_builder_end(&options)),
                         G_VARIANT_TYPE("(o)"), G_DBUS_CALL_FLAGS_NONE, -1, nullptr,
                         new_terminal_created_cb, data);
}

static void
new_terminal_for_url(NSURL* url,
                     bool in_tab)
{
  if (!url.isFileURL)
    return;

  NSNumber* is_directory = nil;
  [url getResourceValue:&is_directory forKey:NSURLIsDirectoryKey error:nil];
  if (is_directory.boolValue) {
    terminal_macos_new_terminal(url.path.fileSystemRepresentation, nullptr, in_tab);
    return;
  }

  /* A script or program. Run it in a shell, and stay in that shell afterwards. */
  gs_free char* quoted = g_shell_quote(url.path.fileSystemRepresentation);
  auto const shell = g_environ_getenv(child_environ, "SHELL");
  gs_free char* shell_quoted = g_shell_quote(shell && shell[0] ? shell : "/bin/zsh");
  gs_free char* command = g_strdup_printf("%s; exec %s -l", quoted, shell_quoted);
  char const* const argv[] = { shell && shell[0] ? shell : "/bin/zsh", "-l", "-c", command, nullptr };
  gs_free char* dir = g_strdup(url.path.stringByDeletingLastPathComponent.fileSystemRepresentation);
  terminal_macos_new_terminal(dir, argv, in_tab);
}

/* Proxies */

static void
add_proxy(void (*set_env)(GHashTable*, char const*, char*),
          GHashTable* env_table,
          NSDictionary* proxies,
          CFStringRef enable_key,
          CFStringRef host_key,
          CFStringRef port_key,
          char const* scheme,
          char const* variable)
{
  NSString* host = proxies[(__bridge NSString*)host_key];
  NSNumber* port = proxies[(__bridge NSString*)port_key];
  if (![proxies[(__bridge NSString*)enable_key] boolValue] || host.length == 0)
    return;

  set_env(env_table, variable,
          port ? g_strdup_printf("%s://%s:%d/", scheme, host.UTF8String, port.intValue)
               : g_strdup_printf("%s://%s/", scheme, host.UTF8String));
}

/* The proxies from System Settings, for programs that only look at the environment */
void
terminal_macos_add_proxy_env(void (*set_env)(GHashTable*, char const*, char*),
                             GHashTable* env_table)
{
  @autoreleasepool {
    NSDictionary* proxies = [(NSDictionary*)SCDynamicStoreCopyProxies(nullptr) autorelease];
    if (!proxies)
      return;

    auto const before = g_hash_table_size(env_table);
    add_proxy(set_env, env_table, proxies, kSCPropNetProxiesHTTPEnable, kSCPropNetProxiesHTTPProxy,
              kSCPropNetProxiesHTTPPort, "http", "http_proxy");
    add_proxy(set_env, env_table, proxies, kSCPropNetProxiesHTTPSEnable, kSCPropNetProxiesHTTPSProxy,
              kSCPropNetProxiesHTTPSPort, "http", "https_proxy");
    add_proxy(set_env, env_table, proxies, kSCPropNetProxiesFTPEnable, kSCPropNetProxiesFTPProxy,
              kSCPropNetProxiesFTPPort, "http", "ftp_proxy");
    add_proxy(set_env, env_table, proxies, kSCPropNetProxiesSOCKSEnable, kSCPropNetProxiesSOCKSProxy,
              kSCPropNetProxiesSOCKSPort, "socks", "all_proxy");

    NSArray<NSString*>* exceptions = proxies[(__bridge NSString*)kSCPropNetProxiesExceptionsList];
    if (g_hash_table_size(env_table) != before && exceptions.count)
      set_env(env_table, "no_proxy", g_strdup([exceptions componentsJoinedByString:@","].UTF8String));
  }
}

/* Spotlight finds the open terminals, the counterpart of the search provider
 * for GNOME Shell. That one is asked while the user types, here the terminals
 * must be in an index. It is stored on disk, so unlike on Linux it does not
 * have the arguments of the running command, or text from the terminal.
 */

#define SEARCH_UPDATE_INTERVAL_S 5

static NSMutableDictionary<NSString*, NSString*>* search_items; /* uuid → what was indexed */

static NSString*
search_domain(void)
{
  /* Other instances must not remove the ones from the real app */
  auto const dir = g_getenv(ENV_RUNTIME_DIR);
  return dir ? [@"terminals-" stringByAppendingString:@(dir).lastPathComponent] : @"terminals";
}

static gboolean
search_update_cb(void* user_data)
{
  @autoreleasepool {
    auto const changed = [NSMutableArray<CSSearchableItem*> array];
    auto const gone = [NSMutableSet<NSString*> setWithArray:search_items.allKeys];

    for (auto l = gtk_application_get_windows(GTK_APPLICATION(g_application_get_default())); l; l = l->next) {
      if (!TERMINAL_IS_WINDOW(l->data))
        continue;

      gs_free_list GList* containers = terminal_window_list_screen_containers(TERMINAL_WINDOW(l->data));
      for (auto c = containers; c; c = c->next) {
        auto const screen = terminal_screen_container_get_screen(TERMINAL_SCREEN_CONTAINER(c->data));
        gs_free char* process = nullptr;
        gs_free char* cwd = terminal_screen_get_current_dir(screen);
        auto const title = terminal_screen_get_title(screen);
        terminal_screen_has_foreground_process(screen, &process, nullptr);

        auto const uuid = @(terminal_screen_get_uuid(screen));
        NSString* name = title && title[0] ? @(title) : @(_("Terminal"));
        NSString* dir = cwd ? @(cwd) : nil;
        NSString* program = process ? @(process) : nil;
        if (!name || !uuid)
          continue; /* not UTF-8 */

        [gone removeObject:uuid];
        auto const state = [NSString stringWithFormat:@"%@\n%@\n%@", name, dir, program];
        if ([search_items[uuid] isEqualToString:state])
          continue;
        search_items[uuid] = state;

        auto const attributes =
          [[[CSSearchableItemAttributeSet alloc] initWithContentType:UTTypeItem] autorelease];
        attributes.title = attributes.displayName = name;
        auto const words = [NSMutableArray<NSString*> arrayWithObject:@"terminal"];
        if (program)
          [words addObject:program];
        if (dir) {
          [words addObjectsFromArray:dir.pathComponents];
          attributes.contentDescription =
            program ? [NSString stringWithFormat:@"%@ — %@", program, dir.stringByAbbreviatingWithTildeInPath]
                    : dir.stringByAbbreviatingWithTildeInPath;
        }
        attributes.keywords = words;

        auto const item = [[[CSSearchableItem alloc] initWithUniqueIdentifier:uuid
                                                             domainIdentifier:search_domain()
                                                                 attributeSet:attributes] autorelease];
        /* In case it isn't removed because of a crash */
        item.expirationDate = [NSDate dateWithTimeIntervalSinceNow:7 * 24 * 3600];
        [changed addObject:item];
      }
    }

    auto const index = CSSearchableIndex.defaultSearchableIndex;
    if (changed.count)
      [index indexSearchableItems:changed completionHandler:nil];
    if (gone.count) {
      [search_items removeObjectsForKeys:gone.allObjects];
      [index deleteSearchableItemsWithIdentifiers:gone.allObjects completionHandler:nil];
    }
  }
  return G_SOURCE_CONTINUE;
}

static void
search_clear(bool wait)
{
  auto const done = dispatch_semaphore_create(0);
  [CSSearchableIndex.defaultSearchableIndex
    deleteSearchableItemsWithDomainIdentifiers:@[search_domain()]
                             completionHandler:^(NSError* error) { dispatch_semaphore_signal(done); }];
  if (wait)
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC));
  dispatch_release(done);
}

static void
search_stop(void)
{
  @autoreleasepool {
    search_clear(true);
  }
}

static void
search_start(void)
{
  if (!CSSearchableIndex.isIndexingAvailable)
    return;

  search_items = [[NSMutableDictionary alloc] init];
  search_clear(false);
  g_timeout_add_seconds(SEARCH_UPDATE_INTERVAL_S, search_update_cb, nullptr);
  atexit(search_stop);
}

/* Cocoa */

#define FRONT_CHECK_DELAY_MS 250
#define CLIENT_REQUEST_TIMEOUT_US (3 * G_USEC_PER_SEC)

static gint64 last_client_request = -CLIENT_REQUEST_TIMEOUT_US;
static gint64 last_client_window = -CLIENT_REQUEST_TIMEOUT_US;

void
terminal_macos_client_request(void)
{
  last_client_request = g_get_monotonic_time();
}

/* Launching the app also activates it, but then it has no window yet, and macOS
 * may give the focus back to the app that was in front before.
 */
static gboolean
bring_to_front_cb(void* user_data)
{
  auto const window = gtk_application_get_active_window(GTK_APPLICATION(g_application_get_default()));
  auto const gdk_window = window ? gtk_widget_get_window(GTK_WIDGET(window)) : nullptr;
  if (!gdk_window || (gdk_window_get_state(gdk_window) & GDK_WINDOW_STATE_ICONIFIED))
    return G_SOURCE_REMOVE;

  if (NSApp.active && NSApp.keyWindow)
    return G_SOURCE_REMOVE;

  [NSApp activateIgnoringOtherApps:YES];
  [gdk_quartz_window_get_nswindow(gdk_window) makeKeyAndOrderFront:nil];
  return G_SOURCE_REMOVE;
}

void
terminal_macos_client_window_presented(void)
{
  last_client_window = g_get_monotonic_time();
  g_idle_add(bring_to_front_cb, nullptr);
  g_timeout_add(FRONT_CHECK_DELAY_MS, bring_to_front_cb, nullptr);
}

/* How long the request to open a file or for a service may take after launching */
#define LAUNCH_REQUEST_DELAY_MS 500

static gboolean
open_launch_window_cb(void* user_data)
{
  if (open_window_on_launch)
    terminal_macos_new_terminal(nullptr, nullptr, false);
  return G_SOURCE_REMOVE;
}

@interface GnomeTerminalDelegate : NSObject <NSApplicationDelegate>
@end

@implementation GnomeTerminalDelegate

- (void)applicationDidFinishLaunching:(NSNotification*)notification
{
  NSApp.servicesProvider = self;

  /* Not when launched to open a file or for a service, those open their own window.
   * The key can also be false for other reasons, like after the app was killed.
   */
  NSNumber* is_default = notification.userInfo[NSApplicationLaunchIsDefaultLaunchKey];
  if (!is_default || is_default.boolValue)
    open_launch_window_cb(nullptr);
  else
    g_timeout_add(LAUNCH_REQUEST_DELAY_MS, open_launch_window_cb, nullptr);
}

- (void)applicationDidBecomeActive:(NSNotification*)notification
{
  if (g_get_monotonic_time() - last_client_request < CLIENT_REQUEST_TIMEOUT_US)
    g_idle_add(bring_to_front_cb, nullptr);
}

/* The focus was lost right after opening a window. If the user hasn't clicked or
 * typed since then, it was the previous app that got it back, see above.
 */
- (void)applicationDidResignActive:(NSNotification*)notification
{
  auto const elapsed = g_get_monotonic_time() - last_client_window;
  if (elapsed > G_USEC_PER_SEC)
    return;
  for (auto type : {kCGEventLeftMouseDown, kCGEventRightMouseDown, kCGEventKeyDown, kCGEventFlagsChanged}) {
    if (CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateCombinedSessionState, type) * G_USEC_PER_SEC < elapsed)
      return;
  }
  last_client_window = -CLIENT_REQUEST_TIMEOUT_US; /* only once */
  g_idle_add(bring_to_front_cb, nullptr);
}

/* Clicked in the Dock, or opened again */
- (BOOL)applicationShouldHandleReopen:(NSApplication*)sender
                    hasVisibleWindows:(BOOL)visible
{
  if (visible)
    return YES;

  bool have_window = false;
  for (auto l = gtk_application_get_windows(GTK_APPLICATION(g_application_get_default())); l; l = l->next) {
    have_window = true;
    gtk_window_present(GTK_WINDOW(l->data));
    break;
  }

  /* This is also called when a client brings the app to the front. Its terminal
   * may be gone already if the command was quick, don't open another one. */
  if (!have_window && g_get_monotonic_time() - last_client_request > CLIENT_REQUEST_TIMEOUT_US)
    terminal_macos_new_terminal(nullptr, nullptr, false);
  return NO;
}

- (void)application:(NSApplication*)application openURLs:(NSArray<NSURL*>*)urls
{
  for (NSURL* url in urls)
    new_terminal_for_url(url, false);
}

/* A terminal was chosen in Spotlight */
- (BOOL)application:(NSApplication*)application
  continueUserActivity:(NSUserActivity*)activity
    restorationHandler:(void (^)(NSArray<id<NSUserActivityRestoring>>*))handler
{
  if (![activity.activityType isEqualToString:CSSearchableItemActionType])
    return NO;

  NSString* uuid = activity.userInfo[CSSearchableItemActivityIdentifier];
  auto const screen = uuid ? terminal_app_get_screen_by_uuid(terminal_app_get(), uuid.UTF8String) : nullptr;
  auto const toplevel = screen ? gtk_widget_get_toplevel(GTK_WIDGET(screen)) : nullptr;
  if (!toplevel || !TERMINAL_IS_WINDOW(toplevel))
    return NO;

  terminal_window_switch_screen(TERMINAL_WINDOW(toplevel), screen);
  gtk_window_present(GTK_WINDOW(toplevel));
  [NSApp activateIgnoringOtherApps:YES];
  return YES;
}

- (NSMenu*)applicationDockMenu:(NSApplication*)sender
{
  NSMenu* menu = [[[NSMenu alloc] init] autorelease];
  NSMenuItem* item = [menu addItemWithTitle:@(_("New Window"))
                                     action:@selector(newWindow:)
                              keyEquivalent:@""];
  item.target = self;
  item = [menu addItemWithTitle:@(_("Preferences"))
                         action:@selector(showPreferences:)
                  keyEquivalent:@""];
  item.target = self;
  return menu;
}

- (void)newWindow:(id)sender
{
  terminal_macos_new_terminal(nullptr, nullptr, false);
  [NSApp activateIgnoringOtherApps:YES];
}

- (void)showPreferences:(id)sender
{
  g_action_group_activate_action(G_ACTION_GROUP(g_application_get_default()), "preferences", nullptr);
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication*)sender
{
  terminal_app_quit_all();

  /* On logout or shutdown, canceling would stop that, so only
   * do it if there are windows left that wait for confirmation.
   */
  NSAppleEventDescriptor* event = NSAppleEventManager.sharedAppleEventManager.currentAppleEvent;
  if ([event attributeDescriptorForKeyword:kAEQuitReason] &&
      !gtk_application_get_windows(GTK_APPLICATION(g_application_get_default())))
    return NSTerminateNow;

  /* The main loop ends by itself after the last window is closed */
  return NSTerminateCancel;
}

- (BOOL)applicationSupportsSecureRestorableState:(NSApplication*)app
{
  return YES;
}

/* Services menu, the counterpart of "Open in Terminal" in Nautilus */

- (void)openPasteboard:(NSPasteboard*)pasteboard inTab:(bool)in_tab error:(NSString**)error
{
  NSArray<NSURL*>* urls =
    [pasteboard readObjectsForClasses:@[NSURL.class]
                              options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
  auto const dirs = [NSMutableOrderedSet<NSString*> orderedSet];
  for (NSURL* url in urls) {
    NSNumber* is_directory = nil;
    [url getResourceValue:&is_directory forKey:NSURLIsDirectoryKey error:nil];
    [dirs addObject:is_directory.boolValue ? url.path : url.path.stringByDeletingLastPathComponent];
  }

  if (dirs.count == 0) {
    *error = @"No folder is selected";
    return;
  }

  for (NSString* dir in dirs)
    terminal_macos_new_terminal(dir.fileSystemRepresentation, nullptr, in_tab);
  [NSApp activateIgnoringOtherApps:YES];
}

- (void)openWindowHere:(NSPasteboard*)pasteboard userData:(NSString*)data error:(NSString**)error
{
  [self openPasteboard:pasteboard inTab:false error:error];
}

- (void)openTabHere:(NSPasteboard*)pasteboard userData:(NSString*)data error:(NSString**)error
{
  [self openPasteboard:pasteboard inTab:true error:error];
}

@end

void
terminal_macos_set_window_menu(char const* title)
{
  /* GTK only creates the menus in an idle handler */
  auto const str = [@(title) retain];
  dispatch_async(dispatch_get_main_queue(), ^{
    NSApp.windowsMenu = [NSApp.mainMenu itemWithTitle:str].submenu;
    [str release];
  });
}

void
terminal_macos_server_setup_app(GApplication* app)
{
  @autoreleasepool {
    static GnomeTerminalDelegate* delegate;
    delegate = [[GnomeTerminalDelegate alloc] init];
    NSApp.delegate = delegate;

    /* These belong to GNOME Terminal's own tabs */
    NSWindow.allowsAutomaticWindowTabbing = NO;

    search_start();

    [NSUserDefaults.standardUserDefaults registerDefaults:@{
        /* No press-and-hold accent popup: keys must repeat */
        @"ApplePressAndHoldEnabled": @NO,
        /* No "Start Dictation" and "Emoji & Symbols" items in the Edit menu */
        @"NSDisabledDictationMenuItem": @YES,
        @"NSDisabledCharacterPaletteMenuItem": @YES,
      }];
  }
}

#endif /* TERMINAL_SERVER */
