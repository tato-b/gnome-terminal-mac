/* Drags with the real pointer, for the tests. Events that are sent to the app
 * would skip what the window server and AppKit do with them: which window is
 * under the pointer, and who resizes it.
 *
 * Usage: pointer WINDOW COMMAND...
 *
 *   EDGE,OUT,ALONG[,DX,DY]  goes to an edge (l, r, t, b, or two for a corner),
 *                           OUT pixels outside, and ALONG pixels from the
 *                           start of the edge. Then drags it.
 *   move,X,Y,X2,Y2          drags something in the window, from its top left
 *                           corner, to a place that may be outside
 *   ax,X,Y,W,H              arranges the window like window managers do it
 *   axlist                  the windows that those see
 *
 * Prints what is under the pointer (window, border, or other), the cursor, the
 * frame before and after, and how many frames there were while dragging.
 * Another window behind the tested one makes sure that no click gets lost, and
 * the pointer and the focus go back in the end.
 *
 * Exit status: 2 without the permission for this, 3 if somebody uses the mouse
 * or the keyboard. It only starts if nobody did for a while.
 */
#import <ApplicationServices/ApplicationServices.h>
#import <Cocoa/Cocoa.h>

static CGWindowID nr;
static pid_t pid;
static CGPoint expected, start;
static NSWindow *backdrop;
static NSRunningApplication *previous;

/* How long nobody has touched anything before the pointer is taken, in seconds */
#define IDLE 20

static NSDictionary *
info (CGWindowID n)
{
  NSArray *list = CFBridgingRelease (CGWindowListCopyWindowInfo (kCGWindowListOptionIncludingWindow, n));
  return list.firstObject;
}

static CGRect
frame (void)
{
  CGRect r = CGRectNull;
  NSDictionary *i = info (nr);
  if (i)
    CGRectMakeWithDictionaryRepresentation ((CFDictionaryRef)i[@"kCGWindowBounds"], &r);
  return r;
}

/* The window that is furthest in the back of those of the tested app, which has
 * a border behind each window */
static CGWindowID
last_window (void)
{
  CGWindowID res = nr;
  NSArray *list = CFBridgingRelease (CGWindowListCopyWindowInfo (kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
  for (NSDictionary *w in list)
    if ([w[@"kCGWindowOwnerPID"] intValue] == pid && [w[@"kCGWindowLayer"] intValue] == 0)
      res = [w[@"kCGWindowNumber"] unsignedIntValue];
  return res;
}

static void
finish (int status)
{
  if (status != 3 && !CGPointEqualToPoint (start, CGPointZero))
    CGWarpMouseCursorPosition (start);
  CGAssociateMouseAndMouseCursorPosition (true);
  if (previous.processIdentifier != pid)
    {
      [previous activateWithOptions:0];
      AXUIElementRef app = AXUIElementCreateApplication (previous.processIdentifier);
      AXUIElementSetAttributeValue (app, kAXFrontmostAttribute, kCFBooleanTrue);
    }
  fflush (stdout);
  exit (status);
}

static void
pump (double t)
{
  [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:t]];
}

/* When this program made its last event, also in earlier runs */
static NSString *
stamp_path (void)
{
  return [NSProcessInfo.processInfo.arguments[0] stringByAppendingString:@".stamp"];
}

static void
post (CGEventType type, CGPoint p, double t)
{
  static bool down;
  CGEventSourceRef source = CGEventSourceCreate (kCGEventSourceStateHIDSystemState);
  CGEventRef e = CGEventCreate (NULL);
  CGPoint now = CGEventGetLocation (e);
  CFRelease (e);

  if (!CGPointEqualToPoint (expected, CGPointZero) && hypot (now.x - expected.x, now.y - expected.y) > 3)
    {
      if (down)
        {
          e = CGEventCreateMouseEvent (source, kCGEventLeftMouseUp, now, kCGMouseButtonLeft);
          CGEventPost (kCGHIDEventTap, e);
          CFRelease (e);
        }
      printf ("the mouse is in use\n");
      finish (3);
    }

  if (type == kCGEventLeftMouseDown || type == kCGEventLeftMouseUp)
    down = type == kCGEventLeftMouseDown;
  e = CGEventCreateMouseEvent (source, type, p, kCGMouseButtonLeft);
  CGEventSetIntegerValueField (e, kCGMouseEventClickState, 1);
  CGEventPost (kCGHIDEventTap, e);
  CFRelease (e);
  CFRelease (source);
  expected = p;
  [@(NSDate.date.timeIntervalSince1970).stringValue writeToFile:stamp_path () atomically:NO encoding:NSUTF8StringEncoding error:NULL];
  pump (t);
}

/* Stops if there was input in the last seconds that is not from here */
static void
check_idle (double limit)
{
  double idle = CGEventSourceSecondsSinceLastEventType (kCGEventSourceStateCombinedSessionState, kCGAnyInputEventType);
  double last = NSDate.date.timeIntervalSince1970 - idle;
  double ours = [NSString stringWithContentsOfFile:stamp_path () encoding:NSUTF8StringEncoding error:NULL].doubleValue;

  if (idle < limit && last > ours + 0.3)
    {
      printf ("somebody uses the mouse or the keyboard\n");
      finish (3);
    }
}

static CGWindowID
window_at (CGPoint p)
{
  return [NSWindow windowNumberAtPoint:NSMakePoint (p.x, NSScreen.screens[0].frame.size.height - p.y)
           belowWindowWithWindowNumber:0];
}

static bool
is_ours (CGWindowID n)
{
  return n && [info (n)[@"kCGWindowOwnerPID"] intValue] == pid;
}

static NSString *
cursor_name (void)
{
  NSData *data = NSCursor.currentSystemCursor.image.TIFFRepresentation;
  static NSDictionary<NSString *, NSData *> *known;

  if (!known)
    {
      NSMutableDictionary *d = [NSMutableDictionary dictionary];
      d[@"arrow"] = NSCursor.arrowCursor.image.TIFFRepresentation;
      d[@"text"] = NSCursor.IBeamCursor.image.TIFFRepresentation;
      if (@available (macOS 15.0, *))
        {
          NSDictionary *positions = @{ @"ns": @(NSCursorFrameResizePositionTop), @"ew": @(NSCursorFrameResizePositionLeft),
                                       @"nwse": @(NSCursorFrameResizePositionTopLeft), @"nesw": @(NSCursorFrameResizePositionTopRight) };
          for (NSString *k in positions)
            d[k] = [NSCursor frameResizeCursorFromPosition:[positions[k] unsignedIntegerValue]
                                              inDirections:NSCursorFrameResizeDirectionsAll].image.TIFFRepresentation;
        }
      known = d;
    }
  for (NSString *k in known)
    if ([known[k] isEqual:data])
      return k;
  return @"other";
}

static void
print_frame (CGRect r)
{
  printf (" %g,%g,%g,%g", r.origin.x, r.origin.y, r.size.width, r.size.height);
}

static AXUIElementRef
ax_window (NSString *command)
{
  AXUIElementRef app = AXUIElementCreateApplication (pid), res = NULL;
  CFArrayRef windows = NULL;
  CGRect f = frame ();

  AXUIElementCopyAttributeValue (app, kAXWindowsAttribute, (CFTypeRef *)&windows);
  for (id w in (__bridge NSArray *)windows)
    {
      AXValueRef v = NULL;
      CGPoint p = CGPointZero;
      CGSize s = CGSizeZero;
      CFTypeRef role = NULL;
      AXUIElementRef e = (__bridge AXUIElementRef)w;

      if (!AXUIElementCopyAttributeValue (e, kAXPositionAttribute, (CFTypeRef *)&v))
        AXValueGetValue (v, kAXValueCGPointType, &p);
      if (!AXUIElementCopyAttributeValue (e, kAXSizeAttribute, (CFTypeRef *)&v))
        AXValueGetValue (v, kAXValueCGSizeType, &s);
      AXUIElementCopyAttributeValue (e, kAXSubroleAttribute, &role);
      if ([command isEqual:@"axlist"])
        printf ("%s %g,%g,%g,%g\n", [(__bridge NSString *)role UTF8String], p.x, p.y, s.width, s.height);
      if (CGPointEqualToPoint (p, f.origin) && CGSizeEqualToSize (s, f.size))
        res = (AXUIElementRef)CFRetain (e);
    }
  return res;
}

static void
arrange (CGRect r)
{
  AXUIElementRef w = ax_window (nil);
  AXValueRef size = AXValueCreate (kAXValueCGSizeType, &r.size), position = AXValueCreate (kAXValueCGPointType, &r.origin);

  if (!w)
    {
      printf ("not found\n");
      return;
    }
  AXUIElementSetAttributeValue (w, kAXSizeAttribute, size);
  AXUIElementSetAttributeValue (w, kAXPositionAttribute, position);
  AXUIElementSetAttributeValue (w, kAXSizeAttribute, size);
  pump (0.4);
  printf ("ax");
  print_frame (frame ());
  printf ("\n");
}

static void
drag (NSString *command)
{
  NSArray<NSString *> *a = [command componentsSeparatedByString:@","];
  double out = a[1].doubleValue, along = a[2].doubleValue;
  double dx = a.count > 4 ? a[3].doubleValue : 0, dy = a.count > 4 ? a[4].doubleValue : 0;
  double height = NSScreen.screens[0].frame.size.height;
  CGRect f = frame (), old = f;
  CGPoint p = CGPointMake (CGRectGetMinX (f) + along, CGRectGetMinY (f) + along);
  int steps = 8, live = 0;

  if ([a[0] containsString:@"l"]) p.x = CGRectGetMinX (f) - out;
  if ([a[0] containsString:@"r"]) p.x = CGRectGetMaxX (f) - 1 + out;
  if ([a[0] containsString:@"t"]) p.y = CGRectGetMinY (f) - out + 1;
  if ([a[0] containsString:@"b"]) p.y = CGRectGetMaxY (f) - 1 + out;

  [backdrop setFrame:NSMakeRect (f.origin.x - 60, height - CGRectGetMaxY (f) - 60, f.size.width + 120, f.size.height + 120) display:YES];
  [backdrop orderWindow:NSWindowBelow relativeTo:last_window ()];
  pump (0.1);

  post (kCGEventMouseMoved, CGPointMake (p.x + 1, p.y), 0.04);
  post (kCGEventMouseMoved, p, 0.2);
  CGWindowID under = window_at (p);
  bool ours = is_ours (under);
  NSString *cursor = cursor_name ();

  if ((dx || dy) && ours)
    {
      /* Never on something else, whatever happened since */
      check_idle (IDLE);
      if (!is_ours (window_at (p)))
        {
          printf ("another window is in the way\n");
          finish (3);
        }
      post (kCGEventLeftMouseDown, p, 0.06);
      for (int i = 1; i <= steps; i++)
        {
          post (kCGEventLeftMouseDragged, CGPointMake (p.x + dx * i / steps, p.y + dy * i / steps), 0.03);
          CGRect now = frame ();
          live += !CGRectEqualToRect (now, old);
          old = now;
        }
      post (kCGEventLeftMouseUp, CGPointMake (p.x + dx, p.y + dy), 0.15);
    }

  printf ("%s %s %s", command.UTF8String, under == nr ? "window" : ours ? "border" : "other", cursor.UTF8String);
  print_frame (f);
  print_frame (frame ());
  printf (" %d\n", live);
}

static void
drag_inside (const char *command)
{
  double x, y, x2, y2, height = NSScreen.screens[0].frame.size.height;
  CGRect f = frame ();
  int steps = 24;

  if (sscanf (command, "move,%lf,%lf,%lf,%lf", &x, &y, &x2, &y2) != 4)
    return;
  CGPoint p = CGPointMake (f.origin.x + x, f.origin.y + y), end = CGPointMake (f.origin.x + x2, f.origin.y + y2);
  CGRect all = CGRectInset (CGRectUnion (f, CGRectMake (end.x, end.y, 1, 1)), -60, -60);

  [backdrop setFrame:NSMakeRect (all.origin.x, height - CGRectGetMaxY (all), all.size.width, all.size.height) display:YES];
  [backdrop orderWindow:NSWindowBelow relativeTo:last_window ()];
  pump (0.1);
  post (kCGEventMouseMoved, CGPointMake (p.x + 1, p.y), 0.04);
  post (kCGEventMouseMoved, p, 0.1);
  check_idle (IDLE);
  if (window_at (p) != nr)
    {
      printf ("another window is in the way\n");
      finish (3);
    }
  post (kCGEventLeftMouseDown, p, 0.06);
  for (int i = 1; i <= steps; i++)
    post (kCGEventLeftMouseDragged, CGPointMake (p.x + (end.x - p.x) * i / steps, p.y + (end.y - p.y) * i / steps), 0.016);
  pump (0.3);
  post (kCGEventLeftMouseUp, end, 0.4);
}

int
main (int argc, char **argv)
{
  @autoreleasepool {
    nr = argc > 2 ? atoi (argv[1]) : 0;
    pid = [info (nr)[@"kCGWindowOwnerPID"] intValue];
    if (!pid)
      return 1;
    if (!CGPreflightPostEventAccess () || !AXIsProcessTrusted ())
      return 2;

    check_idle (IDLE);
    CGEventRef e = CGEventCreate (NULL);
    start = CGEventGetLocation (e);
    CFRelease (e);

    [NSApplication sharedApplication].activationPolicy = NSApplicationActivationPolicyAccessory;
    backdrop = [[NSWindow alloc] initWithContentRect:NSMakeRect (0, 0, 9, 9) styleMask:NSWindowStyleMaskBorderless
                                             backing:NSBackingStoreBuffered defer:NO];
    backdrop.backgroundColor = NSColor.grayColor;

    /* To the front, like it would be if somebody resizes it */
    previous = NSWorkspace.sharedWorkspace.frontmostApplication;
    AXUIElementRef app = AXUIElementCreateApplication (pid), window = ax_window (nil);
    AXUIElementSetAttributeValue (app, kAXFrontmostAttribute, kCFBooleanTrue);
    if (window)
      AXUIElementPerformAction (window, kAXRaiseAction);
    pump (0.3);

    for (int i = 2; i < argc; i++)
      {
        NSString *command = @(argv[i]);
        if ([command isEqual:@"axlist"])
          ax_window (command);
        else if ([command hasPrefix:@"move,"])
          drag_inside (argv[i]);
        else if ([command hasPrefix:@"ax,"])
          {
            double x, y, w, h;
            if (sscanf (argv[i], "ax,%lf,%lf,%lf,%lf", &x, &y, &w, &h) == 4)
              arrange (CGRectMake (x, y, w, h));
          }
        else
          drag (command);
      }
    finish (0);
  }
}
