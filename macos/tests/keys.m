/* Presses all keys with all keyboard layouts that come with macOS, and compares
 * what shortcuts and VTE do with the same characters of the U.S. layout.
 *
 *   keys [-v] [LAYOUT...]   -v shows each key that is wrong
 *   keys -u                 what they do with the U.S. layout
 *
 * No window is shown, and the keyboard layout that is in use is not changed.
 */

#import <Carbon/Carbon.h>
#import <Cocoa/Cocoa.h>
#include <dlfcn.h>
#include <gtk/gtk.h>
#include <vte/vte.h>

extern void gdk_quartz_set_option_is_alt (gboolean left, gboolean right);

#define OPTION_GROUP 4 /* GDK_QUARTZ_OPTION_GROUP */
#define N_KEYS 51 /* letters, digits, symbols */
#define CTRL GDK_CONTROL_MASK
#define SHIFT GDK_SHIFT_MASK
#define ALT GDK_MOD1_MASK
#define CMD GDK_MOD2_MASK

static GtkWidget *window, *entry, *terminal;
static GString *result;
static gboolean verbose;

static gboolean
accel (GtkAccelGroup *group, GObject *object, guint keyval, GdkModifierType mods, char *name)
{
  g_string_append_printf (result, "%s;", name);
  return TRUE;
}

static void
clipboard (GtkEntry *e, char *name)
{
  g_string_append_printf (result, "%s;", name);
  g_signal_stop_emission_by_name (e, name);
}

static void
move_cursor (GtkEntry *e, GtkMovementStep step, int count, gboolean select)
{
  g_string_append_printf (result, "move-%d-%d-%d;", step, count, select);
  g_signal_stop_emission_by_name (e, "move-cursor");
}

static void
commit (VteTerminal *t, char *text, guint size)
{
  g_string_append (result, "sends");
  for (guint i = 0; i < size; i++)
    g_string_append_printf (result, " %02x", (guchar) text[i]);
  g_string_append_c (result, ';');
}

static void
add_accel (GtkAccelGroup *group, const char *name)
{
  guint key;
  GdkModifierType mods;
  gtk_accelerator_parse (name, &key, &mods);
  g_assert (key);
  gtk_accel_group_connect (group, key, mods, 0, g_cclosure_new (G_CALLBACK (accel), g_strdup (name), NULL));
}

static GdkEvent *
key_event (guint key, GdkModifierType state, gboolean option)
{
  GdkEvent *e = gdk_event_new (GDK_KEY_PRESS);
  GdkKeymap *keymap = gdk_keymap_get_for_display (gdk_display_get_default ());
  e->key.window = g_object_ref (gtk_widget_get_window (terminal));
  e->key.state = state;
  e->key.hardware_keycode = key;
  gdk_event_set_device (e, gdk_seat_get_keyboard (gdk_display_get_default_seat (gdk_display_get_default ())));
  e->key.group = option ? OPTION_GROUP : 0;
  gdk_keymap_translate_keyboard_state (keymap, key, state, e->key.group, &e->key.keyval, NULL, NULL, NULL);
  gdk_keymap_add_virtual_modifiers (keymap, &e->key.state);
  return e;
}

/* What each of these does with the key */
enum { SHORTCUT, TEXT_FIELD, PROGRAM, N_TARGETS };
static const char *target_names[] = { "shortcut", "text field", "program" };

static char *
press (int target, guint key, GdkModifierType state, gboolean option)
{
  GdkEvent *e = key_event (key, state, option);
  g_string_truncate (result, 0);
  if (target == SHORTCUT)
    gtk_window_activate_key (GTK_WINDOW (window), &e->key);
  else if (target == TEXT_FIELD)
    gtk_bindings_activate_event (G_OBJECT (entry), &e->key);
  else
    gtk_widget_event (terminal, e);
  gdk_event_free (e);
  return g_strdup (result->str);
}

#define SEVERAL 0x10ffff
#define DEAD 0x10fffe

/* The character that a key has, 0 if it has none */
static gunichar
character (const UCKeyboardLayout *layout, guint key, gboolean shift, gboolean option)
{
  UInt32 state = 0;
  UniChar chars[4] = { 0 };
  UniCharCount n = 0;
  if (UCKeyTranslate (layout, key, kUCKeyActionDisplay, (shift ? shiftKey >> 8 : 0) | (option ? optionKey >> 8 : 0), LMGetKbdType (), 0,
                      &state, 4, &n, chars) != noErr || !n || (!state && chars[0] < 0x20))
    return 0;
  if (state)
    return DEAD;
  if (n == 2 && CFStringIsSurrogateHighCharacter (chars[0]))
    return CFStringGetLongCharacterForSurrogatePair (chars[0], chars[1]);
  if (n > 1)
    return SEVERAL;
  return chars[0];
}

static gboolean
own_letter (gunichar ch)
{
  return ch < 128 && g_ascii_isalpha (ch);
}

/* VTE only knows others, like Control-2 and Control-/, if the key has that
 * character itself, also on Ubuntu */
static char *
control_character (gunichar latin)
{
  return g_strdup_printf ("sends %02x;", latin >= 0x40 ? latin & ~0x60 : latin);
}

static const UCKeyboardLayout *
layout_data (NSString *name)
{
  NSDictionary *filter = @{ (id) kTISPropertyInputSourceID: name };
  NSArray *list = CFBridgingRelease (TISCreateInputSourceList ((CFDictionaryRef) filter, TRUE));
  CFDataRef data = [list count] ? TISGetInputSourceProperty ((TISInputSourceRef) list[0], kTISPropertyUnicodeKeyLayoutData) : NULL;
  return data ? (const UCKeyboardLayout *) CFDataGetBytePtr ((CFDataRef) CFRetain (data)) : NULL;
}

static const struct { GdkModifierType mods; const char *name; } combinations[] = {
  { CTRL, "Ctrl" }, { CTRL | SHIFT, "Ctrl+Shift" }, { ALT, "Alt" }, { ALT | SHIFT, "Alt+Shift" },
  { CMD, "Cmd" }, { CMD | SHIFT, "Cmd+Shift" },
};

int
main (int argc, char **argv)
{
  gboolean (*set_layout) (const char *) = dlsym (RTLD_DEFAULT, "gt_test_set_layout");
  int failed_layouts = 0, layouts = 0, non_latin = 0, checks = 0, wrong[N_TARGETS] = { 0 };
  GHashTable *us[N_TARGETS][G_N_ELEMENTS (combinations)];

  gtk_init (&argc, &argv);
  g_assert (set_layout);
  gdk_quartz_set_option_is_alt (TRUE, TRUE);
  result = g_string_new (NULL);

  window = gtk_window_new (GTK_WINDOW_TOPLEVEL);
  GtkAccelGroup *group = gtk_accel_group_new ();
  gtk_window_add_accel_group (GTK_WINDOW (window), group);
  for (char c = 'a'; c <= 'z'; c++) {
    char name[40];
    for (int i = 0; i < 6; i++) {
      static const char *mods[] = { "<Alt>", "<Control>", "<Control><Shift>", "<Alt><Shift>", "<Meta>", "<Meta><Shift>" };
      g_snprintf (name, sizeof name, "%s%c", mods[i], c);
      add_accel (group, name);
    }
  }
  for (const char *c = "0123456789"; *c; c++)
    for (int i = 0; i < 3; i++) {
      static const char *mods[] = { "<Control>", "<Alt>", "<Meta>" };
      char name[40];
      g_snprintf (name, sizeof name, "%s%c", mods[i], *c);
      add_accel (group, name);
    }
  static const char *others[] = {
    "<Control>plus", "<Control>minus", "<Meta>plus", "<Meta>minus", "<Meta>comma", "<Control>bracketleft",
    "<Control>backslash", "<Meta>question", "<Control>slash", "<Control>grave"
  };
  for (int i = 0; i < G_N_ELEMENTS (others); i++)
    add_accel (group, others[i]);

  entry = gtk_entry_new ();
  g_object_ref_sink (entry);
  g_signal_connect (entry, "copy-clipboard", G_CALLBACK (clipboard), "copy-clipboard");
  g_signal_connect (entry, "cut-clipboard", G_CALLBACK (clipboard), "cut-clipboard");
  g_signal_connect (entry, "paste-clipboard", G_CALLBACK (clipboard), "paste-clipboard");
  g_signal_connect (entry, "insert-emoji", G_CALLBACK (clipboard), "insert-emoji");
  g_signal_connect (entry, "move-cursor", G_CALLBACK (move_cursor), NULL);

  GtkWidget *offscreen = gtk_offscreen_window_new ();
  terminal = vte_terminal_new ();
  g_signal_connect (terminal, "commit", G_CALLBACK (commit), NULL);
  gtk_container_add (GTK_CONTAINER (offscreen), terminal);
  gtk_widget_show_all (offscreen);

  /* What each character does */
  const UCKeyboardLayout *us_layout = layout_data (@"com.apple.keylayout.US");
  g_assert (set_layout ("US"));
  for (int t = 0; t < N_TARGETS; t++)
    for (int c = 0; c < G_N_ELEMENTS (combinations); c++) {
      us[t][c] = g_hash_table_new (NULL, NULL);
      for (int shift = 0; shift < 2; shift++)
        for (int key = 0; key < N_KEYS; key++) {
          gunichar ch = character (us_layout, key, shift, FALSE);
          GdkModifierType mods = (combinations[c].mods & ~SHIFT) | (shift ? SHIFT : 0);
          if (ch)
            g_hash_table_insert (us[t][c], GUINT_TO_POINTER (ch), press (t, key, mods, FALSE));
        }
    }
  if (argc > 1 && !strcmp (argv[1], "-u")) {
    GHashTableIter iter;
    gpointer key, value;
    for (int t = 0; t < N_TARGETS; t++)
      for (int c = 0; c < G_N_ELEMENTS (combinations); c += 2) {
        g_hash_table_iter_init (&iter, us[t][c]);
        while (g_hash_table_iter_next (&iter, &key, &value))
          if (*(char *) value)
            g_print ("US %s %s+%c: %s\n", target_names[t], combinations[c].name, GPOINTER_TO_UINT (key), (char *) value);
      }
    return 0;
  }

  NSMutableArray *names = [NSMutableArray array];
  int first = 1;
  if (argc > 1 && !strcmp (argv[1], "-v")) {
    verbose = TRUE;
    first = 2;
  }
  for (int i = first; i < argc; i++)
    [names addObject:@(argv[i])];
  if (![names count])
    for (id s in CFBridgingRelease (TISCreateInputSourceList ((CFDictionaryRef) @{ (id) kTISPropertyInputSourceType: (id) kTISTypeKeyboardLayout }, TRUE))) {
      NSString *source = TISGetInputSourceProperty ((TISInputSourceRef) s, kTISPropertyInputSourceID);
      if ([source hasPrefix:@"com.apple.keylayout."] && ![names containsObject:[source substringFromIndex:20]])
        [names addObject:[source substringFromIndex:20]];
    }

  for (NSString *name in names) {
    const UCKeyboardLayout *layout = layout_data ([@"com.apple.keylayout." stringByAppendingString:name]);
    int bad[N_TARGETS] = { 0 }, letters = 0;
    GString *list = g_string_new (NULL);
    gboolean own[128] = { FALSE };

    if (!layout || !set_layout ([name UTF8String])) {
      g_print ("%s: not found\n", [name UTF8String]);
      return 2;
    }
    layouts++;
    for (int key = 0; key < N_KEYS; key++)
      for (int shift = 0; shift < 2; shift++) {
        gunichar ch = character (layout, key, shift, FALSE);
        if (ch < 128)
          own[ch] = TRUE;
      }
    for (int c = 'a'; c <= 'z'; c++)
      letters += own[c];
    if (letters < 26)
      non_latin++;

    for (int c = 0; c < G_N_ELEMENTS (combinations); c++)
      for (int key = 0; key < N_KEYS; key++) {
        gboolean shift = (combinations[c].mods & SHIFT) != 0;
        gunichar ch = character (layout, key, shift, FALSE), latin = character (us_layout, key, shift, FALSE);
        if (!latin || latin >= 128 || (key == 10 && !ch))
          continue; /* Return and Tab, or only on ISO keyboards */
        for (int t = 0; t < N_TARGETS; t++) {
          if (t == PROGRAM && combinations[c].mods & CMD)
            continue; /* only for shortcuts */
          g_autofree char *is = press (t, key, combinations[c].mods, FALSE), *esc = NULL;
          const char *should = NULL;

          /* A key without a character for Shift has the same as without it */
          if (!ch && shift && (t == PROGRAM || own_letter (character (layout, key, FALSE, FALSE))))
            ch = character (layout, key, FALSE, FALSE);

          if (t == PROGRAM && combinations[c].mods & ALT && (ch == SEVERAL || ch == DEAD))
            continue;
          if (t == PROGRAM && combinations[c].mods & ALT && ch >= 128) {
            /* Escape and the letter as it is, also on Ubuntu */
            char buf[7] = "";
            GString *str = g_string_new ("sends 1b;sends");
            g_unichar_to_utf8 (ch, buf);
            for (char *b = buf; *b; b++)
              g_string_append_printf (str, " %02x", (guchar) *b);
            g_string_append_c (str, ';');
            should = esc = g_string_free (str, FALSE);
          } else {
            /* What the character of the key does. If that is nothing, what its Latin
             * letter does, unless that is on another key of this layout */
            if (shift && ch && ch < 128 && (!character (layout, key, FALSE, FALSE) || ch == character (layout, key, FALSE, FALSE))) {
              if (!g_ascii_isalpha (ch))
                continue; /* Shift doesn't change it, so it counts for shortcuts */
              ch = g_ascii_toupper (ch);
            }
            if (t != PROGRAM && shift && !g_ascii_isalpha (latin) && (!ch || ch >= 128) &&
                character (layout, key, FALSE, FALSE) >= 128 &&
                (!ch || ch == character (layout, key, FALSE, FALSE)))
              continue; /* the same */
            if (ch && ch < 128)
              should = g_hash_table_lookup (us[t][c], GUINT_TO_POINTER (ch));
            else if (!ch && (t == PROGRAM ? combinations[c].mods & ALT : own[latin]))
              continue; /* no other key to confuse it with */
            if (letters < 26 && (t == PROGRAM ? !ch || ch >= 128 : !(should && *should) && !own[latin]))
              should = t == PROGRAM && ch && !(combinations[c].mods & ALT) ? (esc = control_character (latin)) :
                g_hash_table_lookup (us[t][c], GUINT_TO_POINTER (latin));
            else if (t == PROGRAM && (!ch || ch >= 128))
              continue; /* like é: the same as without Control */
          }
          /* Caps Lock changes the letters that are typed, but no shortcuts */
          if (!(t == PROGRAM && combinations[c].mods & ALT)) {
            g_autofree char *caps = press (t, key, combinations[c].mods | GDK_LOCK_MASK, FALSE);
            if (strcmp (caps, is) != 0) {
              bad[t]++;
              g_string_append_printf (list, "    %s, %s+key %d (%c): %s with Caps Lock, not %s\n", target_names[t],
                                      combinations[c].name, key, latin, *caps ? caps : "nothing", *is ? is : "nothing");
            }
          }

          checks++;
          if (g_strcmp0 (is, should ? should : "") != 0) {
            bad[t]++;
            char own_utf8[7] = "";
            g_unichar_to_utf8 (ch, own_utf8);
            g_string_append_printf (list, "    %s, %s+key %d \"%s\" (%c): %s, not %s\n", target_names[t], combinations[c].name,
                                    key, own_utf8, latin ? latin : ' ', *is ? is : "nothing", should && *should ? should : "nothing");
          }
        }
      }
    /* Many layouts have brackets and other symbols with Option. A Latin letter
     * of the key doesn't matter then. */
    for (int key = 0; key < N_KEYS; key++)
      for (int shift = 0; shift < 2; shift++) {
        gunichar ch = character (layout, key, shift, TRUE);
        if (ch <= 0x20 || ch >= 128 || g_ascii_isalpha (ch))
          continue;
        for (int t = 0; t < N_TARGETS; t += PROGRAM) {
          g_autofree char *is = press (t, key, CTRL | (shift ? SHIFT : 0), TRUE);
          const char *should = g_hash_table_lookup (us[t][0], GUINT_TO_POINTER (ch));
          if (t == SHORTCUT && (!(should && *should) || (shift && ch == character (layout, key, FALSE, TRUE))))
            continue;
          checks++;
          if (g_strcmp0 (is, should ? should : "") != 0) {
            bad[t]++;
            g_string_append_printf (list, "    %s, Ctrl+Option%s+key %d \"%c\": %s, not %s\n", target_names[t],
                                    shift ? "+Shift" : "", key, ch, *is ? is : "nothing", should ? should : "nothing");
          }
        }
      }

    if (bad[0] + bad[1] + bad[2]) {
      failed_layouts++;
      for (int t = 0; t < N_TARGETS; t++)
        wrong[t] += bad[t];
      g_print ("%s (%d Latin letters): %d shortcuts, %d text field, %d program\n%s", [name UTF8String], letters,
               bad[0], bad[1], bad[2], verbose ? list->str : "");
    }
    g_string_free (list, TRUE);
  }
  g_print ("%d layouts, %d without all Latin letters, %d checks; wrong in %d layouts: %d shortcuts, %d text field, %d program\n",
           layouts, non_latin, checks, failed_layouts, wrong[0], wrong[1], wrong[2]);
  return failed_layouts ? 1 : 0;
}
