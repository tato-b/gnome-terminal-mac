/* Gives a program another keyboard layout than the one that is in use, so that
 * tests don't depend on it, and don't have to change it. For DYLD_INSERT_LIBRARIES.
 *
 * GT_TEST_LAYOUT is the ID of the layout without "com.apple.keylayout.". Programs
 * can change it later with gt_test_set_layout().
 */

#import <Carbon/Carbon.h>
#import <Foundation/Foundation.h>
#include <dlfcn.h>

#define INTERPOSE(func) \
  __attribute__ ((used, section ("__DATA,__interpose"))) \
  static const struct { const void *mine, *orig; } interpose_##func = { my_##func, func }

static TISInputSourceRef current, latin;
static CFNotificationCallback changed;
static void *changed_observer;

/* Also layouts that the user doesn't have in the menu */
static TISInputSourceRef
find_layout (const char *name)
{
  NSString *id = [NSString stringWithFormat:@"com.apple.keylayout.%s", name];
  NSDictionary *filter = @{ (__bridge NSString *) kTISPropertyInputSourceID: id };
  CFArrayRef list = TISCreateInputSourceList ((__bridge CFDictionaryRef) filter, TRUE);
  TISInputSourceRef res = NULL;
  if (list && CFArrayGetCount (list) > 0)
    res = (TISInputSourceRef) CFRetain (CFArrayGetValueAtIndex (list, 0));
  if (list)
    CFRelease (list);
  return res;
}

__attribute__ ((visibility ("default"))) Boolean
gt_test_set_layout (const char *name)
{
  TISInputSourceRef layout = find_layout (name);
  if (!layout)
    return FALSE;
  if (current)
    CFRelease (current);
  current = layout;
  /* What macOS does if there was no other one before */
  if (latin)
    CFRelease (latin);
  latin = CFBooleanGetValue (TISGetInputSourceProperty (layout, kTISPropertyInputSourceIsASCIICapable))
    ? (TISInputSourceRef) CFRetain (layout) : find_layout ("US");
  if (changed)
    changed (CFNotificationCenterGetDistributedCenter (), changed_observer,
             CFSTR ("AppleSelectedInputSourcesChangedNotification"), NULL, NULL);
  return TRUE;
}

static void
init (void)
{
  static Boolean done;
  if (done)
    return;
  done = TRUE;
  const char *name = getenv ("GT_TEST_LAYOUT");
  if (name && *name && !gt_test_set_layout (name))
    fprintf (stderr, "There is no keyboard layout %s\n", name);
}

static TISInputSourceRef
my_TISCopyCurrentKeyboardLayoutInputSource (void)
{
  init ();
  return current ? (TISInputSourceRef) CFRetain (current) : TISCopyCurrentKeyboardLayoutInputSource ();
}
INTERPOSE (TISCopyCurrentKeyboardLayoutInputSource);

static TISInputSourceRef
my_TISCopyCurrentASCIICapableKeyboardLayoutInputSource (void)
{
  init ();
  return latin ? (TISInputSourceRef) CFRetain (latin) : TISCopyCurrentASCIICapableKeyboardLayoutInputSource ();
}
INTERPOSE (TISCopyCurrentASCIICapableKeyboardLayoutInputSource);

/* The real layout can change at any time, too */
static void
my_CFNotificationCenterAddObserver (CFNotificationCenterRef center, const void *observer,
                                    CFNotificationCallback callback, CFStringRef name,
                                    const void *object, CFNotificationSuspensionBehavior behavior)
{
  /* macOS itself has one, too */
  Dl_info info;
  if (name && CFEqual (name, CFSTR ("AppleSelectedInputSourcesChangedNotification")) &&
      dladdr ((void *) callback, &info) && strstr (info.dli_fname, "libgdk-3"))
    {
      changed = callback;
      changed_observer = (void *) observer;
    }
  CFNotificationCenterAddObserver (center, observer, callback, name, object, behavior);
}
INTERPOSE (CFNotificationCenterAddObserver);
