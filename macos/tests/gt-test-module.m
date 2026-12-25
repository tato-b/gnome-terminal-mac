/*
 * gt-test-module: a GTK module that lets a test script drive a running
 * GNOME Terminal process from the inside.
 *
 * It is loaded with GTK_MODULES=/path/to/libgttest.dylib and listens on the
 * unix socket $GT_TEST_SOCKET_DIR/<program>.sock.  Each connection sends one
 * command line and gets one reply.  Input events are created as NSEvents and
 * queued on NSApp, so they take the same path through GDK's Quartz backend as
 * real key presses and clicks.  No Accessibility or Screen Recording
 * permission is needed, and other applications never see the events.
 *
 * Never load this into a terminal you are using for real work.
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

#import <Cocoa/Cocoa.h>
#import <CoreSpotlight/CoreSpotlight.h>
#import <Carbon/Carbon.h>
#include <dlfcn.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <string.h>
#include <gio/gio.h>
#include <gio/gunixsocketaddress.h>
#include <gtk/gtk.h>
#include <gdk/gdkquartz.h>
#include <gdk/quartz/gdkquartz-cocoa-access.h>

static GSocketService *service;

typedef CGImageRef (*WindowImageFunc) (CGRect, uint32_t, uint32_t, uint32_t);
typedef char *(*GetTextFunc) (GtkWidget *, int);
typedef void (*FeedChildFunc) (GtkWidget *, const char *, gssize);

/* ---- lookup helpers ---- */

static NSWindow *
native_window (GtkWidget *widget)
{
  GdkWindow *w = gtk_widget_get_window (widget);
  return w ? gdk_quartz_window_get_nswindow (gdk_window_get_toplevel (w)) : nil;
}

static GList *
shown_toplevels (void)
{
  GList *res = NULL, *l = gtk_window_list_toplevels ();
  for (GList *t = l; t; t = t->next)
    if (gtk_widget_get_mapped (t->data) && gtk_widget_get_window (t->data))
      res = g_list_prepend (res, t->data);
  g_list_free (l);
  return res;
}

static GtkWidget *
toplevel_nr (int n)
{
  GList *l = shown_toplevels ();
  GtkWidget *res = NULL;
  if (n < 100)
    res = g_list_nth_data (l, n);
  else /* native window number */
    for (GList *t = l; t && !res; t = t->next)
      if ([native_window (t->data) windowNumber] == n)
        res = t->data;
  g_list_free (l);
  return res;
}

static void
prepend_cb (GtkWidget *w, gpointer data)
{
  GList **l = data;
  *l = g_list_prepend (*l, w);
}

static GList *
children_of (GtkWidget *w)
{
  GList *l = NULL;
  if (GTK_IS_CONTAINER (w))
    gtk_container_forall (GTK_CONTAINER (w), prepend_cb, &l);
  return g_list_reverse (l);
}

static GtkWidget *
find_mapped_type (GtkWidget *w, GType type)
{
  if (!gtk_widget_get_mapped (w))
    return NULL;
  if (G_TYPE_CHECK_INSTANCE_TYPE (w, type))
    return w;
  GList *c = children_of (w);
  GtkWidget *res = NULL;
  for (GList *t = c; t && !res; t = t->next)
    res = find_mapped_type (t->data, type);
  g_list_free (c);
  return res;
}

static GtkWidget *
terminal_of (GtkWidget *top)
{
  GType t = g_type_from_name ("VteTerminal");
  return t && top ? find_mapped_type (top, t) : NULL;
}

/* ---- dumping ---- */

static void
dump_widget (GtkWidget *w, GtkWidget *top, int depth, GString *out)
{
  int x = 0, y = 0;
  GtkAllocation a;

  if (!gtk_widget_get_mapped (w))
    return;
  gtk_widget_get_allocation (w, &a);
  gtk_widget_translate_coordinates (w, top, 0, 0, &x, &y);
  const char *name = GTK_IS_BUILDABLE (w) ? gtk_buildable_get_name (GTK_BUILDABLE (w)) : NULL;
  g_string_append_printf (out, "%*s%s id=%s %d,%d %dx%d%s%s", depth * 2, "",
                          G_OBJECT_TYPE_NAME (w), name ? name : "-",
                          x, y, a.width, a.height,
                          gtk_widget_is_sensitive (w) ? "" : " insensitive",
                          gtk_widget_has_focus (w) ? " FOCUS" : "");
  g_autofree char *tip = GTK_IS_LABEL (w) || GTK_IS_ENTRY (w) ? NULL : gtk_widget_get_tooltip_text (w);
  if (tip)
    g_string_append_printf (out, " tip=\"%s\"", tip);
  if (GTK_IS_LABEL (w))
    g_string_append_printf (out, " text=\"%s\"", gtk_label_get_text (GTK_LABEL (w)));
  if (GTK_IS_ENTRY (w))
    g_string_append_printf (out, " text=\"%s\"", gtk_entry_get_text (GTK_ENTRY (w)));
  if (GTK_IS_TOGGLE_BUTTON (w))
    g_string_append_printf (out, " active=%d", gtk_toggle_button_get_active (GTK_TOGGLE_BUTTON (w)));
  if (GTK_IS_COMBO_BOX (w))
    g_string_append_printf (out, " active=%d", gtk_combo_box_get_active (GTK_COMBO_BOX (w)));
  g_string_append_c (out, '\n');

  GList *c = children_of (w);
  for (GList *t = c; t; t = t->next)
    dump_widget (t->data, top, depth + 1, out);
  g_list_free (c);
}

static void
dump_menu (NSMenu *menu, int depth, GString *out)
{
  if ([menu delegate] && [[menu delegate] respondsToSelector:@selector (menuNeedsUpdate:)])
    [[menu delegate] menuNeedsUpdate:menu];
  [menu update];
  for (NSMenuItem *i in [menu itemArray]) {
    g_string_append_printf (out, "%*s%s%s%s%s%s mods=%lx\n", depth * 2, "",
                            [i isSeparatorItem] ? "---" : [[i title] UTF8String],
                            [i isEnabled] ? "" : " (disabled)",
                            [i state] ? " (on)" : "",
                            [[i keyEquivalent] length] ? " key=" : "",
                            [[i keyEquivalent] UTF8String],
                            (unsigned long) [i keyEquivalentModifierMask]);
    if ([i submenu])
      dump_menu ([i submenu], depth + 1, out);
  }
}

/* ---- screenshots ---- */

static gboolean
shot_cairo (GtkWidget *top, const char *file)
{
  int scale = 2, w = gtk_widget_get_allocated_width (top), h = gtk_widget_get_allocated_height (top);
  cairo_surface_t *s = cairo_image_surface_create (CAIRO_FORMAT_ARGB32, w * scale, h * scale);
  cairo_surface_set_device_scale (s, scale, scale);
  cairo_t *cr = cairo_create (s);
  gtk_widget_draw (top, cr);
  cairo_destroy (cr);
  gboolean ok = cairo_surface_write_to_png (s, file) == CAIRO_STATUS_SUCCESS;
  cairo_surface_destroy (s);
  return ok;
}

/* What the window server has for this window; a process may read its own windows. */
static gboolean
shot_native (GtkWidget *top, const char *file, CGRect part)
{
  WindowImageFunc f = (WindowImageFunc) dlsym (RTLD_DEFAULT, "CGWindowListCreateImage");
  if (!f)
    return FALSE;
  if (!CGRectIsNull (part)) {
    NSRect r = [native_window (top) frame];
    part = CGRectOffset (part, NSMinX (r), NSMaxY ([[NSScreen screens][0] frame]) - NSMaxY (r));
  }
  CGImageRef img = f (part, 1 << 3 /* including window */,
                      (uint32_t) [native_window (top) windowNumber], 0);
  if (!img)
    return FALSE;
  NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:img];
  NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
  CGImageRelease (img);
  return [png writeToFile:[NSString stringWithUTF8String:file] atomically:YES];
}

typedef CGImageRef (*ArrayImageFunc) (CGRect, CFArrayRef, uint32_t);

/* Writes what the window server shows of our windows to DIR/film.txt while
 * something moves, and with a rectangle also pictures of that. The lines have
 * the time in ms, number, position, size and opacity. */
static void
film (const char *dir, double ms, CGRect rect)
{
  NSString *path = [[NSString alloc] initWithUTF8String:dir];
  dispatch_async (dispatch_get_global_queue (QOS_CLASS_USER_INTERACTIVE, 0), ^{
    @autoreleasepool {
      ArrayImageFunc f = (ArrayImageFunc) dlsym (RTLD_DEFAULT, "CGWindowListCreateImageFromArray");
      NSMutableString *log = [NSMutableString string];
      NSMutableArray *images = [NSMutableArray array];
      gint64 start = g_get_monotonic_time ();
      for (;;) {
        double now = (g_get_monotonic_time () - start) / 1000.;
        if (now > ms)
          break;
        @autoreleasepool {
          NSArray *list = [(id) CGWindowListCopyWindowInfo (kCGWindowListOptionOnScreenOnly, kCGNullWindowID) autorelease];
          CFMutableArrayRef ids = CFArrayCreateMutable (NULL, 0, NULL);
          for (NSDictionary *info in list) {
            if ([info[(id) kCGWindowOwnerPID] intValue] != getpid ())
              continue;
            CGRect r;
            CGRectMakeWithDictionaryRepresentation ((CFDictionaryRef) info[(id) kCGWindowBounds], &r);
            [log appendFormat:@"%.1f %@ %g %g %g %g %.3f\n", now, info[(id) kCGWindowNumber],
                              r.origin.x, r.origin.y, r.size.width, r.size.height,
                              [info[(id) kCGWindowAlpha] doubleValue]];
            CFArrayAppendValue (ids, (void *) (uintptr_t) [info[(id) kCGWindowNumber] unsignedIntValue]);
          }
          if (f && !CGRectIsNull (rect)) {
            CGImageRef img = f (rect, ids, 1 << 4 /* 1x */);
            if (img)
              [images addObject:@[@(now), (id) img]];
            CGImageRelease (img);
          }
          CFRelease (ids);
        }
        g_usleep (4000);
      }
      for (NSArray *i in images) {
        NSBitmapImageRep *rep = [[[NSBitmapImageRep alloc] initWithCGImage:(CGImageRef) i[1]] autorelease];
        [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
          writeToFile:[NSString stringWithFormat:@"%@/film-%05.0f.png", path, [i[0] doubleValue]] atomically:YES];
      }
      [log writeToFile:[path stringByAppendingPathComponent:@"film.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL];
      [path release];
    }
  });
}

/* ---- background mode ----
 *
 * Keeps the windows behind all others and never activates the app, so that the
 * tests don't disturb whoever is using the computer. The program itself is made
 * to believe that its window has the keyboard focus. Disabled with GT_TEST_FOREGROUND=1.
 */

static NSWindow *fake_key;
static void (*orig_order) (id, SEL, NSWindowOrderingMode, NSInteger);

static void
set_fake_key (NSWindow *win)
{
  if (fake_key == win)
    return;
  NSWindow *old = fake_key;
  fake_key = win;
  if (old) {
    [old resignKeyWindow];
    [old release];
  }
  if (win) {
    [win retain];
    [win becomeKeyWindow];
  }
}

static void
bg_order (NSWindow *self, SEL cmd, NSWindowOrderingMode mode, NSInteger relative)
{
  if (mode == NSWindowOut) {
    orig_order (self, cmd, mode, relative);
    if (fake_key == self) {
      set_fake_key (nil);
      for (NSWindow *w in [NSApp windows])
        if (w != self && [w isVisible] && [w canBecomeKeyWindow]) {
          set_fake_key (w);
          break;
        }
    }
  } else {
    /* Above our own windows, but below those of everyone else */
    for (NSWindow *w in [NSApp orderedWindows])
      if (w != self && [w isVisible]) {
        orig_order (self, cmd, NSWindowAbove, [w windowNumber]);
        return;
      }
    orig_order (self, cmd, NSWindowBelow, 0);
  }
}

static void bg_order_front (NSWindow *self, SEL cmd, id sender) { [self orderWindow:NSWindowBelow relativeTo:0]; }
static void bg_order_regardless (NSWindow *self, SEL cmd) { [self orderWindow:NSWindowBelow relativeTo:0]; }
/* After it activated the app for a certain window, macOS waits for a click */
static BOOL needs_click;
static void bg_make_key (NSWindow *self, SEL cmd) { if (!needs_click && [self canBecomeKeyWindow]) set_fake_key (self); }
/* What a click calls */
static BOOL
bg_change_key (NSWindow *self, SEL cmd, BOOL limited)
{
  needs_click = NO;
  bg_make_key (self, cmd);
  return self == fake_key;
}
static void
bg_make_key_front (NSWindow *self, SEL cmd, id sender)
{
  [self orderWindow:NSWindowBelow relativeTo:0];
  [self makeKeyWindow];
}
static BOOL bg_is_key (NSWindow *self, SEL cmd) { return self == fake_key; }
static id bg_key_window (id self, SEL cmd) { return fake_key; }
static BOOL bg_yes (id self, SEL cmd) { return YES; }
static void bg_nothing (id self, SEL cmd, BOOL arg) { }

/* Links and the clipboard belong to the user, too */

static NSMutableArray *opened;
static NSPasteboard *pasteboard;

static BOOL
bg_open_url (id self, SEL cmd, NSURL *url)
{
  [opened addObject:[@"open " stringByAppendingString:[url absoluteString]]];
  return YES;
}

static void
bg_reveal (id self, SEL cmd, NSArray *urls)
{
  for (NSURL *url in urls)
    [opened addObject:[@"reveal " stringByAppendingString:[url absoluteString]]];
}

static id bg_pasteboard (id self, SEL cmd) { return pasteboard; }

static id (*orig_pasteboard_with_name) (id, SEL, NSString *);

static id
bg_pasteboard_with_name (id self, SEL cmd, NSString *name)
{
  if (pasteboard && [name isEqualToString:NSPasteboardNameGeneral])
    return pasteboard;
  return orig_pasteboard_with_name (self, cmd, name);
}

/* Events from mouseEventWithType: don't have one */
static NSInteger (*orig_button_number) (id, SEL);

static NSInteger
bg_button_number (NSEvent *self, SEL cmd)
{
  switch ([self type]) {
  case NSEventTypeOtherMouseDown:
  case NSEventTypeOtherMouseUp:
  case NSEventTypeOtherMouseDragged:
    return MAX (orig_button_number (self, cmd), 2);
  case NSEventTypeRightMouseDown:
  case NSEventTypeRightMouseUp:
  case NSEventTypeRightMouseDragged:
    return 1;
  default:
    return orig_button_number (self, cmd);
  }
}

/* Scroll events can only be made without a window */
static NSEvent *scroll_event;
static NSWindow *scroll_window;
static NSPoint scroll_point;
static NSWindow *(*orig_event_window) (id, SEL);
static NSPoint (*orig_event_location) (id, SEL);

static NSWindow *
bg_event_window (NSEvent *self, SEL cmd)
{
  return [self type] == NSEventTypeScrollWheel ? scroll_window : orig_event_window (self, cmd);
}

static NSPoint
bg_event_location (NSEvent *self, SEL cmd)
{
  return [self type] == NSEventTypeScrollWheel ? scroll_point : orig_event_location (self, cmd);
}

/* The pointer that the "mouse" command moves */
static NSPoint mouse_location;
static NSUInteger mouse_buttons;
static NSPoint bg_mouse_location (id self, SEL cmd) { return mouse_location; }
static NSUInteger bg_pressed_buttons (id self, SEL cmd) { return mouse_buttons; }

/* Only our windows, since they are behind others */
static NSInteger
bg_window_number_at_point (id self, SEL cmd, NSPoint point, NSInteger below)
{
  BOOL found = below == 0;
  for (NSNumber *n in [NSWindow windowNumbersWithOptions:0]) {
    NSWindow *w = [NSApp windowWithWindowNumber:[n integerValue]];
    if (found && w && ![w ignoresMouseEvents] && NSPointInRect (point, [w frame]))
      return [n integerValue];
    found |= [n integerValue] == below;
  }
  return 0;
}

static NSMenuItem *
find_menu_item (NSMenu *menu, char **path)
{
  if ([menu delegate] && [[menu delegate] respondsToSelector:@selector (menuNeedsUpdate:)])
    [[menu delegate] menuNeedsUpdate:menu];
  [menu update];
  for (NSMenuItem *i in [menu itemArray])
    if (!strcmp ([[i title] UTF8String], path[0])) {
      if (!path[1])
        return i;
      if ([i submenu])
        return find_menu_item ([i submenu], path + 1);
    }
  return nil;
}

static void
replace (Class cls, SEL sel, IMP imp)
{
  Method m = class_getInstanceMethod (cls, sel);
  if (m)
    method_setImplementation (m, imp);
}

static void
start_background_mode (void)
{
  Class win = [NSWindow class], app = [NSApplication class], meta_window = object_getClass (win);
  orig_order = (void *) method_getImplementation (class_getInstanceMethod (win, @selector (orderWindow:relativeTo:)));
  replace (win, @selector (orderWindow:relativeTo:), (IMP) bg_order);
  replace (win, @selector (orderFront:), (IMP) bg_order_front);
  replace (win, @selector (orderFrontRegardless), (IMP) bg_order_regardless);
  replace (win, @selector (makeKeyWindow), (IMP) bg_make_key);
  replace (win, @selector (makeKeyAndOrderFront:), (IMP) bg_make_key_front);
  replace (win, NSSelectorFromString (@"_changeKeyAndMainLimitedOK:"), (IMP) bg_change_key);
  replace (win, @selector (isKeyWindow), (IMP) bg_is_key);
  replace (win, @selector (isMainWindow), (IMP) bg_is_key);
  replace (app, @selector (keyWindow), (IMP) bg_key_window);
  replace (app, @selector (mainWindow), (IMP) bg_key_window);
  replace (app, @selector (isActive), (IMP) bg_yes);
  replace (app, @selector (activateIgnoringOtherApps:), (IMP) bg_nothing);
  opened = [[NSMutableArray alloc] init];
  replace ([NSWorkspace class], @selector (openURL:), (IMP) bg_open_url);
  replace ([NSWorkspace class], @selector (activateFileViewerSelectingURLs:), (IMP) bg_reveal);
  pasteboard = [[NSPasteboard pasteboardWithName:@"io.github.tato-b.GnomeTerminal.test"] retain];
  Class meta = object_getClass ([NSPasteboard class]);
  replace (meta, @selector (generalPasteboard), (IMP) bg_pasteboard);
  orig_pasteboard_with_name = (void *) method_getImplementation (class_getInstanceMethod (meta, @selector (pasteboardWithName:)));
  replace (meta, @selector (pasteboardWithName:), (IMP) bg_pasteboard_with_name);
  orig_button_number = (void *) method_getImplementation (class_getInstanceMethod ([NSEvent class], @selector (buttonNumber)));
  replace (object_getClass ([NSEvent class]), @selector (mouseLocation), (IMP) bg_mouse_location);
  replace (meta_window, @selector (windowNumberAtPoint:belowWindowWithWindowNumber:), (IMP) bg_window_number_at_point);
  replace (object_getClass ([NSEvent class]), @selector (pressedMouseButtons), (IMP) bg_pressed_buttons);
  replace ([NSEvent class], @selector (buttonNumber), (IMP) bg_button_number);
  orig_event_window = (void *) method_getImplementation (class_getInstanceMethod ([NSEvent class], @selector (window)));
  replace ([NSEvent class], @selector (window), (IMP) bg_event_window);
  orig_event_location = (void *) method_getImplementation (class_getInstanceMethod ([NSEvent class], @selector (locationInWindow)));
  replace ([NSEvent class], @selector (locationInWindow), (IMP) bg_event_location);
  dispatch_async (dispatch_get_main_queue (), ^{
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
  });
}

/* ---- input ---- */

static NSEventModifierFlags
parse_mods (const char *str)
{
  NSEventModifierFlags f = 0;
  g_auto(GStrv) v = g_strsplit (str, "+", -1);
  for (int i = 0; v[i]; i++) {
    if (!strcmp (v[i], "ctrl")) f |= NSEventModifierFlagControl | 0x1;
    else if (!strcmp (v[i], "shift")) f |= NSEventModifierFlagShift | 0x2;
    else if (!strcmp (v[i], "cmd")) f |= NSEventModifierFlagCommand | 0x8;
    else if (!strcmp (v[i], "alt")) f |= NSEventModifierFlagOption | 0x20;
    else if (!strcmp (v[i], "ralt")) f |= NSEventModifierFlagOption | 0x40;
    else if (!strcmp (v[i], "fn")) f |= NSEventModifierFlagFunction;
  }
  return f;
}

/* The tests have their own keyboard layout, see layout.m. That isn't the one that
 * the system uses for text, so this does it in its place. Without input methods. */
static gboolean (*set_layout) (const char *name);
static UInt32 dead_key_state;

static NSString *
translate_key (int keycode, NSEventModifierFlags flags, UInt32 *state)
{
  static TISInputSourceRef source;
  UniChar chars[8];
  UniCharCount n = 0;
  UInt32 mods = 0;

  if (source)
    CFRelease (source);
  source = TISCopyCurrentKeyboardLayoutInputSource ();
  CFDataRef data = TISGetInputSourceProperty (source, kTISPropertyUnicodeKeyLayoutData);
  if (flags & NSEventModifierFlagShift) mods |= shiftKey;
  if (flags & NSEventModifierFlagOption) mods |= optionKey;
  if (flags & NSEventModifierFlagControl) mods |= controlKey;
  if (flags & NSEventModifierFlagCommand) mods |= cmdKey;
  if (flags & NSEventModifierFlagCapsLock) mods |= alphaLock;
  UCKeyTranslate ((const UCKeyboardLayout *) CFDataGetBytePtr (data), keycode, kUCKeyActionDown, mods >> 8,
                  LMGetKbdType (), 0, state, G_N_ELEMENTS (chars), &n, chars);
  return [NSString stringWithCharacters:chars length:n];
}

static void
interpret_key_events (NSView <NSTextInputClient> *view, SEL sel, NSArray *events)
{
  for (NSEvent *e in events) {
    NSRange none = NSMakeRange (NSNotFound, 0);
    NSString *chars = translate_key ([e keyCode], [e modifierFlags], &dead_key_state);
    if (dead_key_state) {
      /* The accent, until the next key */
      UInt32 state = dead_key_state;
      [view setMarkedText:translate_key (kVK_Space, 0, &state) selectedRange:NSMakeRange (1, 0) replacementRange:none];
    } else if (![chars length] || [chars characterAtIndex:0] < 0x20 || [chars characterAtIndex:0] == 0x7f)
      [view doCommandBySelector:@selector (noop:)];
    else
      [view insertText:chars replacementRange:none];
  }
}

static NSEvent *
key_event (NSWindow *win, int keycode, NSEventModifierFlags flags, gboolean down)
{
  UInt32 state = 0, plain_state = 0;
  NSString *chars, *plain;
  CGEventRef cg = CGEventCreateKeyboardEvent (NULL, (CGKeyCode) keycode, down);
  CGEventSetFlags (cg, (CGEventFlags) flags);
  NSEvent *e = [NSEvent eventWithCGEvent:cg];
  chars = [e characters];
  plain = [e charactersIgnoringModifiers];
  /* The layout doesn't matter for the others, like the arrow keys */
  if (set_layout && keycode < 51) {
    chars = translate_key (keycode, flags, &state);
    plain = translate_key (keycode, flags & NSEventModifierFlagShift, &plain_state);
  }
  /* AppKit can't take posted events without characters */
  if (![chars length] || [chars characterAtIndex:0] == 0)
    chars = @" ";
  if (![plain length] || [plain characterAtIndex:0] == 0)
    plain = @" ";
  NSEvent *k = [NSEvent keyEventWithType:down ? NSEventTypeKeyDown : NSEventTypeKeyUp
                                location:NSZeroPoint
                           modifierFlags:flags
                               timestamp:[[NSProcessInfo processInfo] systemUptime]
                            windowNumber:[win windowNumber]
                                 context:nil
                              characters:chars
             charactersIgnoringModifiers:plain
                               isARepeat:NO
                                 keyCode:keycode];
  CFRelease (cg);
  return k;
}

static void
post_key (NSWindow *win, int keycode, NSEventModifierFlags flags)
{
  for (int down = 1; down >= 0; down--)
    [NSApp postEvent:key_event (win, keycode, flags, down) atStart:NO];
}
static const char us_plain[] = "asdfhgzxcv\0bqweryt123465=97-80]ou[ip\rlj'k;\\,/nm.\t `";
static const char us_shift[] = "ASDFHGZXCV\0BQWERYT!@#$^%+(&_*)}OU{IP\rLJ\"K:|<?NM>\t ~";

static void
type_text (NSWindow *win, const char *text)
{
  for (; *text; text++)
    for (int k = 0; k < (int) sizeof us_plain - 1; k++) {
      if (k == 10)
        continue;
      if (us_plain[k] == *text) { post_key (win, k, 0); break; }
      if (us_shift[k] == *text) { post_key (win, k, NSEventModifierFlagShift | 0x2); break; }
    }
}

static gboolean
post_mouse (GtkWidget *top, const char *what, int button, double x, double y,
            NSEventModifierFlags flags, int clicks)
{
  NSWindow *win = native_window (top);
  NSEventType type;
  static const NSEventType down[] = { NSEventTypeLeftMouseDown, NSEventTypeOtherMouseDown, NSEventTypeRightMouseDown };
  static const NSEventType up[] = { NSEventTypeLeftMouseUp, NSEventTypeOtherMouseUp, NSEventTypeRightMouseUp };
  static const NSEventType drag[] = { NSEventTypeLeftMouseDragged, NSEventTypeOtherMouseDragged, NSEventTypeRightMouseDragged };

  if (button < 1 || button > 3)
    return FALSE;
  if (!strcmp (what, "down")) type = down[button - 1];
  else if (!strcmp (what, "up")) type = up[button - 1];
  else if (!strcmp (what, "drag")) type = drag[button - 1];
  else if (!strcmp (what, "move")) type = NSEventTypeMouseMoved;
  else return FALSE;

  NSPoint p = NSMakePoint (x, [[win contentView] frame].size.height - y);
  NSEvent *e = [NSEvent mouseEventWithType:type
                                  location:p
                             modifierFlags:flags
                                 timestamp:[[NSProcessInfo processInfo] systemUptime]
                              windowNumber:[win windowNumber]
                                   context:nil
                               eventNumber:0
                                clickCount:clicks
                                  pressure:1.0];
  mouse_location = [win convertPointToScreen:p];

  /* The window server sends these for the real pointer */
  static NSInteger last_window;
  if (last_window != [win windowNumber]) {
    NSWindow *last = last_window ? [NSApp windowWithWindowNumber:last_window] : nil;
    for (int enter = last ? 0 : 1; enter < 2; enter++) {
      NSWindow *w = enter ? win : last;
      NSInteger (*tracking_rect) (id, SEL) = (void *) objc_msgSend;
      [NSApp postEvent:[NSEvent enterExitEventWithType:enter ? NSEventTypeMouseEntered : NSEventTypeMouseExited
                                              location:[w convertPointFromScreen:mouse_location]
                                         modifierFlags:0
                                             timestamp:[[NSProcessInfo processInfo] systemUptime]
                                          windowNumber:[w windowNumber]
                                               context:nil
                                           eventNumber:0
                                        trackingNumber:tracking_rect ([w contentView], @selector (trackingRect))
                                              userData:nil]
               atStart:NO];
    }
    last_window = [win windowNumber];
  }

  static const NSUInteger bit[] = { 1, 4, 2 };
  if (!strcmp (what, "down"))
    mouse_buttons |= bit[button - 1];
  else if (!strcmp (what, "up"))
    mouse_buttons &= ~bit[button - 1];
  [NSApp postEvent:e atStart:NO];
  return TRUE;
}

/* What AppKit passes to the window when something is dragged over it */
@interface GtTestDragInfo : NSObject
@property (retain) NSPasteboard *draggingPasteboard;
@property (assign) NSPoint draggingLocation;
@end

@implementation GtTestDragInfo
- (NSDragOperation)draggingSourceOperationMask { return NSDragOperationCopy | NSDragOperationGeneric; }
- (id)draggingSource { return nil; }
- (NSInteger)draggingSequenceNumber { return 1; }
@end

static void
drop (GtkWidget *top, double x, double y, const char *type, char **values, gboolean leave)
{
  NSWindow *win = native_window (top);
  GtTestDragInfo *info = [[GtTestDragInfo alloc] init];
  NSMutableArray *objects = [NSMutableArray array];
  for (; *values; values++) {
    NSString *str = [NSString stringWithUTF8String:*values];
    [objects addObject:!strcmp (type, "file") ? [NSURL fileURLWithPath:str] : !strcmp (type, "url") ? [NSURL URLWithString:str] : (id) str];
  }
  info.draggingPasteboard = [NSPasteboard pasteboardWithName:NSPasteboardNameDrag];
  [info.draggingPasteboard clearContents];
  [info.draggingPasteboard writeObjects:objects];
  info.draggingLocation = NSMakePoint (x, [[win contentView] frame].size.height - y);
  mouse_location = [win convertPointToScreen:info.draggingLocation];
  [(id) win draggingEntered:(id) info];
  [(id) win draggingUpdated:(id) info];
  dispatch_after (dispatch_time (DISPATCH_TIME_NOW, (leave ? 1000 : 300) * NSEC_PER_MSEC), dispatch_get_main_queue (), ^{
    if (leave) {
      [(id) win draggingExited:(id) info];
      return;
    }
    [(id) win draggingUpdated:(id) info];
    [(id) win performDragOperation:(id) info];
  });
}

static gboolean
focus_type (GtkWidget *w, const char *type)
{
  if (!strcmp (G_OBJECT_TYPE_NAME (w), type)) {
    gtk_widget_grab_focus (w);
    return TRUE;
  }
  gboolean found = FALSE;
  GList *c = children_of (w);
  for (GList *t = c; t && !found; t = t->next)
    found = focus_type (t->data, type);
  g_list_free (c);
  return found;
}

/* ---- animations of tabs ---- */

static GString *trace;

static void
prepend_label (GtkWidget *w, GList **list)
{
  if (GTK_IS_LABEL (w))
    *list = g_list_prepend (*list, w);
}

static void
trace_tab (GtkWidget *w, gpointer data)
{
  if (!strcmp (G_OBJECT_TYPE_NAME (w), "TerminalTab")) {
    int x = 0, y = 0;
    if (!gtk_widget_get_mapped (w))
      return;
    gtk_widget_translate_coordinates (w, data, 0, 0, &x, &y);
    g_string_append_printf (trace, "\t%d %d ", x, gtk_widget_get_allocated_width (w));
    GList *children = NULL;
    gtk_container_forall (GTK_CONTAINER (w), (GtkCallback) prepend_label, &children);
    if (children)
      g_string_append (trace, gtk_label_get_text (children->data));
    g_list_free (children);
  } else if (GTK_IS_CONTAINER (w))
    gtk_container_forall (GTK_CONTAINER (w), trace_tab, data);
}

/* Writes the positions of the tabs in each frame, with its time in ms */
static void
trace_frame_cb (GdkFrameClock *clock, GtkWidget *top)
{
  gint64 now = gdk_frame_clock_get_frame_time (clock);
  if (!trace)
    return;
  g_string_append_printf (trace, "%.2f", now / 1000.);
  trace_tab (top, top);
  g_string_append_c (trace, '\n');
}

static void
start_trace (GtkWidget *top, const char *file, int ms)
{
  GdkFrameClock *clock = gtk_widget_get_frame_clock (top);
  trace = g_string_new (NULL);
  gulong id = g_signal_connect_object (clock, "after-paint", G_CALLBACK (trace_frame_cb), top, 0);
  char *path = g_strdup (file);
  g_object_ref (clock);
  dispatch_after (dispatch_time (DISPATCH_TIME_NOW, ms * NSEC_PER_MSEC), dispatch_get_main_queue (), ^{
    if (g_signal_handler_is_connected (clock, id))
      g_signal_handler_disconnect (clock, id);
    g_object_unref (clock);
    g_file_set_contents (path, trace->str, -1, NULL);
    g_string_free (trace, TRUE);
    trace = NULL;
    g_free (path);
  });
}

/* ---- commands ---- */

static char *
run_command (const char *line)
{
  int argc = 0;
  g_auto(GStrv) argv = NULL;
  g_autoptr(GError) err = NULL;
  if (!g_shell_parse_argv (line, &argc, &argv, &err))
    return g_strdup_printf ("ERR %s\n", err->message);

  const char *c = argv[0];
  GtkWidget *top = argc > 1 && g_ascii_isdigit (argv[1][0]) ? toplevel_nr (atoi (argv[1])) : NULL;
  GString *out = g_string_new (NULL);

#define NEED_TOP if (!top) { g_string_free (out, TRUE); return g_strdup ("ERR no such window\n"); }

  if (!strcmp (c, "windows")) {
    GList *l = shown_toplevels ();
    int i = 0;
    for (GList *t = l; t; t = t->next, i++) {
      NSWindow *w = native_window (t->data);
      NSRect f = [w frame];
      g_string_append_printf (out, "%d %s title=\"%s\" frame=%g,%g %gx%g style=%lx active=%d gtkfocus=%d fullscreen=%d zoomed=%d nr=%ld mini=%d\n",
                              i, G_OBJECT_TYPE_NAME (t->data),
                              GTK_IS_WINDOW (t->data) ? gtk_window_get_title (t->data) ?: "" : "",
                              f.origin.x, f.origin.y, f.size.width, f.size.height,
                              (unsigned long) [w styleMask], (int) [w isKeyWindow],
                              gtk_window_has_toplevel_focus (t->data),
                              ([w styleMask] & NSWindowStyleMaskFullScreen) != 0,
                              gtk_window_is_maximized (t->data), (long) [w windowNumber],
                              (int) [w isMiniaturized]);
    }
    g_list_free (l);
  } else if (!strcmp (c, "dump")) {
    NEED_TOP;
    dump_widget (top, top, 0, out);
  } else if (!strcmp (c, "focus")) {
    NEED_TOP;
    GtkWidget *f = gtk_window_get_focus (GTK_WINDOW (top));
    g_string_append_printf (out, "%s app_active=%d first_responder=%s\n", f ? G_OBJECT_TYPE_NAME (f) : "none",
                            (int) [NSApp isActive], object_getClassName ([native_window (top) firstResponder]));
  } else if (!strcmp (c, "menubar")) {
    dump_menu ([NSApp mainMenu], 0, out);
  } else if (!strcmp (c, "menu") && argc > 1) {
    NSMenuItem *i = find_menu_item ([NSApp mainMenu], argv + 1);
    if (i && [i isEnabled]) {
      [[i menu] performActionForItemAtIndex:[[i menu] indexOfItem:i]];
      g_string_append (out, "OK\n");
    } else
      g_string_append (out, i ? "ERR disabled\n" : "ERR no such item\n");
  } else if (!strcmp (c, "clip") && argc == 1) {
    NSString *str = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
    g_string_append_printf (out, "%s", str ? [str UTF8String] : "");
  } else if (!strcmp (c, "clip") && argc == 2) {
    /* types, or a string of a type */
    NSString *str = !strcmp (argv[1], "types")
      ? [[[NSPasteboard generalPasteboard] types] componentsJoinedByString:@" "]
      : [[NSPasteboard generalPasteboard] stringForType:[NSString stringWithUTF8String:argv[1]]];
    g_string_append_printf (out, "%s", str ? [str UTF8String] : "");
  } else if (!strcmp (c, "clipset") && argc == 2 && pasteboard) {
    g_autofree char *str = g_strcompress (argv[1]);
    [pasteboard clearContents];
    [pasteboard setString:[NSString stringWithUTF8String:str] forType:NSPasteboardTypeString];
    g_string_append (out, "OK\n");
  } else if (!strcmp (c, "opened")) {
    g_string_append_printf (out, "%s\n", [[opened componentsJoinedByString:@"\n"] UTF8String]);
    [opened removeAllObjects];
  } else if (!strcmp (c, "reopen")) {
    /* Like AppKit, which doesn't count minimized windows */
    BOOL visible = NO;
    for (GList *t = shown_toplevels (); t; t = t->next)
      visible |= ![native_window (t->data) isMiniaturized];
    [[NSApp delegate] applicationShouldHandleReopen:NSApp hasVisibleWindows:visible];
    g_string_append (out, "OK\n");
  } else if (!strcmp (c, "openfile") && argc == 2) {
    [[NSApp delegate] application:NSApp openURLs:@[[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]]]];
    g_string_append (out, "OK\n");
  } else if (!strcmp (c, "spotlight") && argc == 2) {
    /* Our own items in the index */
    CSSearchQueryContext *context = [[[CSSearchQueryContext alloc] init] autorelease];
    context.fetchAttributes = @[@"title", @"contentDescription"];
    CSSearchQuery *query = [[[CSSearchQuery alloc] initWithQueryString:@(argv[1]) queryContext:context] autorelease];
    NSMutableString *found = [NSMutableString string];
    dispatch_semaphore_t done = dispatch_semaphore_create (0);
    query.foundItemsHandler = ^(NSArray<CSSearchableItem *> *items) {
      for (CSSearchableItem *item in items)
        [found appendFormat:@"%@\t%@\t%@\t%@\n", item.domainIdentifier, item.uniqueIdentifier,
                            item.attributeSet.title, item.attributeSet.contentDescription];
    };
    query.completionHandler = ^(NSError *error) {
      if (error) [found appendFormat:@"ERR %@\n", error];
      dispatch_semaphore_signal (done);
    };
    [query start];
    if (dispatch_semaphore_wait (done, dispatch_time (DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)))
      g_string_append (out, "ERR timeout\n");
    g_string_append (out, [found UTF8String]);
  } else if (!strcmp (c, "choose") && argc == 2) {
    /* What Spotlight does when an item is chosen */
    NSUserActivity *activity = [[[NSUserActivity alloc] initWithActivityType:CSSearchableItemActionType] autorelease];
    activity.userInfo = @{CSSearchableItemActivityIdentifier: @(argv[1])};
    BOOL ok = [[NSApp delegate] application:NSApp continueUserActivity:activity restorationHandler:^(NSArray *a) {}];
    g_string_append (out, ok ? "OK\n" : "ERR\n");
  } else if (!strcmp (c, "dockmenu")) {
    dump_menu ([[NSApp delegate] applicationDockMenu:NSApp], 0, out);
  } else if (!strcmp (c, "service") && argc == 3) {
    /* message, and path of a folder */
    NSPasteboard *pb = [NSPasteboard pasteboardWithUniqueName];
    [pb writeObjects:@[[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[2]]]]];
    SEL sel = NSSelectorFromString ([NSString stringWithFormat:@"%s:userData:error:", argv[1]]);
    NSString *error = nil;
    id provider = [NSApp servicesProvider];
    if ([provider respondsToSelector:sel]) {
      ((void (*) (id, SEL, NSPasteboard *, NSString *, NSString **)) objc_msgSend) (provider, sel, pb, @"", &error);
      g_string_append_printf (out, "%s\n", error ? [error UTF8String] : "OK");
    } else
      g_string_append (out, "ERR no such service\n");
  } else if ((!strcmp (c, "drop") || !strcmp (c, "dragover")) && argc > 5) {
    NEED_TOP;
    drop (top, atoi (argv[2]), atoi (argv[3]), argv[4], argv + 5, !strcmp (c, "dragover"));
    g_string_append (out, "OK\n");
  } else if (!strcmp (c, "wheel") && argc == 5) {
    /* wheel WINDOW X Y LINES */
    NEED_TOP;
    CGEventRef cg = CGEventCreateScrollWheelEvent (NULL, kCGScrollEventUnitLine, 1, atoi (argv[4]));
    [scroll_event release];
    scroll_event = [[NSEvent eventWithCGEvent:cg] retain];
    CFRelease (cg);
    scroll_window = native_window (top);
    scroll_point = NSMakePoint (atoi (argv[2]), [[scroll_window contentView] bounds].size.height - atoi (argv[3]));
    [NSApp postEvent:scroll_event atStart:NO];
    g_string_append (out, "OK\n");
  } else if (!strcmp (c, "quit")) {
    dispatch_async (dispatch_get_main_queue (), ^{ [NSApp terminate:nil]; });
    g_string_append (out, "OK\n");
  } else if (!strcmp (c, "resize") && argc == 4) {
    NEED_TOP;
    NSWindow *w = native_window (top);
    NSRect f = [w frame];
    f.size = NSMakeSize (atoi (argv[2]), atoi (argv[3]));
    [w setFrame:f display:YES];
    g_string_append (out, "OK\n");
  } else if (!strcmp (c, "shot") && argc == 3) {
    NEED_TOP;
    g_string_append (out, shot_cairo (top, argv[2]) ? "OK\n" : "ERR\n");
  } else if (!strcmp (c, "icon") && argc == 4) {
    /* The icon that macOS gives other apps: of this process, or of an app's path.
     * Or the picture in a PNG, to compare with */
    int size = atoi (argv[2]);
    NSImage *image = !strcmp (argv[1], "running")
      ? [[NSRunningApplication runningApplicationWithProcessIdentifier:getpid ()] icon]
      : g_str_has_suffix (argv[1], ".png") ? [[[NSImage alloc] initWithContentsOfFile:@(argv[1])] autorelease]
      : [[NSWorkspace sharedWorkspace] iconForFile:@(argv[1])];
    NSBitmapImageRep *rep = [[[NSBitmapImageRep alloc]
      initWithBitmapDataPlanes:NULL pixelsWide:size pixelsHigh:size bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES
      isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0] autorelease];
    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:[NSGraphicsContext graphicsContextWithBitmapImageRep:rep]];
    [image drawInRect:NSMakeRect (0, 0, size, size)];
    [NSGraphicsContext restoreGraphicsState];
    g_string_append (out, [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
                            writeToFile:@(argv[3]) atomically:YES] ? "OK\n" : "ERR\n");
  } else if (!strcmp (c, "winshot") && (argc == 3 || argc == 7)) {
    /* With its shadow, or only a part of it */
    NEED_TOP;
    CGRect part = argc == 3 ? CGRectNull : CGRectMake (atof (argv[3]), atof (argv[4]), atof (argv[5]), atof (argv[6]));
    g_string_append (out, shot_native (top, argv[2], part) ? "OK\n" : "ERR\n");
  } else if (!strcmp (c, "film") && (argc == 3 || argc == 7)) {
    film (argv[1], g_ascii_strtod (argv[2], NULL),
          argc == 3 ? CGRectNull : CGRectMake (atoi (argv[3]), atoi (argv[4]), atoi (argv[5]), atoi (argv[6])));
    g_string_append (out, "OK\n");
  } else if (!strcmp (c, "focustabs")) {
    NEED_TOP;
    g_string_append (out, focus_type (top, "TerminalTabBox") ? "OK\n" : "ERR\n");
  } else if (!strcmp (c, "animations") && argc == 2) {
    /* What Reduce Motion changes */
    g_object_set (gtk_settings_get_default (), "gtk-enable-animations", atoi (argv[1]), NULL);
    g_string_append (out, "OK\n");
  } else if (!strcmp (c, "direction") && argc == 2) {
    gtk_widget_set_default_direction (!strcmp (argv[1], "rtl") ? GTK_TEXT_DIR_RTL : GTK_TEXT_DIR_LTR);
    g_string_append (out, "OK\n");
  } else if (!strcmp (c, "trace") && argc == 4) {
    NEED_TOP;
    start_trace (top, argv[2], atoi (argv[3]));
    g_string_append (out, "OK\n");
  } else if (!strcmp (c, "frame") && argc == 6) {
    /* From the top left corner of the visible part of the screen, or its size if 0 */
    NEED_TOP;
    NSWindow *w = native_window (top);
    NSRect area = [[w screen] visibleFrame];
    double width = atof (argv[4]), height = atof (argv[5]);
    if (width <= 1) width *= area.size.width;
    if (height <= 1) height *= area.size.height;
    [w setFrame:NSMakeRect (NSMinX (area) + atof (argv[2]), NSMaxY (area) - atof (argv[3]) - height, width, height) display:YES];
    g_string_append (out, "OK\n");
  } else if (!strcmp (c, "screens")) {
    /* Frame, what macOS leaves to windows, what we use of that, and the notch */
    for (NSScreen *s in NSScreen.screens) {
      NSRect rects[] = { s.frame, s.visibleFrame, gdk_quartz_get_workarea (s) };
      for (int i = 0; i < 3; i++)
        g_string_append_printf (out, "%g %g %g %g ", rects[i].origin.x, rects[i].origin.y,
                                rects[i].size.width, rects[i].size.height);
      g_string_append_printf (out, "%g\n", s.safeAreaInsets.top);
    }
  } else if (!strcmp (c, "arrange") && argc == 6) {
    /* In the steps that other apps use, which can only set the size or the position */
    NEED_TOP;
    NSWindow *w = native_window (top);
    NSRect f = NSMakeRect (atof (argv[2]), atof (argv[3]), atof (argv[4]), atof (argv[5]));
    for (int i = 0; i < 3; i++) {
      NSRect now = w.frame;
      if (i == 1)
        [w setFrameOrigin:NSMakePoint (f.origin.x, NSMaxY (f) - now.size.height)];
      else
        [w setFrame:NSMakeRect (now.origin.x, NSMaxY (now) - f.size.height, f.size.width, f.size.height) display:YES];
    }
    g_string_append (out, "OK\n");
  } else if (!strcmp (c, "shadow") && argc == 2) {
    NEED_TOP;
    NSDictionary *params = [native_window (top) valueForKey:@"shadowParameters"];
    for (NSString *key in params)
      g_string_append_printf (out, "%s=%g\n", [[key stringByReplacingOccurrencesOfString:@"com.apple.WindowShadow" withString:@""] UTF8String],
                              [params[key] doubleValue]);
  } else if (!strcmp (c, "setting") && argc == 2) {
    GValue value = G_VALUE_INIT;
    g_object_get_property (G_OBJECT (gtk_settings_get_default ()), argv[1], &value);
    g_autofree char *str = G_VALUE_HOLDS_STRING (&value) ? g_value_dup_string (&value) : g_strdup_value_contents (&value);
    g_string_append_printf (out, "%s\n", str);
  } else if (!strcmp (c, "unminimize")) {
    for (NSWindow *w in [NSApp windows])
      if ([w isMiniaturized])
        [w deminiaturize:nil];
    g_string_append (out, "OK\n");
  } else if (!strcmp (c, "focusstate")) {
    /* What each layer thinks about the focus of a window. They must agree */
    NEED_TOP;
    GtkWidget *f = gtk_window_get_focus (GTK_WINDOW (top));
    g_string_append_printf (out, "key=%d gdk=%d active=%d toplevel=%d widget=%d normal=%d\n",
                            (int) [native_window (top) isKeyWindow],
                            (gdk_window_get_state (gtk_widget_get_window (top)) & GDK_WINDOW_STATE_FOCUSED) != 0,
                            gtk_window_is_active (GTK_WINDOW (top)),
                            gtk_window_has_toplevel_focus (GTK_WINDOW (top)),
                            f && gtk_widget_has_focus (f),
                            !(gtk_widget_get_state_flags (top) & GTK_STATE_FLAG_BACKDROP));
  } else if (!strcmp (c, "switchaway")) {
    /* As when the user switches to another app, and with an argument, back to a
     * certain window */
    set_fake_key (nil);
    needs_click = argc > 1;
    g_string_append (out, "OK\n");
  } else if (!strcmp (c, "makekey")) {
    NEED_TOP;
    needs_click = NO;
    [native_window (top) makeKeyWindow];
    g_string_append (out, "OK\n");
  } else if (!strcmp (c, "key") && argc == 4) {
    NEED_TOP;
    post_key (native_window (top), (int) strtol (argv[3], NULL, 0), parse_mods (argv[2]));
    g_string_append (out, "OK\n");
  } else if (!strcmp (c, "type") && argc == 3) {
    NEED_TOP;
    type_text (native_window (top), argv[2]);
    g_string_append (out, "OK\n");
  } else if (!strcmp (c, "keyof") && argc == 2) {
    /* The key that has this letter, or that one on a U.S. keyboard */
    for (int i = 0; i < 2; i++)
      for (int k = 0; k < 51 && !out->len; k++) {
        UInt32 state = 0;
        if (k != 10 && (i ? us_plain[k] == argv[1][0] :
                        [translate_key (k, 0, &state) isEqualToString:@(argv[1])]))
          g_string_append_printf (out, "%d", k);
      }
  } else if (!strcmp (c, "layout") && argc == 2) {
    g_string_append (out, set_layout && set_layout (argv[1]) ? "OK\n" : "ERR\n");
  } else if (!strcmp (c, "mouse") && argc >= 6) {
    NEED_TOP;
    gboolean ok = post_mouse (top, argv[2], atoi (argv[3]), g_ascii_strtod (argv[4], NULL),
                              g_ascii_strtod (argv[5], NULL), argc > 6 ? parse_mods (argv[6]) : 0,
                              argc > 7 ? atoi (argv[7]) : 1);
    g_string_append (out, ok ? "OK\n" : "ERR\n");
  } else if (!strcmp (c, "makekeypress")) {
    /* How window switchers can make a window key: with a click that is far
     * outside of it, while the pointer is somewhere else */
    NEED_TOP;
    for (int up = 0; up < 2; up++)
      [NSApp postEvent:[NSEvent mouseEventWithType:up ? NSEventTypeLeftMouseUp : NSEventTypeLeftMouseDown
                                          location:NSMakePoint (300000, -300000)
                                     modifierFlags:0
                                         timestamp:[[NSProcessInfo processInfo] systemUptime]
                                      windowNumber:[native_window (top) windowNumber]
                                           context:nil
                                       eventNumber:0
                                        clickCount:1
                                          pressure:1.0]
               atStart:NO];
    g_string_append (out, "OK\n");
  } else if (!strcmp (c, "text")) {
    NEED_TOP;
    GetTextFunc f = (GetTextFunc) dlsym (RTLD_DEFAULT, "vte_terminal_get_text_format");
    GtkWidget *t = terminal_of (top);
    g_autofree char *s = f && t ? f (t, 1) : NULL;
    g_string_append (out, s ? s : "ERR no terminal\n");
  } else if (!strcmp (c, "feed") && argc == 3) {
    NEED_TOP;
    FeedChildFunc f = (FeedChildFunc) dlsym (RTLD_DEFAULT, "vte_terminal_feed_child");
    GtkWidget *t = terminal_of (top);
    if (f && t) {
      g_autofree char *s = g_strcompress (argv[2]);
      f (t, s, -1);
    }
    g_string_append (out, f && t ? "OK\n" : "ERR\n");
  } else if (!strcmp (c, "action") && argc == 3) {
    NEED_TOP;
    g_autofree char *name = NULL;
    g_autoptr(GVariant) target = NULL;
    if (!g_action_parse_detailed_name (argv[2], &name, &target, &err)) {
      g_string_append_printf (out, "ERR %s\n", err->message);
    } else {
      char *dot = strchr (name, '.');
      GActionGroup *g = dot ? (*dot = '\0', gtk_widget_get_action_group (top, name)) : NULL;
      if (!g && !strcmp (name, "app"))
        g = G_ACTION_GROUP (g_application_get_default ());
      if (g && g_action_group_get_action_enabled (g, dot + 1)) {
        g_action_group_activate_action (g, dot + 1, target);
        g_string_append (out, "OK\n");
      } else
        g_string_append (out, "ERR no such action, or disabled\n");
    }
  } else if (!strcmp (c, "get") && argc == 3) {
    NEED_TOP;
    /* property of the active terminal widget */
    GtkWidget *t = terminal_of (top);
    GValue v = G_VALUE_INIT;
    if (t && g_object_class_find_property (G_OBJECT_GET_CLASS (t), argv[2])) {
      g_object_get_property (G_OBJECT (t), argv[2], &v);
      g_autofree char *s = g_strdup_value_contents (&v);
      g_string_append_printf (out, "%s\n", s);
      g_value_unset (&v);
    } else
      g_string_append (out, "ERR\n");
  } else
    g_string_append (out, "ERR unknown command\n");

  return g_string_free (out, FALSE);
}

static gboolean
incoming_cb (GSocketService *s, GSocketConnection *conn, GObject *src, gpointer data)
{
  char buf[65536];
  gsize n = 0;
  GInputStream *in = g_io_stream_get_input_stream (G_IO_STREAM (conn));
  while (n < sizeof buf - 1) {
    gssize r = g_input_stream_read (in, buf + n, sizeof buf - 1 - n, NULL, NULL);
    if (r <= 0)
      break;
    n += r;
    if (memchr (buf, '\n', n))
      break;
  }
  buf[n] = '\0';
  g_strchomp (buf);
  @autoreleasepool {
    g_autofree char *reply = run_command (buf);
    g_output_stream_write_all (g_io_stream_get_output_stream (G_IO_STREAM (conn)),
                               reply, strlen (reply), NULL, NULL, NULL);
  }
  g_io_stream_close (G_IO_STREAM (conn), NULL, NULL);
  return TRUE;
}

static void
exception_handler (NSException *e)
{
  g_autofree char *path = g_build_filename (g_getenv ("GT_TEST_SOCKET_DIR"), "exception.log", NULL);
  g_file_set_contents (path, [[NSString stringWithFormat:@"%@: %@\n%@\n", e.name, e.reason, e.callStackSymbols] UTF8String], -1, NULL);
}

__attribute__ ((visibility ("default"))) void
gtk_module_init (int *argc, char ***argv)
{
  const char *dir = g_getenv ("GT_TEST_SOCKET_DIR");
  if (!dir || service)
    return;
  g_autofree char *base = g_path_get_basename ([[[NSProcessInfo processInfo] arguments][0] UTF8String]);
  g_autofree char *path = g_strdup_printf ("%s/%s.sock", dir, base);
  unlink (path);
  service = g_socket_service_new ();
  g_autoptr(GSocketAddress) addr = g_unix_socket_address_new (path);
  g_autoptr(GError) err = NULL;
  if (!g_socket_listener_add_address (G_SOCKET_LISTENER (service), addr, G_SOCKET_TYPE_STREAM,
                                      G_SOCKET_PROTOCOL_DEFAULT, NULL, NULL, &err)) {
    g_printerr ("gt-test-module: %s\n", err->message);
    return;
  }
  const char *style = g_getenv ("GT_TEST_STYLE"); /* Dark or Light, instead of the one of the system */
  if (style)
    [[NSUserDefaults standardUserDefaults] setVolatileDomain:@{@"AppleInterfaceStyle": [NSString stringWithUTF8String:style]}
                                                     forName:NSArgumentDomain];
  if (g_strcmp0 (g_getenv ("GT_TEST_FOREGROUND"), "1") != 0)
    start_background_mode ();
  if (g_getenv ("GT_TEST_LAYOUT"))
    set_layout = dlsym (RTLD_DEFAULT, "gt_test_set_layout");
  if (set_layout)
    replace (NSClassFromString (@"GdkQuartzView"), @selector (interpretKeyEvents:), (IMP) interpret_key_events);

  NSSetUncaughtExceptionHandler (exception_handler);

  g_signal_connect (service, "incoming", G_CALLBACK (incoming_cb), NULL);
  g_socket_service_start (service);
}
