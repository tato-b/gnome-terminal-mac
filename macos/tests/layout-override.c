/* Makes a program see the keyboard layout in GT_TEST_LAYOUT as the current one,
 * for example com.apple.keylayout.Russian, without changing it for the user.
 * Used with DYLD_INSERT_LIBRARIES by the "layout" test.
 */
#include <Carbon/Carbon.h>
#include <stdlib.h>

static TISInputSourceRef
current_layout (void)
{
  const char *id = getenv ("GT_TEST_LAYOUT");
  TISInputSourceRef source = NULL;

  if (id)
    {
      CFStringRef str = CFStringCreateWithCString (NULL, id, kCFStringEncodingUTF8);
      CFDictionaryRef filter = CFDictionaryCreate (NULL, (const void **) &kTISPropertyInputSourceID,
                                                   (const void **) &str, 1,
                                                   &kCFTypeDictionaryKeyCallBacks,
                                                   &kCFTypeDictionaryValueCallBacks);
      CFArrayRef list = TISCreateInputSourceList (filter, true);
      if (list && CFArrayGetCount (list) > 0)
        source = (TISInputSourceRef) CFRetain (CFArrayGetValueAtIndex (list, 0));
      if (list)
        CFRelease (list);
      CFRelease (filter);
      CFRelease (str);
    }

  return source ? source : TISCopyCurrentKeyboardLayoutInputSource ();
}

__attribute__ ((used, section ("__DATA,__interpose")))
static const struct { const void *replacement, *original; } interpose[] = {
  { (const void *) current_layout, (const void *) TISCopyCurrentKeyboardLayoutInputSource },
};
