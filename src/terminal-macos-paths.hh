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

/* Installation directories.
 *
 * On Linux these are compile-time constants (see meson.build). On macOS the
 * programs run from inside an app that can be anywhere, so meson.build defines
 * the TERM_*DIR macros to call these functions instead. This header is included
 * into every source file by the compiler command line.
 */

#pragma once

char const* terminal_macos_get_bindir(void);
char const* terminal_macos_get_datadir(void);
char const* terminal_macos_get_libexecdir(void);
char const* terminal_macos_get_localedir(void);
char const* terminal_macos_get_pkglibdir(void);
