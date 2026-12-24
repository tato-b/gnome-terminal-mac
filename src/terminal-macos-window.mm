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

/* What the window manager does with windows on Ubuntu 24.04: their shadow, the
 * animations, the window menu and dialogs that are attached to a window.
 *
 * GNOME Shell scales and fades windows. The functions for that are not public
 * on macOS, so they are looked up, and windows just appear without them.
 */

#include "config.h"

#import <AudioToolbox/AudioToolbox.h>
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <IOSurface/IOSurface.h>

#include <algorithm>
#include <cmath>
#include <dlfcn.h>
#include <functional>
#include <objc/message.h>
#include <objc/runtime.h>
#include <vector>

#include <glib/gi18n.h>
#include <gtk/gtk.h>
#include <gdk/gdkquartz.h>
G_BEGIN_DECLS
#include <gdk/quartz/gdkquartz-cocoa-access.h>
G_END_DECLS

#include "terminal-libgsystem.hh"
#include "terminal-macos.hh"

@interface NSView (GdkQuartzView)
- (GdkWindow*)gdkWindow;
@end

@interface NSWindow (Private)
- (BOOL)isInManualResizeOrMove;
- (NSDictionary*)shadowParameters;
@end

/* Window server */

static struct {
  int (*connection)(void);
  CGError (*set_transform)(int, uint32_t, CGAffineTransform);
  CGError (*set_alpha)(int, uint32_t, float);
} server;

static bool
can_animate(void)
{
  if (!server.connection || !server.set_transform || !server.set_alpha)
    return false;

  // This follows "Reduce motion", see the patch for GTK
  gboolean enabled = false;
  g_object_get(gtk_settings_get_default(), "gtk-enable-animations", &enabled, nullptr);
  return enabled;
}

/* In the coordinates of the window server, where y goes down */
static CGRect
server_rect(NSRect rect)
{
  auto const height = NSMaxY(NSScreen.screens.firstObject.frame);
  return CGRectMake(rect.origin.x, height - NSMaxY(rect), rect.size.width, rect.size.height);
}

/* The area for windows. macOS doesn't know about panels of other programs, but
 * people who use one tell Rectangle how much space it needs. This is the same
 * area as in adjustedVisibleFrame() in Rectangle 2.0.5, without what it only
 * does for Stage Manager and for its own "todo" window. */

static NSString* const rectangle_id = @"com.knollsoft.Rectangle";

static NSDictionary*
get_rectangle_settings(void)
{
  static NSDictionary* settings;
  static gint64 last_time;
  auto const now = g_get_monotonic_time();
  if (last_time && now - last_time < G_USEC_PER_SEC / 2)
    return settings;

  [settings release];
  settings = nil;
  last_time = now;

  // For the tests
  if (auto const path = g_getenv("GNOME_TERMINAL_MACOS_RECTANGLE_SETTINGS")) {
    settings = [[NSDictionary alloc] initWithContentsOfFile:@(path)];
    return settings;
  }

  if (![NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:rectangle_id])
    return nil;

  CFPreferencesAppSynchronize(CFStringRef(rectangle_id));
  auto const all = [NSMutableDictionary<NSString*, id> dictionary];
  for (NSString* key in @[@"screenEdgeGapTop", @"screenEdgeGapBottom", @"screenEdgeGapLeft", @"screenEdgeGapRight",
                          @"screenEdgeGapTopNotch", @"screenEdgeGapsOnMainScreenOnly", @"ignoreMenuBar"]) {
    auto const value = [(id)CFPreferencesCopyAppValue(CFStringRef(key), CFStringRef(rectangle_id)) autorelease];
    if (value)
      all[key] = value;
  }
  settings = [all copy];
  return settings;
}

static NSRect
get_workarea(NSScreen* screen)
{
  @autoreleasepool {
    auto area = screen.visibleFrame;
    auto const settings = get_rectangle_settings();
    auto const number = [&](NSString* key, double fallback) {
      id const value = settings[key];
      return [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : fallback;
    };

    auto const notch = screen.safeAreaInsets.top;
    if (number(@"ignoreMenuBar", 0) == 1)
      area.size.height = std::max(NSMaxY(area), NSMaxY(screen.frame) - notch) - NSMinY(area);

    // The first screen is the one with the menu bar, not the one with the focus
    if (number(@"screenEdgeGapsOnMainScreenOnly", 0) != 0 && ![screen isEqual:NSScreen.screens.firstObject])
      return area;

    auto const left = number(@"screenEdgeGapLeft", 0), right = number(@"screenEdgeGapRight", 0);
    auto const bottom = number(@"screenEdgeGapBottom", 0);
    auto top = number(@"screenEdgeGapTop", 0);
    if (auto const gap = number(@"screenEdgeGapTopNotch", -1); notch != 0 && gap >= 0)
      top = gap;

    auto const result = NSMakeRect(NSMinX(area) + left, NSMinY(area) + bottom,
                                   NSWidth(area) - left - right, NSHeight(area) - top - bottom);
    // Nonsense in the settings must not make windows unusable
    return NSWidth(result) >= NSWidth(area) / 4 && NSHeight(result) >= NSHeight(area) / 4 ? result : area;
  }
}

/* Shows the window as if its frame was @rect, without changing the frame */
static void
show_window_at(NSWindow* window,
               CGRect rect,
               double alpha)
{
  auto const frame = server_rect(window.frame);
  auto const width = std::max(rect.size.width, 1.), height = std::max(rect.size.height, 1.);
  auto const id = uint32_t(window.windowNumber);

  // This maps from the screen to the window
  auto const move = CGAffineTransformMakeTranslation(-rect.origin.x, -rect.origin.y);
  auto const scale = CGAffineTransformMakeScale(frame.size.width / width, frame.size.height / height);
  server.set_transform(server.connection(), id, CGAffineTransformConcat(move, scale));
  server.set_alpha(server.connection(), id, alpha);
}

static void
show_window_normally(NSWindow* window)
{
  if (window.windowNumber > 0)
    show_window_at(window, server_rect(window.frame), window.alphaValue);
}

/* Animations */

/* From Clutter */
static double ease_out_quad(double t) { return -t * (t - 2); }
static double ease_out_expo(double t) { return t >= 1 ? 1 : 1 - pow(2, -10 * t); }

struct Animation {
  NSWindow* window;
  double duration; // ms
  double (*ease)(double);
  bool wait_for_contents;
  std::function<void(double)> step;
  std::function<void(void)> done;
  gint64 created;
  gint64 start;
};

static std::vector<Animation> animations;
static guint animation_source;

static bool
has_contents(NSWindow* window)
{
  return window.contentView.layer.contents != nil;
}

static gboolean
animation_cb(void* user_data)
{
  @autoreleasepool {
    auto const now = g_get_monotonic_time();
    std::vector<Animation> finished;

    for (auto it = animations.begin(); it != animations.end();) {
      if (!it->start) {
        // Nothing to see before the first time it has been drawn
        if (it->wait_for_contents && !has_contents(it->window) &&
            now - it->created < 300 * 1000) {
          ++it;
          continue;
        }
        it->start = now;
      }

      auto const progress = std::min((now - it->start) / 1000. / it->duration, 1.);
      it->step(it->ease(progress));
      if (progress >= 1) {
        finished.push_back(*it);
        it = animations.erase(it);
      } else {
        ++it;
      }
    }

    for (auto& animation : finished) {
      animation.done();
      [animation.window release];
    }
    if (!animations.empty())
      return G_SOURCE_CONTINUE;
  }
  animation_source = 0;
  return G_SOURCE_REMOVE;
}

/* Ends the animations of the window right away */
static void
finish_animations(NSWindow* window)
{
  std::vector<Animation> finished;
  for (auto it = animations.begin(); it != animations.end();) {
    if (it->window == window) {
      finished.push_back(*it);
      it = animations.erase(it);
    } else {
      ++it;
    }
  }
  for (auto& animation : finished) {
    animation.done();
    [animation.window release];
  }
}

static bool
is_animated(NSWindow* window)
{
  return std::any_of(animations.begin(), animations.end(),
                     [window](Animation const& a) { return a.window == window; });
}

static void
animate(NSWindow* window,
        double duration,
        double (*ease)(double),
        bool wait_for_contents,
        std::function<void(double)> step,
        std::function<void(void)> done)
{
  step(0);
  animations.push_back({[window retain], duration, ease, wait_for_contents, step, done,
                        g_get_monotonic_time(), 0});
  if (!animation_source)
    animation_source = g_timeout_add_full(GDK_PRIORITY_REDRAW, 1000 / 120,
                                          animation_cb, nullptr, nullptr);
}

static double
mix(double from, double to, double t)
{
  return from + (to - from) * t;
}

static CGRect
mix(CGRect from, CGRect to, double t)
{
  return CGRectMake(mix(from.origin.x, to.origin.x, t),
                    mix(from.origin.y, to.origin.y, t),
                    mix(from.size.width, to.size.width, t),
                    mix(from.size.height, to.size.height, t));
}

/* @pivot is the point that stays where it is, from 0 to 1 */
static CGRect
scale_rect(CGRect rect, double x, double y, double pivot_x, double pivot_y)
{
  return CGRectMake(rect.origin.x + rect.size.width * (1 - x) * pivot_x,
                    rect.origin.y + rect.size.height * (1 - y) * pivot_y,
                    rect.size.width * x, rect.size.height * y);
}

/* A picture of a window that takes its place while it changes or goes away */

@interface TerminalWindowPicture : NSWindow
@property (retain) NSDictionary* parameters;
@end

@implementation TerminalWindowPicture
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
- (BOOL)isAccessibilityElement { return NO; }
- (NSString*)accessibilitySubrole { return NSAccessibilityUnknownSubrole; }
- (NSDictionary*)shadowParameters { return self.parameters; }
- (void)dealloc
{
  [_parameters release];
  [super dealloc];
}
@end

/* The view draws into the same memory again, so this needs a copy */
static CGImageRef
copy_contents(NSWindow* window)
{
  id contents = window.contentView.layer.contents;
  if (!contents || CFGetTypeID(contents) != IOSurfaceGetTypeID())
    return nullptr;

  auto const surface = (IOSurfaceRef)contents;
  IOSurfaceLock(surface, kIOSurfaceLockReadOnly, nullptr);
  auto const stride = IOSurfaceGetBytesPerRow(surface);
  auto const height = IOSurfaceGetHeight(surface);
  auto const data = CFDataCreate(nullptr, (UInt8 const*)IOSurfaceGetBaseAddress(surface), stride * height);
  IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, nullptr);

  auto const provider = CGDataProviderCreateWithCFData(data);
  auto const image = CGImageCreate(IOSurfaceGetWidth(surface), height, 8, 32, stride,
                                   window.colorSpace.CGColorSpace,
                                   CGBitmapInfo(kCGImageAlphaPremultipliedFirst) | kCGBitmapByteOrder32Little,
                                   provider, nullptr, false, kCGRenderingIntentDefault);
  CGDataProviderRelease(provider);
  CFRelease(data);
  return image;
}

static NSWindow*
create_picture(NSWindow* window)
{
  auto const image = copy_contents(window);
  if (!image)
    return nil;

  auto const picture = [[TerminalWindowPicture alloc] initWithContentRect:window.frame
                                                                styleMask:NSWindowStyleMaskBorderless
                                                                  backing:NSBackingStoreBuffered
                                                                    defer:NO];
  picture.releasedWhenClosed = NO;
  picture.opaque = NO;
  picture.backgroundColor = NSColor.clearColor;
  picture.ignoresMouseEvents = YES;
  picture.excludedFromWindowsMenu = YES;
  picture.animationBehavior = NSWindowAnimationBehaviorNone;
  picture.collectionBehavior = NSWindowCollectionBehaviorTransient |
    NSWindowCollectionBehaviorIgnoresCycle | NSWindowCollectionBehaviorFullScreenAuxiliary;
  picture.level = window.level;

  // This window is never active, but keeps the shadow it had
  if ([window respondsToSelector:@selector(shadowParameters)]) {
    auto const parameters = [[window.shadowParameters mutableCopy] autorelease];
    if (window.keyWindow) {
      for (NSString* key in window.shadowParameters) {
        if ([key hasSuffix:@"Active"] && ![key hasSuffix:@"Inactive"])
          parameters[[[key substringToIndex:key.length - 6] stringByAppendingString:@"Inactive"]] =
            parameters[key];
      }
    }
    picture.parameters = parameters;
  }
  picture.hasShadow = window.hasShadow;

  auto const layer = [CALayer layer];
  layer.contents = (id)image;
  layer.contentsScale = window.backingScaleFactor;
  picture.contentView.layer = layer;
  picture.contentView.wantsLayer = YES;
  CGImageRelease(image);
  return picture;
}

/* The first transform would be wrong while the window server doesn't know the
 * position of the window yet */
static void
show_picture(NSWindow* picture,
             NSWindow* window)
{
  if (window)
    [picture orderWindow:NSWindowAbove relativeTo:window.windowNumber];
  else
    [picture orderFront:nil];
  [CATransaction flush];
}

/* Windows */

static GtkWindow*
gtk_window_for(NSWindow* window)
{
  if (![window.contentView respondsToSelector:@selector(gdkWindow)])
    return nullptr;
  auto const gdk_window = [window.contentView gdkWindow];
  if (!gdk_window || gdk_window_is_destroyed(gdk_window))
    return nullptr;
  void* widget = nullptr;
  gdk_window_get_user_data(gdk_window, &widget);
  return widget && GTK_IS_WINDOW(widget) ? GTK_WINDOW(widget) : nullptr;
}

static NSWindow*
ns_window_for(GtkWindow* window)
{
  auto const gdk_window = gtk_widget_get_window(GTK_WIDGET(window));
  return gdk_window ? gdk_quartz_window_get_nswindow(gdk_window) : nil;
}

static bool
is_managed(GtkWindow* window)
{
  if (!window || gtk_window_get_window_type(window) != GTK_WINDOW_TOPLEVEL)
    return false;
  auto const hint = gtk_window_get_type_hint(window);
  return hint == GDK_WINDOW_TYPE_HINT_NORMAL || hint == GDK_WINDOW_TYPE_HINT_DIALOG;
}

static bool
is_dialog(GtkWindow* window)
{
  return gtk_window_get_type_hint(window) == GDK_WINDOW_TYPE_HINT_DIALOG;
}

/* With "attach-modal-dialogs", which Ubuntu turns on */
static bool
is_attached(GtkWindow* window)
{
  return gtk_window_get_modal(window) && gtk_window_get_transient_for(window);
}

static GdkWindowState
get_state(GtkWindow* window)
{
  auto const gdk_window = gtk_widget_get_window(GTK_WIDGET(window));
  return gdk_window ? gdk_window_get_state(gdk_window) : GdkWindowState(0);
}

static bool
is_fullscreen(NSWindow* window)
{
  return (window.styleMask & NSWindowStyleMaskFullScreen) != 0;
}

/* Replaced methods of GdkQuartzNSWindow */

typedef void (*WindowActionFunc)(id, SEL, id);

static WindowActionFunc original_order_out;
static WindowActionFunc original_order_back;
static WindowActionFunc original_zoom;
static WindowActionFunc original_miniaturize;
static WindowActionFunc original_deminiaturize;
static void (*original_set_frame_origin)(id, SEL, NSPoint);
static NSDictionary* (*original_shadow_parameters)(id, SEL);

template<typename F>
static F
replace_method(Class klass,
               SEL selector,
               F function)
{
  auto const method = class_getInstanceMethod(klass, selector);
  if (!method)
    return nullptr;
  auto const original = method_getImplementation(method);
  class_replaceMethod(klass, selector, IMP(function), method_getTypeEncoding(method));
  return F(original);
}

/* The box-shadow of "decoration" in the Yaru theme for GTK 3, see
 * gtk-3.0/gtk.css and gtk-dark.css in Ubuntu 24.04. They consist of a blurred
 * shadow and an outline that is one pixel wide. */
static NSDictionary*
shadow_parameters(id self,
                  SEL selector)
{
  auto const parameters = [[original_shadow_parameters(self, selector) mutableCopy] autorelease];
  auto const window = gtk_window_for(self);
  if (!parameters || !is_managed(window))
    return parameters;

  gboolean dark = false;
  g_object_get(gtk_settings_get_default(), "gtk-application-prefer-dark-theme", &dark, nullptr);
  auto const scale = ((NSWindow*)self).backingScaleFactor;

  auto set = [&](NSString* key, double active, double inactive) {
    parameters[[NSString stringWithFormat:@"com.apple.WindowShadow%@Active", key]] = @(active);
    parameters[[NSString stringWithFormat:@"com.apple.WindowShadow%@Inactive", key]] = @(inactive);
  };

  auto outline = dark ? 0.75 : 0.23, inactive_outline = dark ? 0.75 : 0.18;
  if (get_state(window) & GDK_WINDOW_STATE_MAXIMIZED) {
    set(@"Density", 0, 0);
    outline = inactive_outline = 0;
  } else if (get_state(window) & GDK_WINDOW_STATE_TILED) {
    set(@"Density", 0, 0);
  } else if (GTK_IS_MESSAGE_DIALOG(window)) {
    // 0 1px 2px rgba(0, 0, 0, 0.2)
    set(@"Density", 0.2, 0.2);
    set(@"Radius", 2, 2);
    set(@"VerticalOffset", 1, 1);
    outline = inactive_outline = dark ? 0.65 : 0.13;
  } else {
    // 0 3px 9px 1px rgba(0, 0, 0, 0.5), and 0 2px 6px 2px rgba(0, 0, 0, 0.2) for
    // inactive windows. GTK takes the blur radius as the standard deviation,
    // twice of what it is in CSS. There is no spread radius here, but these
    // values result in the same shadow within one percent.
    set(@"Density", 0.58, 0.255);
    set(@"Radius", 9.9, 7.2);
    set(@"VerticalOffset", 3, 2);
  }

  set(@"RimDensity", outline, inactive_outline);
  set(@"RimRadius", scale + 0.5, scale + 0.5);
  set(@"RimStyleHard", 1, 1);
  set(@"RimStyleWhite", 0, 0);
  set(@"InnerRimDensity", 0, 0);
  return parameters;
}

/* The numbers in these are from js/ui/windowManager.js in GNOME Shell 46 */

static void
animate_close(NSWindow* window,
              GtkWindow* gtk_window)
{
  auto const picture = create_picture(window);
  if (!picture)
    return;

  auto const dialog = is_dialog(gtk_window);
  auto const frame = server_rect(window.frame);
  show_picture(picture, window);

  // The process may be done when the last window is closed
  auto const app = g_application_get_default();
  if (app)
    g_application_hold(app);

  animate(picture, dialog ? 100 : 150, ease_out_quad, false,
          [=](double t) {
            show_window_at(picture, scale_rect(frame, dialog ? 1 : mix(1, 0.8, t),
                                               dialog ? mix(1, 0, t) : mix(1, 0.8, t), 0.5, 0.5),
                           dialog ? 1 : 1 - t);
          },
          [=] {
            [picture orderOut:nil];
            [picture release];
            if (app)
              g_application_release(app);
          });
}

static void
order_out(id self,
          SEL selector,
          id sender)
{
  @autoreleasepool {
    NSWindow* const window = self;
    auto const gtk_window = gtk_window_for(window);
    if (window.visible && !window.miniaturized && is_managed(gtk_window)) {
      finish_animations(window);
      if (can_animate() && !is_fullscreen(window))
        animate_close(window, gtk_window);
    }
    original_order_out(self, selector, sender);
  }
}

static void
zoom(id self,
     SEL selector,
     id sender)
{
  @autoreleasepool {
    NSWindow* const window = self;
    if (!window.visible || !is_managed(gtk_window_for(window)) || !can_animate()) {
      original_zoom(self, selector, sender);
      return;
    }

    finish_animations(window);
    auto const picture = create_picture(window);
    auto const from = window.frame;
    original_zoom(self, selector, sender);
    if (!picture || NSEqualRects(window.frame, from)) {
      [picture release];
      return;
    }

    show_picture(picture, window);
    auto const old_rect = server_rect(from), new_rect = server_rect(window.frame);
    animate(picture, 250, ease_out_quad, false,
            [=](double t) { show_window_at(picture, mix(old_rect, new_rect, t), 1 - t); },
            [=] {
              [picture orderOut:nil];
              [picture release];
            });
    animate(window, 250, ease_out_quad, false,
            [=](double t) { show_window_at(window, mix(old_rect, new_rect, t), 1); },
            [=] { show_window_normally(window); });
  }
}

/* A middle click on the title bar also moves the focus to the next window */
static void
order_back(id self,
           SEL selector,
           id sender)
{
  @autoreleasepool {
    NSWindow* const window = self;
    auto const focused = window.keyWindow;
    original_order_back(self, selector, sender);
    if (!focused || !is_managed(gtk_window_for(window)))
      return;

    auto const list = [(NSArray*)CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly |
                                                            kCGWindowListExcludeDesktopElements,
                                                            kCGNullWindowID) autorelease];
    for (NSDictionary* info in list) {
      auto const number = [info[(id)kCGWindowNumber] integerValue];
      if ([info[(id)kCGWindowLayer] intValue] != 0 || number == window.windowNumber)
        continue;
      auto const pid = pid_t([info[(id)kCGWindowOwnerPID] intValue]);
      if (pid == getpid()) {
        auto const next = [NSApp windowWithWindowNumber:number];
        if (!next.canBecomeKeyWindow)
          continue;
        [next makeKeyWindow];
      } else {
        auto const app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        if (app.activationPolicy != NSApplicationActivationPolicyRegular)
          continue;
        [NSApp yieldActivationToApplication:app];
        [app activateFromApplication:NSRunningApplication.currentApplication options:0];
      }
      break;
    }
  }
}

/* Attached dialogs stay where they are, so this moves the window they are for */
static void
set_frame_origin(id self,
                 SEL selector,
                 NSPoint origin)
{
  NSWindow* const window = self;
  auto const gtk_window = gtk_window_for(window);
  if (gtk_window && is_managed(gtk_window) && is_attached(gtk_window) && window.parentWindow &&
      window.parentWindow == ns_window_for(gtk_window_get_transient_for(gtk_window)) &&
      ((BOOL (*)(id, SEL))objc_msgSend)(window, @selector(isInManualResizeOrMove))) {
    auto const parent = window.parentWindow;
    auto const old = window.frame.origin, parent_old = parent.frame.origin;
    [parent setFrameOrigin:NSMakePoint(parent_old.x + origin.x - old.x, parent_old.y + origin.y - old.y)];
    return;
  }
  original_set_frame_origin(self, selector, origin);
}

static NSTimeInterval
animation_resize_time(id self,
                      SEL selector,
                      NSRect frame)
{
  return 0;
}

/* Where minimized windows go: the middle of the Dock. On Ubuntu it is the icon
 * of the app, but the Dock doesn't tell where that is. */
static CGRect
get_dock_rect(NSWindow* window)
{
  auto const screen = window.screen ?: NSScreen.mainScreen;
  auto const frame = server_rect(screen.frame);
  auto const size = 48.;
  NSString* const side = [[[[NSUserDefaults alloc] initWithSuiteName:@"com.apple.dock"] autorelease]
                          stringForKey:@"orientation"];
  if ([side isEqualToString:@"left"])
    return CGRectMake(CGRectGetMinX(frame), CGRectGetMidY(frame) - size / 2, size, size);
  if ([side isEqualToString:@"right"])
    return CGRectMake(CGRectGetMaxX(frame) - size, CGRectGetMidY(frame) - size / 2, size, size);
  return CGRectMake(CGRectGetMidX(frame) - size / 2, CGRectGetMaxY(frame) - size, size, size);
}

static void
miniaturize(id self,
            SEL selector,
            id sender)
{
  @autoreleasepool {
    NSWindow* const window = self;
    finish_animations(window);
    NSWindow* const picture =
      window.visible && !window.miniaturized && !is_fullscreen(window) &&
      is_managed(gtk_window_for(window)) && can_animate() ? create_picture(window) : nil;
    if (picture) {
      auto const from = server_rect(window.frame), to = get_dock_rect(window);
      show_picture(picture, window);
      // Hides the animation of the Dock
      server.set_alpha(server.connection(), uint32_t(window.windowNumber), 0);
      animate(picture, 400, ease_out_expo, false,
              [=](double t) { show_window_at(picture, mix(from, to, t), 1 - t); },
              [=] {
                [picture orderOut:nil];
                [picture release];
              });
      animate(window, 1000, ease_out_quad, false,
              [=](double) {},
              [=] { show_window_normally(window); });
    }
    original_miniaturize(self, selector, sender);
  }
}

static void
deminiaturize(id self,
              SEL selector,
              id sender)
{
  @autoreleasepool {
    NSWindow* const window = self;
    finish_animations(window);
    NSWindow* const picture = window.miniaturized && is_managed(gtk_window_for(window)) &&
      can_animate() ? create_picture(window) : nil;
    if (picture) {
      auto const from = get_dock_rect(window), to = server_rect(window.frame);
      server.set_alpha(server.connection(), uint32_t(window.windowNumber), 0);
      show_picture(picture, nil);
      animate(picture, 400, ease_out_expo, false,
              [=](double t) { show_window_at(picture, mix(from, to, t), 1); },
              [=] {
                show_window_normally(window);
                [picture orderOut:nil];
                [picture release];
              });
    }
    original_deminiaturize(self, selector, sender);
  }
}

static void
animate_open(GtkWindow* gtk_window)
{
  auto const window = ns_window_for(gtk_window);
  auto const dialog = is_dialog(gtk_window);
  if (!window || is_fullscreen(window) || is_animated(window))
    return;

  animate(window, dialog ? 100 : 150, dialog ? ease_out_quad : ease_out_expo, true,
          [=](double t) {
            auto const frame = server_rect(window.frame);
            show_window_at(window, dialog ? scale_rect(frame, 1, mix(0, 1, t), 0.5, 0.5) :
                           scale_rect(frame, mix(0.01, 1, t), mix(0.05, 1, t), 0.5, 1), t);
          },
          [=] { show_window_normally(window); });
}

/* Windows get darker while there is a dialog for them */

static NSString* const dimmer_name = @"dimmer";

static void
update_dimmed(GtkWindow* gtk_window)
{
  auto const window = ns_window_for(gtk_window);
  auto const parent = window.contentView.layer;
  if (!parent)
    return;

  auto dimmed = false;
  gs_free_list GList* toplevels = gtk_window_list_toplevels();
  for (auto l = toplevels; l; l = l->next) {
    auto const other = GTK_WINDOW(l->data);
    if (gtk_widget_get_mapped(GTK_WIDGET(other)) && is_managed(other) && is_attached(other) &&
        gtk_window_get_transient_for(other) == gtk_window)
      dimmed = true;
  }

  CALayer* dimmer = nil;
  for (CALayer* layer in parent.sublayers) {
    if ([layer.name isEqualToString:dimmer_name])
      dimmer = layer;
  }
  if (dimmed == (dimmer && dimmer.opacity > 0))
    return;

  if (!dimmer) {
    dimmer = [CALayer layer];
    dimmer.name = dimmer_name;
    dimmer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
    dimmer.opacity = 0;
    dimmer.zPosition = 1;
    dimmer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    [parent addSublayer:dimmer];
  }
  // The view can be wider than the window
  dimmer.frame = CGRectMake(0, 0, window.frame.size.width, parent.bounds.size.height);
  auto const rounded = !(get_state(gtk_window) & (GDK_WINDOW_STATE_TILED | GDK_WINDOW_STATE_MAXIMIZED |
                                                  GDK_WINDOW_STATE_FULLSCREEN));
  dimmer.cornerRadius = rounded && gtk_window_get_titlebar(gtk_window) ? 12 : 0;
  dimmer.maskedCorners = parent.contentsAreFlipped ? kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner :
    kCALayerMinXMaxYCorner | kCALayerMaxXMaxYCorner;

  auto const animation = [CABasicAnimation animationWithKeyPath:@"opacity"];
  animation.fromValue = @(dimmer.presentationLayer ? dimmer.presentationLayer.opacity : dimmer.opacity);
  animation.toValue = @(dimmed ? 0.3 : 0);
  animation.duration = !can_animate() ? 0 : dimmed ? 0.5 : 0.25;
  [CATransaction begin];
  CATransaction.disableActions = YES;
  dimmer.opacity = dimmed ? 0.3 : 0;
  [dimmer addAnimation:animation forKey:@"opacity"];
  [CATransaction commit];
}

/* Finds a place for a new window like meta_window_place() in Mutter */

static bool
is_nearby(double a, double b)
{
  return fabs(a - b) < 15;
}

static bool
is_free(CGRect rect,
        CGRect area,
        std::vector<CGRect> const& others)
{
  return CGRectContainsRect(area, rect) &&
    std::none_of(others.begin(), others.end(), [&](CGRect other) {
        auto const both = CGRectIntersection(rect, other);
        return !CGRectIsNull(both) && both.size.width > 0 && both.size.height > 0;
      });
}

static CGPoint
find_place(CGRect rect,
           CGRect area,
           std::vector<CGRect> others)
{
  auto by = [&](std::function<bool(CGRect, CGRect)> first, std::function<bool(CGRect, CGRect)> second) {
    std::stable_sort(others.begin(), others.end(), second);
    std::stable_sort(others.begin(), others.end(), first);
  };
  auto const leftmost = [](CGRect a, CGRect b) { return a.origin.x < b.origin.x; };
  auto const topmost = [](CGRect a, CGRect b) { return a.origin.y < b.origin.y; };

  // So that a screen full of windows is centered as a group
  rect.origin.x = area.origin.x + floor(fmod(area.size.width, rect.size.width + 1) / 2);
  rect.origin.y = area.origin.y + floor(fmod(area.size.height, rect.size.height + 1) / 3);
  if (is_free(rect, area, others))
    return rect.origin;

  by(topmost, leftmost);
  for (auto const other : others) {
    rect.origin = CGPointMake(CGRectGetMinX(other), CGRectGetMaxY(other));
    if (is_free(rect, area, others))
      return rect.origin;
  }

  by(leftmost, topmost);
  for (auto const other : others) {
    rect.origin = CGPointMake(CGRectGetMaxX(other), CGRectGetMinY(other));
    if (is_free(rect, area, others))
      return rect.origin;
  }

  // No free space, so they get stacked with a step of the height of a title bar
  auto const distance = [&](CGRect r) { return hypot(r.origin.x - area.origin.x, r.origin.y - area.origin.y); };
  std::stable_sort(others.begin(), others.end(), [&](CGRect a, CGRect b) { return distance(a) < distance(b); });
  for (auto stage = 0; ; ++stage) {
    rect.origin = CGPointMake(area.origin.x + 50 * stage, area.origin.y);
    if (stage && CGRectGetMaxX(rect) >= CGRectGetMaxX(area))
      return area.origin;

    auto fits = true;
    for (auto const other : others) {
      if (!is_nearby(other.origin.x, rect.origin.x) || !is_nearby(other.origin.y, rect.origin.y))
        continue;
      rect.origin = CGPointMake(other.origin.x + 50, other.origin.y + 50);
      if (CGRectGetMaxX(rect) > CGRectGetMaxX(area) || CGRectGetMaxY(rect) > CGRectGetMaxY(area)) {
        fits = false;
        break;
      }
    }
    if (fits)
      return rect.origin;
  }
}

static void
place_window(NSWindow* window)
{
  // Where the pointer is
  auto screen = NSScreen.mainScreen;
  for (NSScreen* s in NSScreen.screens) {
    if (NSMouseInRect(NSEvent.mouseLocation, s.frame, NO))
      screen = s;
  }

  std::vector<CGRect> others;
  auto const list = [(NSArray*)CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly |
                                                          kCGWindowListExcludeDesktopElements,
                                                          kCGNullWindowID) autorelease];
  for (NSDictionary* info in list) {
    CGRect rect;
    if ([info[(id)kCGWindowLayer] intValue] == 0 &&
        [info[(id)kCGWindowAlpha] doubleValue] > 0 &&
        [info[(id)kCGWindowNumber] integerValue] != window.windowNumber &&
        CGRectMakeWithDictionaryRepresentation((CFDictionaryRef)info[(id)kCGWindowBounds], &rect) &&
        CGRectIntersectsRect(rect, server_rect(screen.frame)))
      others.push_back(rect);
  }

  auto const rect = server_rect(window.frame);
  auto const place = find_place(rect, server_rect(gdk_quartz_get_workarea(screen)), others);
  auto const height = NSMaxY(NSScreen.screens.firstObject.frame);
  [window setFrameOrigin:NSMakePoint(place.x, height - place.y - rect.size.height)];
}

static char const placed_key[] = "terminal-macos-placed";

void
terminal_macos_window_set_placed(void* window)
{
  g_object_set_data(G_OBJECT(window), placed_key, GINT_TO_POINTER(true));
}

void
terminal_macos_window_place_at(void* window,
                               int x,
                               int y)
{
  int width, height;
  gtk_window_get_size(GTK_WINDOW(window), &width, &height);
  GdkRectangle area;
  auto const display = gtk_widget_get_display(GTK_WIDGET(window));
  gdk_monitor_get_workarea(gdk_display_get_monitor_at_point(display, x, y), &area);
  x = std::clamp(x - width / 2, area.x, std::max(area.x, area.x + area.width - width));
  y = std::clamp(y - 23, area.y, std::max(area.y, area.y + area.height - height));
  terminal_macos_window_set_placed(window);
  gtk_window_move(GTK_WINDOW(window), x, y);
}

void*
terminal_macos_window_below_pointer(void* icon)
{
  @autoreleasepool {
    auto const icon_window = icon ? ns_window_for(GTK_WINDOW(icon)) : nil;
    auto const number = [NSWindow windowNumberAtPoint:NSEvent.mouseLocation
                          belowWindowWithWindowNumber:icon_window.visible ? icon_window.windowNumber : 0];
    auto const window = [NSApp windowWithWindowNumber:number];
    return window ? gtk_window_for(window) : nullptr;
  }
}

static gboolean
realize_hook(GSignalInvocationHint* hint,
             guint n_values,
             GValue const* values,
             void* user_data)
{
  auto const widget = g_value_get_object(&values[0]);
  // What macOS does with new and closed windows, and with menus
  if (GTK_IS_WINDOW(widget))
    ns_window_for(GTK_WINDOW(widget)).animationBehavior = NSWindowAnimationBehaviorNone;

  if (!GTK_IS_WINDOW(widget) || !is_managed(GTK_WINDOW(widget)) ||
      gtk_window_get_transient_for(GTK_WINDOW(widget)) ||
      g_object_get_data(G_OBJECT(widget), placed_key))
    return true;
  @autoreleasepool {
    if (auto const window = ns_window_for(GTK_WINDOW(widget)))
      place_window(window);
  }
  return true;
}

/* Other dialogs have twice as much space below as above */
static void
center_on_parent(GtkWindow* gtk_window)
{
  auto const window = ns_window_for(gtk_window);
  auto const parent = ns_window_for(gtk_window_get_transient_for(gtk_window));
  if (!window || !parent)
    return;
  auto const outer = parent.frame, inner = window.frame;
  auto const y = (NSHeight(outer) - NSHeight(inner)) * (is_attached(gtk_window) ? 1. / 2 : 2. / 3);
  auto const origin = NSMakePoint(round(NSMidX(outer) - NSWidth(inner) / 2), round(NSMinY(outer) + y));
  if (!NSEqualPoints(origin, inner.origin))
    [window setFrameOrigin:origin];
}

static gboolean
map_hook(GSignalInvocationHint* hint,
         guint n_values,
         GValue const* values,
         void* user_data)
{
  auto const widget = g_value_get_object(&values[0]);
  if (!GTK_IS_WINDOW(widget) || !is_managed(GTK_WINDOW(widget)))
    return true;

  @autoreleasepool {
    auto const window = GTK_WINDOW(widget);
    if (gtk_window_get_transient_for(window))
      center_on_parent(window);
    if (is_attached(window))
      update_dimmed(gtk_window_get_transient_for(window));
    if (can_animate())
      animate_open(window);
  }
  return true;
}

static gboolean
undim_idle_cb(void* user_data)
{
  @autoreleasepool {
    update_dimmed(GTK_WINDOW(user_data));
  }
  return G_SOURCE_REMOVE;
}

static gboolean
unmap_hook(GSignalInvocationHint* hint,
           guint n_values,
           GValue const* values,
           void* user_data)
{
  auto const widget = g_value_get_object(&values[0]);
  if (GTK_IS_WINDOW(widget) && is_managed(GTK_WINDOW(widget)) && is_attached(GTK_WINDOW(widget)))
    g_idle_add_full(G_PRIORITY_HIGH, undim_idle_cb,
                    g_object_ref(gtk_window_get_transient_for(GTK_WINDOW(widget))), g_object_unref);
  return true;
}

/* The shadow depends on the state of the window */
static gboolean
window_state_hook(GSignalInvocationHint* hint,
                  guint n_values,
                  GValue const* values,
                  void* user_data)
{
  auto const widget = g_value_get_object(&values[0]);
  auto const event = (GdkEventWindowState*)g_value_get_boxed(&values[1]);
  if (GTK_IS_WINDOW(widget) && is_managed(GTK_WINDOW(widget)) &&
      (event->changed_mask & (GDK_WINDOW_STATE_TILED | GDK_WINDOW_STATE_MAXIMIZED | GDK_WINDOW_STATE_FULLSCREEN))) {
    @autoreleasepool {
      auto const window = ns_window_for(GTK_WINDOW(widget));
      auto const selector = NSSelectorFromString(@"_setShadowParameters");
      if ([window respondsToSelector:selector])
        ((void (*)(id, SEL))objc_msgSend)(window, selector);
      [window invalidateShadow];
    }
  }
  return true;
}

/* Window menu, see js/ui/windowMenu.js in GNOME Shell. What it has for
 * workspaces needs functions that macOS keeps for itself, except for showing a
 * window on all of them. */

static GtkWidget* window_menu;

/* From gnome-shell.css of the Yaru theme, for .popup-menu-content and what is
 * inside of it. 1em is 11pt there, and shadows have half of the radius since GTK
 * blurs them twice as much. */
static char const window_menu_css[] = R"(
.window-menu decoration { border-radius: 13.5px; }
.window-menu.window-menu-light decoration { box-shadow: 0 2px 2px 0 rgba(0, 0, 0, 0.05); }
.window-menu.window-menu-dark decoration { box-shadow: 0 2px 2px 0 rgba(0, 0, 0, 0.2); }
.window-menu menu { margin: 0; padding: 6px; border-radius: 13.5px; min-width: 206px; }
.window-menu.window-menu-light menu { background-color: #fafafa; border: 1px solid rgba(61, 61, 61, 0.15); }
.window-menu.window-menu-dark menu { background-color: #1d1d1d; border: 1px solid rgba(247, 247, 247, 0.15); }
.window-menu menuitem { padding: 9px 12px; border-radius: 9px; transition: 100ms; background-image: none; }
.window-menu menuitem.checked { padding-left: 6px; }
.window-menu.window-menu-light menuitem { color: #3d3d3d; }
.window-menu.window-menu-dark menuitem { color: #f7f7f7; }
.window-menu.window-menu-light menuitem:hover { color: #3d3d3d; background-color: #dedede; }
.window-menu.window-menu-dark menuitem:hover { color: #f7f7f7; background-color: #464646; }
.window-menu.window-menu-light menuitem:disabled { color: rgba(61, 61, 61, 0.4); }
.window-menu.window-menu-dark menuitem:disabled { color: rgba(247, 247, 247, 0.5); }
.window-menu separator { min-height: 1px; margin: 6px 12px; }
.window-menu.window-menu-light separator { background-color: #c7c7c7; }
.window-menu.window-menu-dark separator { background-color: #464646; }
)";

static void
screenshot_cb(GtkMenuItem* item,
              GtkWindow* window)
{
  @autoreleasepool {
    // The menu is still there
    auto const image = copy_contents(ns_window_for(window));
    if (!image)
      return;
    auto const rep = [[[NSBitmapImageRep alloc] initWithCGImage:image] autorelease];
    CGImageRelease(image);
    auto const png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];

    // Like in GNOME, it goes to the clipboard and to a file
    auto const pasteboard = NSPasteboard.generalPasteboard;
    [pasteboard clearContents];
    [pasteboard setData:png forType:NSPasteboardTypePNG];

    auto const manager = NSFileManager.defaultManager;
    auto const pictures = [manager URLsForDirectory:NSPicturesDirectory inDomains:NSUserDomainMask].firstObject;
    auto const directory = [pictures URLByAppendingPathComponent:@"Screenshots" isDirectory:YES];
    [manager createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:nil];
    auto const format = [[[NSDateFormatter alloc] init] autorelease];
    format.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    format.dateFormat = @"yyyy-MM-dd HH-mm-ss";
    auto const name = [NSString stringWithFormat:@"Screenshot from %@.png", [format stringFromDate:NSDate.date]];
    [png writeToURL:[directory URLByAppendingPathComponent:name] atomically:YES];
  }
}

static void
hide_cb(GtkMenuItem* item,
        GtkWindow* window)
{
  gtk_window_iconify(window);
}

static void
maximize_cb(GtkMenuItem* item,
            GtkWindow* window)
{
  if (gtk_window_is_maximized(window))
    gtk_window_unmaximize(window);
  else
    gtk_window_maximize(window);
}

static void
above_cb(GtkMenuItem* item,
         GtkWindow* window)
{
  gtk_window_set_keep_above(window, !(get_state(window) & GDK_WINDOW_STATE_ABOVE));
}

static void
all_workspaces_cb(GtkMenuItem* item,
                  GtkWindow* window)
{
  auto const nswindow = ns_window_for(window);
  nswindow.collectionBehavior ^= NSWindowCollectionBehaviorCanJoinAllSpaces;
}

static void
close_cb(GtkMenuItem* item,
         GtkWindow* window)
{
  gtk_window_close(window);
}

/* Moving and resizing with the pointer or the arrow keys, until a click or
 * Return. Escape goes back. See meta-window-drag.c in Mutter. */

static struct {
  NSWindow* window;
  NSRect frame;
  NSRect target; // before it is changed to fit to the character cells
  bool resize;
  int edge_x, edge_y; // -1 left or bottom, 1 right or top
} drag;

static GdkFilterReturn drag_filter(GdkXEvent*, GdkEvent*, void*);

static void
drag_end(bool cancel)
{
  if (!drag.window)
    return;
  gdk_window_remove_filter(nullptr, drag_filter, nullptr);
  if (cancel)
    [drag.window setFrame:drag.frame display:YES];
  [drag.window release];
  drag.window = nil;
  [NSCursor.arrowCursor set];
}

static void
drag_by(double x,
        double y)
{
  auto frame = drag.window.frame;
  if (!drag.resize) {
    frame.origin.x += x;
    frame.origin.y += y;
    [drag.window setFrameOrigin:frame.origin];
    return;
  }

  // The first movement selects the edge
  if (!drag.edge_x && x != 0)
    drag.edge_x = x < 0 ? -1 : 1;
  if (!drag.edge_y && y != 0)
    drag.edge_y = y < 0 ? -1 : 1;

  auto const min = drag.window.minSize;
  auto& target = drag.target;
  auto const width = std::max(target.size.width + x * drag.edge_x, min.width);
  auto const height = std::max(target.size.height + y * drag.edge_y, min.height);
  if (drag.edge_x < 0)
    target.origin.x += target.size.width - width;
  if (drag.edge_y < 0)
    target.origin.y += target.size.height - height;
  target.size = NSMakeSize(width, height);

  // From left to right, and with the top (1), nothing (0), or the bottom (-1)
  static constexpr GdkWindowEdge edges[3][3] = {
    {GDK_WINDOW_EDGE_SOUTH_WEST, GDK_WINDOW_EDGE_SOUTH, GDK_WINDOW_EDGE_SOUTH_EAST},
    {GDK_WINDOW_EDGE_WEST, GDK_WINDOW_EDGE_EAST, GDK_WINDOW_EDGE_EAST},
    {GDK_WINDOW_EDGE_NORTH_WEST, GDK_WINDOW_EDGE_NORTH, GDK_WINDOW_EDGE_NORTH_EAST},
  };
  auto const window = [(id)drag.window.contentView gdkWindow];
  [drag.window setFrame:gdk_quartz_window_constrain_frame(window, target, edges[drag.edge_y + 1][drag.edge_x + 1])
                display:YES];
}

static GdkFilterReturn
drag_filter(GdkXEvent* xevent,
            GdkEvent*,
            void*)
{
  auto const event = (NSEvent*)xevent;
  switch (event.type) {
  case NSEventTypeMouseMoved:
  case NSEventTypeLeftMouseDragged:
    drag_by(event.deltaX, -event.deltaY);
    return GDK_FILTER_REMOVE;
  case NSEventTypeLeftMouseDown:
  case NSEventTypeRightMouseDown:
    drag_end(false);
    return GDK_FILTER_REMOVE;
  case NSEventTypeKeyDown: {
    auto const step = event.modifierFlags & NSEventModifierFlagControl ? 1 : 10;
    switch (event.keyCode) {
    case 123: drag_by(-step, 0); break;
    case 124: drag_by(step, 0); break;
    case 125: drag_by(0, -step); break;
    case 126: drag_by(0, step); break;
    case 36: case 49: case 76: drag_end(false); break;
    case 53: drag_end(true); break;
    }
    return GDK_FILTER_REMOVE;
  }
  default:
    return GDK_FILTER_CONTINUE;
  }
}

static gboolean
drag_begin_cb(void* user_data)
{
  @autoreleasepool {
    auto const window = ns_window_for(GTK_WINDOW(user_data));
    if (!window)
      return G_SOURCE_REMOVE;
    drag_end(false);
    drag.window = [window retain];
    drag.frame = drag.target = window.frame;
    drag.edge_x = drag.edge_y = 0;

    // The pointer goes to the title bar, or to the center for resizing
    auto const frame = server_rect(window.frame);
    if (NSRunningApplication.currentApplication.active) {
      CGWarpMouseCursorPosition(CGPointMake(CGRectGetMidX(frame), drag.resize ? CGRectGetMidY(frame) :
                                            CGRectGetMinY(frame) + 23));
      CGAssociateMouseAndMouseCursorPosition(true);
    }
    [drag.resize ? NSCursor.crosshairCursor : NSCursor.closedHandCursor set];

    gdk_window_add_filter(nullptr, drag_filter, nullptr);
  }
  return G_SOURCE_REMOVE;
}

static void
move_cb(GtkMenuItem* item,
        GtkWindow* window)
{
  drag.resize = false;
  g_timeout_add_full(G_PRIORITY_DEFAULT, 100, drag_begin_cb, g_object_ref(window), g_object_unref);
}

static void
resize_cb(GtkMenuItem* item,
          GtkWindow* window)
{
  drag.resize = true;
  g_timeout_add_full(G_PRIORITY_DEFAULT, 100, drag_begin_cb, g_object_ref(window), g_object_unref);
}

static void
monitor_cb(GtkMenuItem* item,
           GtkWindow* window)
{
  auto const nswindow = ns_window_for(window);
  auto const index = GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(item), "monitor"));
  if (index >= NSScreen.screens.count || !nswindow.screen)
    return;

  // Keeps its relative position
  auto const from = gdk_quartz_get_workarea(nswindow.screen);
  auto const to = gdk_quartz_get_workarea(NSScreen.screens[index]);
  if (gtk_window_is_maximized(window)) {
    [nswindow setFrame:to display:YES];
    return;
  }

  auto frame = nswindow.frame;
  auto place = [](double position, double size, double old_start, double old_size, double start, double new_size) {
    auto const space = old_size - size;
    auto const ratio = space > 0 ? std::clamp((position - old_start) / space, 0., 1.) : 0;
    return start + std::max(new_size - size, 0.) * ratio;
  };
  frame.size.width = std::min(NSWidth(frame), NSWidth(to));
  frame.size.height = std::min(NSHeight(frame), NSHeight(to));
  frame.origin.x = round(place(NSMinX(frame), NSWidth(frame), NSMinX(from), NSWidth(from), NSMinX(to), NSWidth(to)));
  frame.origin.y = round(place(NSMinY(frame), NSHeight(frame), NSMinY(from), NSHeight(from), NSMinY(to), NSHeight(to)));
  [nswindow setFrame:frame display:YES];
}

static GtkWidget*
add_item(char const* label,
         GCallback callback,
         GtkWindow* window,
         bool sensitive = true)
{
  auto const item = gtk_menu_item_new_with_label(label);
  gtk_widget_set_sensitive(item, sensitive);
  g_signal_connect_object(item, "activate", callback, window, GConnectFlags(0));
  gtk_menu_shell_append(GTK_MENU_SHELL(window_menu), item);
  return item;
}

static void
add_check_item(char const* label,
               bool active,
               GCallback callback,
               GtkWindow* window,
               bool sensitive = true)
{
  auto const item = add_item(label, callback, window, sensitive);
  if (!active)
    return;

  // Only checked items have some space for that
  gtk_style_context_add_class(gtk_widget_get_style_context(item), "checked");
  auto const child = GTK_WIDGET(g_object_ref(gtk_bin_get_child(GTK_BIN(item))));
  gtk_container_remove(GTK_CONTAINER(item), child);
  auto const box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
  gtk_container_add(GTK_CONTAINER(box), gtk_image_new_from_icon_name("object-select-symbolic", GTK_ICON_SIZE_MENU));
  gtk_container_add(GTK_CONTAINER(box), child);
  g_object_unref(child);
  gtk_container_add(GTK_CONTAINER(item), box);
  atk_object_set_name(gtk_widget_get_accessible(item), label);
}

static void
add_monitor_items(GtkWindow* window)
{
  auto const screens = NSScreen.screens;
  auto const current = ns_window_for(window).screen;
  if (screens.count < 2 || !current)
    return;

  gtk_menu_shell_append(GTK_MENU_SHELL(window_menu), gtk_separator_menu_item_new());
  struct { char const* label; int x, y; } const directions[] = {
    {"Move to Monitor Up", 0, 1},
    {"Move to Monitor Down", 0, -1},
    {"Move to Monitor Left", -1, 0},
    {"Move to Monitor Right", 1, 0},
  };
  auto const from = current.frame;
  for (auto const& direction : directions) {
    for (NSUInteger i = 0; i < screens.count; ++i) {
      auto const to = screens[i].frame;
      // They have to touch, like in Mutter
      auto const found = direction.x ?
        (direction.x < 0 ? NSMaxX(to) == NSMinX(from) : NSMinX(to) == NSMaxX(from)) &&
        NSMinY(to) < NSMaxY(from) && NSMinY(from) < NSMaxY(to) :
        (direction.y < 0 ? NSMaxY(to) == NSMinY(from) : NSMinY(to) == NSMaxY(from)) &&
        NSMinX(to) < NSMaxX(from) && NSMinX(from) < NSMaxX(to);
      if (screens[i] != current && found) {
        auto const item = add_item(direction.label, G_CALLBACK(monitor_cb), window);
        g_object_set_data(G_OBJECT(item), "monitor", GUINT_TO_POINTER(i));
        break;
      }
    }
  }
}

static gboolean
show_window_menu(GdkWindow* gdk_window,
                 GdkEvent* event)
{
  @autoreleasepool {
    void* widget = nullptr;
    gdk_window_get_user_data(gdk_window_get_toplevel(gdk_window), &widget);
    if (!widget || !GTK_IS_WINDOW(widget))
      return false;

    auto const window = GTK_WINDOW(widget);
    auto const state = get_state(window);
    auto const normal = !is_dialog(window);
    auto const maximized = (state & GDK_WINDOW_STATE_MAXIMIZED) != 0;
    auto const resizable = gtk_window_get_resizable(window);
    auto const nswindow = ns_window_for(window);

    if (window_menu)
      gtk_widget_destroy(window_menu);
    window_menu = gtk_menu_new();
    g_signal_connect(window_menu, "destroy", G_CALLBACK(gtk_widget_destroyed), &window_menu);
    auto const context = gtk_widget_get_style_context(gtk_widget_get_toplevel(window_menu));
    gtk_style_context_add_class(context, "window-menu");
    // GNOME Shell follows the system style, not the one of the app
    gtk_style_context_add_class(context, terminal_macos_get_system_is_dark() ?
                                "window-menu-dark" : "window-menu-light");
    gtk_menu_set_reserve_toggle_size(GTK_MENU(window_menu), false);
    gtk_menu_attach_to_widget(GTK_MENU(window_menu), GTK_WIDGET(window), nullptr);

    add_item("Take Screenshot", G_CALLBACK(screenshot_cb), window);
    add_item("Hide", G_CALLBACK(hide_cb), window, normal);
    add_item(dgettext("gtk30", maximized ? "Restore" : "Maximize"),
             G_CALLBACK(maximize_cb), window, normal && resizable);
    add_item(dgettext("gtk30", "Move"), G_CALLBACK(move_cb), window, !maximized && !is_attached(window));
    add_item(dgettext("gtk30", "Resize"), G_CALLBACK(resize_cb), window, resizable && !maximized);
    add_check_item(dgettext("gtk30", "Always on Top"), state & GDK_WINDOW_STATE_ABOVE,
                   G_CALLBACK(above_cb), window, !maximized);
    add_check_item("Always on Visible Workspace",
                   nswindow.collectionBehavior & NSWindowCollectionBehaviorCanJoinAllSpaces,
                   G_CALLBACK(all_workspaces_cb), window);
    add_monitor_items(window);
    gtk_menu_shell_append(GTK_MENU_SHELL(window_menu), gtk_separator_menu_item_new());
    add_item(dgettext("gtk30", "Close"), G_CALLBACK(close_cb), window, gtk_window_get_deletable(window));

    gtk_widget_show_all(window_menu);
    gtk_menu_popup_at_pointer(GTK_MENU(window_menu), event);
  }
  return true;
}

/* Bell, with the volume for alerts */

static SystemSoundID bell;

static void
beep(void)
{
  if (bell)
    AudioServicesPlaySystemSound(bell);
  else
    NSBeep();
}

void
terminal_macos_window_init(void)
{
  @autoreleasepool {
    server.connection = decltype(server.connection)(dlsym(RTLD_DEFAULT, "SLSMainConnectionID"));
    server.set_transform = decltype(server.set_transform)(dlsym(RTLD_DEFAULT, "SLSSetWindowTransform"));
    server.set_alpha = decltype(server.set_alpha)(dlsym(RTLD_DEFAULT, "SLSSetWindowAlpha"));

    auto const klass = NSClassFromString(@"GdkQuartzNSWindow");
    original_shadow_parameters = replace_method(klass, @selector(shadowParameters), shadow_parameters);
    original_order_out = replace_method(klass, @selector(orderOut:), order_out);
    original_order_back = replace_method(klass, @selector(orderBack:), order_back);
    original_zoom = replace_method(klass, @selector(zoom:), zoom);
    original_miniaturize = replace_method(klass, @selector(miniaturize:), miniaturize);
    original_deminiaturize = replace_method(klass, @selector(deminiaturize:), deminiaturize);
    original_set_frame_origin = replace_method(klass, @selector(setFrameOrigin:), set_frame_origin);
    replace_method(klass, @selector(animationResizeTime:), animation_resize_time);

    auto const provider = gtk_css_provider_new();
    gtk_css_provider_load_from_data(provider, window_menu_css, -1, nullptr);
    gtk_style_context_add_provider_for_screen(gdk_screen_get_default(), GTK_STYLE_PROVIDER(provider),
                                              GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    g_object_unref(provider);

    g_type_ensure(GTK_TYPE_WINDOW);
    g_type_class_unref(g_type_class_ref(GTK_TYPE_WINDOW));
    g_signal_add_emission_hook(g_signal_lookup("realize", GTK_TYPE_WIDGET), 0, realize_hook, nullptr, nullptr);
    g_signal_add_emission_hook(g_signal_lookup("map", GTK_TYPE_WIDGET), 0, map_hook, nullptr, nullptr);
    g_signal_add_emission_hook(g_signal_lookup("unmap", GTK_TYPE_WIDGET), 0, unmap_hook, nullptr, nullptr);
    g_signal_add_emission_hook(g_signal_lookup("window-state-event", GTK_TYPE_WIDGET), 0,
                               window_state_hook, nullptr, nullptr);

    gdk_quartz_set_window_menu_func(show_window_menu);
    gdk_quartz_set_workarea_func(get_workarea);

    gs_free char* path = g_build_filename(terminal_macos_get_datadir(), "sounds", "bell.caf", nullptr);
    auto const url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path]];
    auto const status = AudioServicesCreateSystemSoundID((CFURLRef)url, &bell);
    if (status != noErr)
      g_warning("Failed to load %s: %d", path, int(status));
    gdk_quartz_set_beep_func(beep);

    [NSWorkspace.sharedWorkspace.notificationCenter
      addObserverForName:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification
                  object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification*) {
        g_object_set(gtk_settings_get_default(), "gtk-enable-animations",
                     !NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion, nullptr);
      }];

    // org.gnome.desktop.wm.preferences in ubuntu-settings
    g_object_set(gtk_settings_get_default(),
                 "gtk-titlebar-double-click", "toggle-maximize",
                 "gtk-titlebar-middle-click", "lower",
                 "gtk-titlebar-right-click", "menu",
                 "gtk-decoration-layout", ":minimize,maximize,close",
                 "gtk-primary-button-warps-slider", true,
                 // Wayland has this one
                 "gtk-dialogs-use-header", true,
                 nullptr);
  }
}
