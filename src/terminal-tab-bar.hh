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

#pragma once

#include <gtk/gtk.h>

G_BEGIN_DECLS

#define TERMINAL_TYPE_TAB_BAR (terminal_tab_bar_get_type ())
G_DECLARE_FINAL_TYPE (TerminalTabBar, terminal_tab_bar, TERMINAL, TAB_BAR, GtkBox)

/* The rounded tabs for the pages of @notebook, whose own tabs should be hidden.
 *
 * "close-screen" (TerminalScreen*): the user wants to close a tab
 * "show-menu" (GdkEvent*, or nullptr from the keyboard): for the current tab
 */
GtkWidget *terminal_tab_bar_new (GtkNotebook *notebook);

/* At the end of the bar */
GtkWidget *terminal_tab_bar_get_action_box (TerminalTabBar *bar);

void terminal_tab_bar_set_position (TerminalTabBar *bar,
                                    GtkPositionType position);

G_END_DECLS
