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

/* The macOS counterpart of what D-Bus activation, the session bus, the desktop
 * file, GNOME Shell and gnome-settings-daemon do for gnome-terminal on Linux.
 */

#pragma once

#include <glib.h>
#include <gio/gio.h>

#include "terminal-enums.hh"

/* Common to all programs */

/* Must be the first call in main(). Finds the app bundle, remembers the
 * environment as it was, and then sets up the environment for this process.
 */
void terminal_macos_early_init(void);

/* The environment to give to programs running in the terminal, without
 * the changes that terminal_macos_early_init() made for our own use.
 */
char** terminal_macos_dup_child_environ(void);

/* Client */

/* Makes sure that the server for @app_id runs, by launching the app if necessary. */
gboolean terminal_macos_ensure_server(char const* app_id,
                                      GError** error);

/* Brings the app to the front */
void terminal_macos_activate_server(void);

#if defined(TERMINAL_SERVER) || defined(TERMINAL_PREFERENCES)

/* Adjusts settings and paths in GTK and other libraries. Call after hdy_init() */
void terminal_macos_init_gtk(void);

/* Windows look and move like they do on Ubuntu */
void terminal_macos_window_init(void);
/* Don't look for a place for this GtkWindow, it already has one */
void terminal_macos_window_set_placed(void* window);
/* Puts the middle of the header bar at a position of GDK, if there is space */
void terminal_macos_window_place_at(void* window,
                                    int x,
                                    int y);
/* The GtkWindow of this app that is directly below the pointer, not counting @icon */
void* terminal_macos_window_below_pointer(void* icon);

void terminal_macos_set_option_as_alt(TerminalMacosOptionAsAlt mode);

/* Called with the new state when the user changes the system appearance */
typedef void (*TerminalMacosAppearanceFunc)(void* user_data);

gboolean terminal_macos_get_system_is_dark(void);
void terminal_macos_watch_appearance(TerminalMacosAppearanceFunc func,
                                     void* user_data);

/* Makes native parts (title bars, menus) follow the GTK theme */
void terminal_macos_set_dark(gboolean dark);

/* The default handler for scripts and executables opened from Finder */
gboolean terminal_macos_is_default(void);
gboolean terminal_macos_make_default(void);

gboolean terminal_macos_open_uri(char const* uri,
                                 GError** error);
gboolean terminal_macos_show_help(char const* topic,
                                  GError** error);

#endif

#ifdef TERMINAL_SERVER

/* Starts the private bus if necessary. Returns %FALSE if the server should
 * exit immediately with *@exit_status, e.g. since it is already running.
 */
gboolean terminal_macos_server_init(char const* app_id,
                                    gboolean open_window,
                                    int* exit_status);

/* Cocoa integration, after gtk_init() */
void terminal_macos_server_setup_app(GApplication* app);

/* A client has asked for a terminal, and will now bring the app to the front */
void terminal_macos_client_request(void);

/* The window for that has been presented. It must end up in front of other apps. */
void terminal_macos_client_window_presented(void);

/* Lets macOS add the list of windows to the menu with that title */
void terminal_macos_set_window_menu(char const* title);

/* Opens a new terminal, optionally in @cwd and running @argv */
void terminal_macos_new_terminal(char const* cwd,
                                 char const* const* argv,
                                 gboolean in_tab);

char* terminal_macos_dup_process_cwd(int pid);
char* terminal_macos_dup_process_args(int pid,
                                      gsize* len);

void terminal_macos_add_proxy_env(void (*set_env)(GHashTable*, char const*, char*),
                                  GHashTable* env_table);

/* Implemented by the platform independent code */
void terminal_app_quit_all(void);

#endif /* TERMINAL_SERVER */
