/*
 * Copyright © 2020-2021 Purism SPC
 * Copyright © 2026 tato-b
 *
 * The behavior and most of the calculations are from AdwTabBox and AdwTab in
 * libadwaita 1.9.0, and what GTK 3 needs is from HdyTabBox and HdyTab in
 * libhandy 1.8.3, both by Alice Mikhaylenko and licensed under the GNU Lesser
 * General Public License, version 2.1 or later.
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

/* Rounded tabs that slide, like those of AdwTabBar. The pages stay in the
 * GtkNotebook, this follows its signals and moves its pages.
 *
 * Differences to AdwTabBar are in UI-PARITY.md. The largest one in the code is
 * that a tab that is dragged out of the bar isn't a drag of the system. All
 * windows are in this process, so the box that got the button press handles it,
 * and the page stays in its window until it is dropped elsewhere.
 */

#include <config.h>

#include "terminal-tab-bar.hh"

#include <glib/gi18n.h>

#include <algorithm>
#include <cmath>
#include <functional>
#include <memory>
#include <vector>

#include "terminal-app.hh"
#include "terminal-intl.hh"
#include "terminal-libgsystem.hh"
#include "terminal-macos.hh"
#include "terminal-notebook.hh"
#include "terminal-screen-container.hh"
#include "terminal-screen.hh"
#include "terminal-window.hh"

/* Durations in ms, sizes in px, from adw-tab-box.c and adw-tab.c */
static constexpr int SPACING = 5;
static constexpr int BASE_WIDTH = 118;
static constexpr int DND_THRESHOLD_MULTIPLIER = 4;
static constexpr guint DROP_SWITCH_TIMEOUT = 500;
static constexpr double AUTOSCROLL_SPEED = 2.5;
static constexpr guint OPEN_DURATION = 200;
static constexpr guint CLOSE_DURATION = 200;
static constexpr guint FOCUS_DURATION = 200;
static constexpr guint SCROLL_DURATION = 200;
static constexpr guint RESIZE_DURATION = 200;
static constexpr guint REORDER_DURATION = 250;
static constexpr guint ICON_RESIZE_DURATION = 200;
static constexpr guint CLOSE_BUTTON_DURATION = 150;
static constexpr guint SEPARATOR_DURATION = 150;
static constexpr double FADE_OFFSET = 6;
static constexpr double FADE_WIDTH = 36;
static constexpr double TITLE_FADE_WIDTH = 18;

/* Around the tab while it is outside of a bar, for its shadow */
static constexpr int ICON_MARGIN = 25;

/* Animations */

enum class Ease { EASE, EASE_IN_OUT };

static double
bezier (double t, double a, double b)
{
  auto const u = 1 - t;
  return 3 * u * u * t * a + 3 * u * t * t * b + t * t * t;
}

/* cubic-bezier() as in CSS */
static double
ease (Ease type, double x)
{
  double const *p;
  static constexpr double params[][4] = { { 0.25, 0.1, 0.25, 1 }, { 0.42, 0, 0.58, 1 } };
  p = params[int (type)];

  if (x <= 0 || x >= 1)
    return x <= 0 ? 0 : 1;
  double low = 0, high = 1;
  for (auto i = 0; i < 30; ++i) {
    auto const t = (low + high) / 2;
    if (x < bezier (t, p[0], p[2]))
      high = t;
    else
      low = t;
  }
  return bezier ((low + high) / 2, p[1], p[3]);
}

class Animation : public std::enable_shared_from_this<Animation>
{
public:
  using Pointer = std::shared_ptr<Animation>;

  Animation (GtkWidget *widget, double from, double to, guint duration,
             std::function<void(double)> value, std::function<void()> done = {},
             Ease type = Ease::EASE)
    : m_widget (widget), m_from (from), m_to (to), m_duration (duration),
      m_value (std::move (value)), m_done (std::move (done)), m_type (type)
  {
  }

  ~Animation () { stop (); }

  Animation (Animation const&) = delete;
  Animation& operator= (Animation const&) = delete;

  /* What the animation is assigned to must be set before, since this may finish at once */
  void play ()
  {
    gboolean enabled = true;
    g_object_get (gtk_widget_get_settings (m_widget), "gtk-enable-animations", &enabled, nullptr);
    if (!enabled || !gtk_widget_get_mapped (m_widget)) {
      skip ();
      return;
    }
    m_start = gdk_frame_clock_get_frame_time (gtk_widget_get_frame_clock (m_widget));
    m_tick = gtk_widget_add_tick_callback (m_widget, tick_cb, this, nullptr);
    m_value (m_from);
  }

  /* Goes to the end */
  void skip ()
  {
    auto const self = shared_from_this ();
    if (m_finished)
      return;
    m_finished = true;
    stop ();
    m_value (m_to);
    if (m_done)
      m_done ();
  }

private:
  void stop ()
  {
    if (m_tick)
      gtk_widget_remove_tick_callback (m_widget, m_tick);
    m_tick = 0;
  }

  static gboolean tick_cb (GtkWidget *widget, GdkFrameClock *clock, void *data)
  {
    auto const self = static_cast<Animation*> (data)->shared_from_this ();
    auto const x = double (gdk_frame_clock_get_frame_time (clock) - self->m_start) / 1000 / self->m_duration;
    if (x >= 1)
      self->skip ();
    else
      self->m_value (self->m_from + (self->m_to - self->m_from) * ease (self->m_type, x));
    return G_SOURCE_CONTINUE; // skip() has removed it
  }

  GtkWidget *m_widget;
  double m_from, m_to;
  guint m_duration;
  std::function<void(double)> m_value;
  std::function<void()> m_done;
  Ease m_type;
  gint64 m_start{0};
  guint m_tick{0};
  bool m_finished{false};
};

static bool
is_rtl (GtkWidget *widget)
{
  return gtk_widget_get_direction (widget) == GTK_TEXT_DIR_RTL;
}

/* Border and padding from CSS */
static GtkBorder
get_insets (GtkWidget *widget)
{
  GtkBorder border, padding;
  auto const context = gtk_widget_get_style_context (widget);
  auto const state = gtk_widget_get_state_flags (widget);
  gtk_style_context_get_border (context, state, &border);
  gtk_style_context_get_padding (context, state, &padding);
  return { gint16 (border.left + padding.left), gint16 (border.right + padding.right),
           gint16 (border.top + padding.top), gint16 (border.bottom + padding.bottom) };
}

static int
get_min_height (GtkWidget *widget)
{
  int height = 0;
  gtk_style_context_get (gtk_widget_get_style_context (widget), gtk_widget_get_state_flags (widget),
                         "min-height", &height, nullptr);
  return height;
}

/* Lets what was drawn since cairo_push_group() vanish between two positions */
static void
fade_out (cairo_t *cr, double transparent, double opaque, double end, double height, double opacity = 1)
{
  cairo_save (cr);
  auto const pattern = cairo_pattern_create_linear (transparent, 0, opaque, 0);
  cairo_pattern_add_color_stop_rgba (pattern, 0, 1, 1, 1, opacity);
  cairo_pattern_add_color_stop_rgba (pattern, 1, 1, 1, 1, 0);
  cairo_set_source (cr, pattern);
  cairo_set_operator (cr, CAIRO_OPERATOR_DEST_OUT);
  cairo_rectangle (cr, std::min (end, opaque), 0, std::abs (end - opaque), height);
  cairo_fill (cr);
  cairo_pattern_destroy (pattern);
  cairo_restore (cr);
}

/* TerminalTab, one tab */

#define TERMINAL_TYPE_TAB (terminal_tab_get_type ())
G_DECLARE_FINAL_TYPE (TerminalTab, terminal_tab, TERMINAL, TAB, GtkContainer)

struct _TerminalTab {
  GtkContainer parent_instance;

  TerminalScreen *screen;
  GtkWidget *icon;
  GtkWidget *title;
  GtkWidget *close_button;

  Animation::Pointer *close_animation;
  double close_opacity;

  guint selected : 1;
  guint dragging : 1;
  guint hovering : 1;
  guint pressed : 1;
  guint fully_visible : 1;
  guint show_close : 1;
  guint close_overlap : 1;
  guint title_rtl : 1;
};

enum { TAB_CLOSE, N_TAB_SIGNALS };
static guint tab_signals[N_TAB_SIGNALS];

G_DEFINE_TYPE (TerminalTab, terminal_tab, GTK_TYPE_CONTAINER)

static constexpr auto SEPARATOR_MASK = GtkStateFlags (GTK_STATE_FLAG_PRELIGHT | GTK_STATE_FLAG_ACTIVE |
                                                      GTK_STATE_FLAG_CHECKED);

static void
tab_update_state (TerminalTab *tab)
{
  auto const widget = GTK_WIDGET (tab);
  auto state = guint (gtk_widget_get_state_flags (widget)) & ~SEPARATOR_MASK;
  if (tab->hovering)
    state |= GTK_STATE_FLAG_PRELIGHT;
  if (tab->pressed)
    state |= GTK_STATE_FLAG_ACTIVE;
  if (tab->selected || tab->dragging)
    state |= GTK_STATE_FLAG_CHECKED;
  // Not of the button, which has its own
  if (state != gtk_widget_get_state_flags (widget))
    gtk_widget_set_state_flags (widget, GtkStateFlags (state), true);

  bool const show_close = (tab->hovering && tab->fully_visible) || tab->selected || tab->dragging;
  if (tab->show_close == show_close)
    return;
  tab->show_close = show_close;

  tab->close_animation->reset ();
  *tab->close_animation = std::make_shared<Animation> (
    widget, tab->close_opacity, show_close ? 1 : 0, CLOSE_BUTTON_DURATION,
    [tab] (double value) {
      tab->close_opacity = value;
      gtk_widget_set_opacity (tab->close_button, value);
      // Else it would get clicks. This isn't free if nothing changes
      if (gtk_widget_get_child_visible (tab->close_button) != (value > 0))
        gtk_widget_set_child_visible (tab->close_button, value > 0);
      gtk_widget_queue_draw (GTK_WIDGET (tab));
    }, std::function<void()> {}, Ease::EASE_IN_OUT);
  (*tab->close_animation)->play ();
}

static void
tab_set_selected (TerminalTab *tab, bool selected)
{
  tab->selected = selected;
  tab_update_state (tab);
}

static void
tab_set_dragging (TerminalTab *tab, bool dragging)
{
  tab->dragging = dragging;
  tab_update_state (tab);
}

static void
tab_sync_title (TerminalTab *tab)
{
  auto const title = terminal_screen_get_title (tab->screen);
  auto const text = title && title[0] ? title : _("Terminal");
  gtk_label_set_text (GTK_LABEL (tab->title), text);
  gtk_widget_set_tooltip_text (GTK_WIDGET (tab), title);

G_GNUC_BEGIN_IGNORE_DEPRECATIONS
  auto const direction = pango_find_base_dir (text, -1);
G_GNUC_END_IGNORE_DEPRECATIONS
  tab->title_rtl = direction == PANGO_DIRECTION_NEUTRAL ? is_rtl (GTK_WIDGET (tab)) : direction == PANGO_DIRECTION_RTL;
  gtk_widget_queue_allocate (GTK_WIDGET (tab));
}

static void
tab_sync_icon (TerminalTab *tab)
{
  auto const icon = terminal_screen_get_icon (tab->screen);
  gtk_image_set_from_gicon (GTK_IMAGE (tab->icon), icon, GTK_ICON_SIZE_MENU);
  gtk_widget_set_visible (tab->icon, icon != nullptr);
}

/* Without a screen it keeps showing the last one, while it gets closed */
static void
tab_set_screen (TerminalTab *tab, TerminalScreen *screen)
{
  if (tab->screen == screen)
    return;
  if (tab->screen) {
    g_signal_handlers_disconnect_by_data (tab->screen, tab);
    g_clear_object (&tab->screen);
  }
  if (!screen)
    return;
  tab->screen = TERMINAL_SCREEN (g_object_ref (screen));
  g_signal_connect_swapped (screen, "notify::title", G_CALLBACK (tab_sync_title), tab);
  g_signal_connect_swapped (screen, "notify::icon", G_CALLBACK (tab_sync_icon), tab);
  tab_sync_title (tab);
  tab_sync_icon (tab);
}

static void
tab_close_clicked_cb (TerminalTab *tab)
{
  g_signal_emit (tab, tab_signals[TAB_CLOSE], 0);
}

static void
terminal_tab_init (TerminalTab *tab)
{
  auto const widget = GTK_WIDGET (tab);
  gtk_widget_set_has_window (widget, false);
  tab->close_animation = new Animation::Pointer;

  tab->icon = gtk_image_new ();
  gtk_image_set_pixel_size (GTK_IMAGE (tab->icon), 16);
  gtk_widget_set_margin_start (tab->icon, 4);
  gtk_widget_set_margin_end (tab->icon, 2);
  gtk_widget_set_no_show_all (tab->icon, true);
  gtk_widget_set_parent (tab->icon, widget);

  tab->title = gtk_label_new (nullptr);
  gtk_label_set_single_line_mode (GTK_LABEL (tab->title), true);
  gtk_widget_set_margin_start (tab->title, 4);
  gtk_widget_set_margin_end (tab->title, 4);
  gtk_widget_show (tab->title);
  gtk_widget_set_parent (tab->title, widget);

  tab->close_button = gtk_button_new_from_icon_name ("window-close-symbolic", GTK_ICON_SIZE_MENU);
  gtk_style_context_add_class (gtk_widget_get_style_context (tab->close_button), "tab-close-button");
  gtk_widget_set_tooltip_text (tab->close_button, _("Close tab"));
  gtk_widget_set_can_focus (tab->close_button, false);
  gtk_widget_set_focus_on_click (tab->close_button, false);
  gtk_widget_set_valign (tab->close_button, GTK_ALIGN_CENTER);
  gtk_widget_set_opacity (tab->close_button, 0);
  gtk_widget_set_child_visible (tab->close_button, false);
  gtk_widget_show_all (tab->close_button);
  gtk_widget_set_parent (tab->close_button, widget);
  g_signal_connect_swapped (tab->close_button, "clicked", G_CALLBACK (tab_close_clicked_cb), tab);
}

static void
terminal_tab_destroy (GtkWidget *widget)
{
  auto const tab = TERMINAL_TAB (widget);
  tab->close_animation->reset ();
  tab_set_screen (tab, nullptr);
  g_clear_pointer (&tab->icon, gtk_widget_unparent);
  g_clear_pointer (&tab->title, gtk_widget_unparent);
  g_clear_pointer (&tab->close_button, gtk_widget_unparent);
  GTK_WIDGET_CLASS (terminal_tab_parent_class)->destroy (widget);
}

static void
terminal_tab_finalize (GObject *object)
{
  delete TERMINAL_TAB (object)->close_animation;
  G_OBJECT_CLASS (terminal_tab_parent_class)->finalize (object);
}

static void
terminal_tab_forall (GtkContainer *container, gboolean internals, GtkCallback callback, void *data)
{
  auto const tab = TERMINAL_TAB (container);
  if (!internals)
    return;
  for (auto const child : { tab->icon, tab->title, tab->close_button }) {
    if (child)
      callback (child, data);
  }
}

static void
terminal_tab_remove (GtkContainer *container, GtkWidget *child)
{
}

static void
terminal_tab_get_preferred_width (GtkWidget *widget, int *minimum, int *natural)
{
  auto const insets = get_insets (widget);
  *minimum = *natural = BASE_WIDTH + insets.left + insets.right;
}

static void
terminal_tab_get_preferred_height (GtkWidget *widget, int *minimum, int *natural)
{
  auto const tab = TERMINAL_TAB (widget);
  auto const insets = get_insets (widget);
  auto height = get_min_height (widget);
  for (auto const child : { tab->icon, tab->title, tab->close_button }) {
    int child_height;
    gtk_widget_get_preferred_height (child, nullptr, &child_height);
    height = std::max (height, child_height);
  }
  *minimum = *natural = height + insets.top + insets.bottom;
}

static void
terminal_tab_size_allocate (GtkWidget *widget, GtkAllocation *allocation)
{
  auto const tab = TERMINAL_TAB (widget);
  gtk_widget_set_allocation (widget, allocation);

  auto const insets = get_insets (widget);
  auto const width = std::max (0, allocation->width - insets.left - insets.right);
  auto const height = std::max (0, allocation->height - insets.top - insets.bottom);
  auto const rtl = is_rtl (widget);

  auto const measure = [] (GtkWidget *child) {
    int child_width = 0;
    if (gtk_widget_get_visible (child))
      gtk_widget_get_preferred_width (child, nullptr, &child_width);
    return child_width;
  };
  auto const allocate = [&] (GtkWidget *child, int x, int child_width) {
    GtkAllocation a { allocation->x + insets.left + (rtl ? width - child_width - x : x),
                      allocation->y + insets.top, child_width, height };
    if (gtk_widget_get_visible (child))
      gtk_widget_size_allocate (child, &a);
  };

  auto const icon_width = measure (tab->icon);
  auto const title_width = measure (tab->title);
  auto const close_width = measure (tab->close_button);

  allocate (tab->close_button, width - close_width, close_width);

  // A title in the other direction ends on the side of the button, so it can't vanish below it
  auto const inverted = bool (tab->title_rtl) != rtl;
  auto const end_width = inverted ? close_width : 0;
  auto center_width = std::min (width - end_width, icon_width + title_width);
  auto center_x = std::max (0, std::min ((width - center_width) / 2, width - center_width - end_width));
  tab->close_overlap = !inverted && center_x + center_width > width - close_width;

  allocate (tab->icon, center_x, icon_width);
  center_x += icon_width;
  center_width = std::max (0, center_width - icon_width);

  // The part that doesn't fit is hidden in draw()
  auto const x = tab->title_rtl == rtl ? center_x : center_x + center_width - title_width;
  allocate (tab->title, x, title_width);

  // With the shadow
  GtkAllocation clip;
  gtk_render_background_get_clip (gtk_widget_get_style_context (widget), allocation->x, allocation->y,
                                  allocation->width, allocation->height, &clip);
  gtk_widget_set_clip (widget, &clip);
}

static gboolean
terminal_tab_draw (GtkWidget *widget, cairo_t *cr)
{
  auto const tab = TERMINAL_TAB (widget);
  auto const container = GTK_CONTAINER (widget);
  auto const context = gtk_widget_get_style_context (widget);
  auto const width = gtk_widget_get_allocated_width (widget);
  auto const height = gtk_widget_get_allocated_height (widget);
  gtk_render_background (context, cr, 0, 0, width, height);
  gtk_render_frame (context, cr, 0, 0, width, height);

  gtk_container_propagate_draw (container, tab->icon, cr);

  // The area for the title
  GtkAllocation alloc, title, icon { };
  auto const rtl = is_rtl (widget);
  auto const insets = get_insets (widget);
  gtk_widget_get_allocation (widget, &alloc);
  gtk_widget_get_allocation (tab->title, &title);
  if (gtk_widget_get_visible (tab->icon))
    gtk_widget_get_allocation (tab->icon, &icon);
  auto const close_width = gtk_widget_get_allocated_width (tab->close_button);
  auto const inverted = bool (tab->title_rtl) != rtl;
  double left = insets.left, right = width - insets.right;
  // Allocations are without the margins
  auto const margin_start = gtk_widget_get_margin_start (tab->title);
  auto const margin_end = gtk_widget_get_margin_end (tab->title);
  if (icon.width)
    (rtl ? right : left) = icon.x - alloc.x + (rtl ? -gtk_widget_get_margin_end (tab->icon)
                                                   : icon.width + gtk_widget_get_margin_end (tab->icon));
  if (inverted)
    (rtl ? left : right) += rtl ? close_width : -close_width;
  left += rtl ? margin_end : margin_start;
  right -= rtl ? margin_start : margin_end;
  auto const title_left = title.x - alloc.x, title_right = title_left + title.width;
  auto const overflow = title.width > right - left;

  if (!overflow && !(tab->close_overlap && tab->close_opacity > 0)) {
    gtk_container_propagate_draw (container, tab->title, cr);
  } else if (right > left) {
    cairo_save (cr);
    cairo_rectangle (cr, left, 0, right - left, height);
    cairo_clip (cr);
    cairo_push_group (cr);
    gtk_container_propagate_draw (container, tab->title, cr);
    if (overflow && title_right > right)
      fade_out (cr, right, right - TITLE_FADE_WIDTH, right, height);
    if (overflow && title_left < left)
      fade_out (cr, left, left + TITLE_FADE_WIDTH, left, height);
    if (tab->close_overlap && tab->close_opacity > 0) {
      auto const offset = insets.right + close_width + margin_end;
      if (rtl)
        fade_out (cr, offset, offset + TITLE_FADE_WIDTH, 0, height, tab->close_opacity);
      else
        fade_out (cr, width - offset, width - offset - TITLE_FADE_WIDTH, width, height, tab->close_opacity);
    }
    cairo_pop_group_to_source (cr);
    cairo_paint (cr);
    cairo_restore (cr);
  }

  gtk_container_propagate_draw (container, tab->close_button, cr);
  return false;
}

static void
terminal_tab_direction_changed (GtkWidget *widget, GtkTextDirection previous)
{
  if (TERMINAL_TAB (widget)->screen)
    tab_sync_title (TERMINAL_TAB (widget));
  GTK_WIDGET_CLASS (terminal_tab_parent_class)->direction_changed (widget, previous);
}

static void
terminal_tab_class_init (TerminalTabClass *klass)
{
  auto const widget_class = GTK_WIDGET_CLASS (klass);
  auto const container_class = GTK_CONTAINER_CLASS (klass);
  G_OBJECT_CLASS (klass)->finalize = terminal_tab_finalize;
  widget_class->destroy = terminal_tab_destroy;
  widget_class->get_preferred_width = terminal_tab_get_preferred_width;
  widget_class->get_preferred_height = terminal_tab_get_preferred_height;
  widget_class->size_allocate = terminal_tab_size_allocate;
  widget_class->draw = terminal_tab_draw;
  widget_class->direction_changed = terminal_tab_direction_changed;
  container_class->forall = terminal_tab_forall;
  container_class->remove = terminal_tab_remove;
  gtk_widget_class_set_css_name (widget_class, "terminal-tab");

  tab_signals[TAB_CLOSE] =
    g_signal_new (I_("close"), G_OBJECT_CLASS_TYPE (klass), G_SIGNAL_RUN_LAST, 0,
                  nullptr, nullptr, g_cclosure_marshal_VOID__VOID, G_TYPE_NONE, 0);
}

static TerminalTab *
tab_new (TerminalScreen *screen)
{
  auto const tab = TERMINAL_TAB (g_object_new (TERMINAL_TYPE_TAB, nullptr));
  tab_set_screen (tab, screen);
  return tab;
}

/* TerminalTabBox, all tabs */

#define TERMINAL_TYPE_TAB_BOX (terminal_tab_box_get_type ())
G_DECLARE_FINAL_TYPE (TerminalTabBox, terminal_tab_box, TERMINAL, TAB_BOX, GtkContainer)

class Box;

struct _TerminalTabBox {
  GtkContainer parent_instance;
  Box *impl;
};

enum { BOX_CLOSE_SCREEN, BOX_SHOW_MENU, N_BOX_SIGNALS };
static guint box_signals[N_BOX_SIGNALS];

struct TabInfo {
  TerminalScreen *page; // nullptr while it gets closed
  TerminalTab *tab;

  // Positions and widths in the box, "final" is after all animations
  int final_pos{0};
  int final_width{0};
  int unshifted_pos{-1};
  int pos{-1};
  int width{-1};
  int last_width{0};

  // To make space for the reordered tab: -1, 0 or 1, times its width
  double end_reorder_offset{0};
  double reorder_offset{0};
  Animation::Pointer reorder_animation;
  bool reorder_ignore_bounds{false};

  double appear_progress{0};
  Animation::Pointer appear_animation;

  double separator_opacity{0};
  bool separator{false};
  Animation::Pointer separator_animation;

  bool hidden{false};
};

enum class ResizeMode { NORMAL, FIXED_TAB_WIDTH, FIXED_END_PADDING };

class Box
{
public:
  explicit Box (GtkWidget *widget)
    : widget (widget),
      adjustment (GTK_ADJUSTMENT (g_object_ref_sink (gtk_adjustment_new (0, 0, 0, 0, 0, 0))))
  {
    g_signal_connect_swapped (adjustment, "value-changed", G_CALLBACK (+[] (Box *box) {
      box->adjustment_value_changed ();
    }), this);
  }

  ~Box ()
  {
    g_signal_handlers_disconnect_by_data (adjustment, this);
    g_object_unref (adjustment);
  }

  void set_notebook (GtkNotebook *notebook);
  void clear ();

  // Notebook
  void page_added (TerminalScreen *page);
  void page_removed (TerminalScreen *page);
  void page_reordered (TerminalScreen *page);
  void select (TerminalScreen *page);

  // Widget
  int measure_height ();
  void size_allocate (GtkAllocation const& allocation);
  void draw (cairo_t *cr);
  void unmapped ();
  void forall (GtkCallback callback, void *data);
  void direction_changed ();

  bool button_press (GdkEventButton *event);
  bool button_release (GdkEventButton *event);
  bool motion (GdkEventMotion *event);
  bool crossing (GdkEventCrossing *event);
  bool scroll (GdkEventScroll *event);
  bool key_press (GdkEventKey *event);
  void set_drop_x (double x);
  void drop_leave ();

  // Tabs from other places, with coordinates of the widget
  void drag_motion (double x);
  void drag_leave ();
  int predict_width (TabInfo *info, bool assume_placeholder);
  bool contains_root (int x, int y) const;
  void session_ended (bool cancelled, TerminalScreen *page);

  GtkWidget *widget;
  GtkNotebook *notebook{nullptr};

private:
  using Infos = std::vector<TabInfo*>;

  int height () const { return gtk_widget_get_allocated_height (widget); }
  int page_size () const { return gtk_widget_get_allocated_width (widget); }
  double scroll_value () const { return gtk_adjustment_get_value (adjustment); }

  int position (TabInfo *info, bool final = false) const
  {
    return info == reordered_tab ? reorder_window_x : final ? info->final_pos : info->pos;
  }
  int tab_width (TabInfo *info) const
  {
    int width;
    gtk_widget_get_preferred_width (GTK_WIDGET (info->tab), nullptr, &width);
    return width;
  }

  TabInfo *find_at (double x) const;
  TabInfo *find (TerminalScreen *page) const;
  int index_of (TabInfo *info) const;
  int index_of_nth_alive (int position) const;
  int count_alive () const;
  int base_tab_width (bool target_end_padding, bool target_animations) const;
  static int calculate_width (TabInfo *info, int base)
  {
    return int (floor ((base + SPACING) * info->appear_progress)) - SPACING;
  }
  int calculate_offset (TabInfo *info, bool target) const;
  void get_visible_range (int *lower, int *upper) const;

  void update_separators ();
  void update_single_tab ();
  void set_resize_mode (ResizeMode mode);
  void update_hover ();
  void set_inside (bool inside);
  void update_visible ();

  void adjustment_value_changed ();
  double scroll_animation_value ();
  void animate_scroll (TabInfo *info, double offset, guint duration);
  void animate_scroll_relative (double delta, guint duration);
  void scroll_to (TabInfo *info, guint duration, int pos = -1);

  void force_end_reordering ();
  void check_end_reordering ();
  void start_reordering (TabInfo *info);
  int reorder_position () const;
  void animate_reordering (TabInfo *dest);
  void animate_reorder_offset (TabInfo *info, double offset);
  void reset_reorder_animations ();
  void shift_between (int from, int to);

  void update_drag_reordering ();
  void start_drag_reordering (TabInfo *info, double x);
  void end_drag_reordering ();
  void abort_drag_reordering ();
  void start_autoscroll ();
  void end_autoscroll ();
  void autoscroll (gint64 time);
  void set_drop_target (TabInfo *info);

  TabInfo *create_info (TerminalScreen *page);
  void free_info (TabInfo *info);
  void insert (int index, TerminalScreen *page);
  void detach (TabInfo *info);
  void begin_drag (GdkEventMotion *event);
  bool is_outside (double x, double y) const;

  int placeholder_index (int x) const;
  void insert_placeholder (TerminalScreen *page, int pos);
  void remove_placeholder ();
  int replace_placeholder ();
  friend struct DragSession;

  Infos tabs;
  GtkAdjustment *adjustment;

  int allocated_width{0};
  int last_width{0};
  int end_padding{0};
  int initial_end_padding{0};
  int final_end_padding{0};
  ResizeMode resize_mode{ResizeMode::NORMAL};
  Animation::Pointer resize_animation;

  TabInfo *selected_tab{nullptr};
  TabInfo *pressed_tab{nullptr};
  TabInfo *middle_clicked_tab{nullptr};
  bool inside{false};
  double pointer_x{0}; // In the widget, not in what is scrolled
  double press_x{0}, press_y{0};

  TabInfo *reordered_tab{nullptr};
  Animation::Pointer reorder_animation;
  int reorder_x{0};
  int reorder_index{0};
  int reorder_window_x{0};
  bool continue_reorder{false};
  bool indirect_reordering{false};
  bool dragging{false};
  double drag_offset_x{0};
  double drag_offset_y{0};
  guint autoscroll_id{0};
  gint64 autoscroll_time{0};

  TabInfo *placeholder{nullptr};
  int placeholder_scroll_offset{0};

  TabInfo *drop_target{nullptr};
  double drop_x{0};
  guint drop_switch_id{0};

  Animation::Pointer scroll_animation;
  double scroll_progress{0};
  double scroll_from{0};
  double scroll_offset{0};
  TabInfo *scroll_tab{nullptr};
  bool block_scrolling{false};
  double previous_value{0};

  bool block_notebook{false};
};

/* A tab that is outside of a bar, or that was. There is only one pointer. */
struct DragSession {
  Box *source;
  Box *target{nullptr};
  TerminalScreen *page;
  GtkWidget *icon;
  TerminalTab *tab;
  double hotspot_x, hotspot_y;
  double width;
  int target_width;
  Animation::Pointer resize_animation;
  GtkWidget *toplevel;
  gulong key_id, focus_id;
  int root_x{0}, root_y{0};

  DragSession (Box *source, TerminalScreen *page, int width, double x, double y);
  ~DragSession ();
  void motion (int x, int y);
  void resize (int width);
  void place ();
  void drop ();
  void cancel ();
};

static std::unique_ptr<DragSession> session;

static TerminalScreen *
get_page (GtkWidget *child)
{
  return terminal_screen_container_get_screen (TERMINAL_SCREEN_CONTAINER (child));
}

static GtkWidget *
get_child (TerminalScreen *page)
{
  return GTK_WIDGET (terminal_screen_container_get_from_screen (page));
}

TabInfo *
Box::find_at (double x) const
{
  auto const is_at = [&] (TabInfo *info, int pos) { return pos <= x && x < pos + info->width; };
  if (reordered_tab && is_at (reordered_tab, reorder_window_x))
    return reordered_tab;
  for (auto const info : tabs) {
    if (info != reordered_tab && is_at (info, info->pos))
      return info;
  }
  return nullptr;
}

TabInfo *
Box::find (TerminalScreen *page) const
{
  for (auto const info : tabs) {
    if (page && info->page == page)
      return info;
  }
  return nullptr;
}

int
Box::index_of (TabInfo *info) const
{
  auto const it = std::find (tabs.begin (), tabs.end (), info);
  return it == tabs.end () ? -1 : int (it - tabs.begin ());
}

/* Tabs that get closed are still in the list, but not in the notebook */
int
Box::index_of_nth_alive (int position) const
{
  for (auto i = 0; i < int (tabs.size ()); ++i) {
    if (tabs[i]->page && !position--)
      return i;
  }
  return int (tabs.size ());
}

int
Box::count_alive () const
{
  return int (std::count_if (tabs.begin (), tabs.end (), [&] (TabInfo *info) {
    return info->page && info != placeholder;
  }));
}

/* Sizes */

int
Box::base_tab_width (bool target_end_padding, bool target_animations) const
{
  double max_progress = 0, n = 0;
  auto padding = 0;
  if (target_animations) {
    max_progress = 1;
    n = tabs.size ();
    if (!target_end_padding)
      padding = final_end_padding;
  } else {
    for (auto const info : tabs) {
      max_progress = std::max (max_progress, info->appear_progress);
      n += info->appear_progress;
    }
    if (!target_end_padding)
      padding = end_padding;
  }
  if (n <= 0)
    return 0;
  auto const used = (allocated_width - (n + 1) * SPACING - padding) * max_progress;
  return int (ceil (used / n));
}

int
Box::predict_width (TabInfo *info, bool assume_placeholder)
{
  auto const n = std::max (1, count_alive () + (assume_placeholder ? 1 : 0));
  auto const width = allocated_width - SPACING * (n + 1) - end_padding;
  return std::max (width / n, tab_width (info));
}

int
Box::calculate_offset (TabInfo *info, bool target) const
{
  if (!reordered_tab)
    return 0;
  auto width = (target ? reordered_tab->final_width : reordered_tab->width) + SPACING;
  if (is_rtl (widget))
    width = -width;
  return int (round (width * (target ? info->end_reorder_offset : info->reorder_offset)));
}

void
Box::get_visible_range (int *lower, int *upper) const
{
  *lower = std::max (SPACING, int (floor (scroll_value ())) + SPACING);
  *upper = std::min (allocated_width - SPACING, int (ceil (scroll_value () + page_size ())) - SPACING);
}

int
Box::measure_height ()
{
  auto const insets = get_insets (widget);
  auto height = get_min_height (widget);
  for (auto const info : tabs) {
    int natural;
    gtk_widget_get_preferred_height (GTK_WIDGET (info->tab), nullptr, &natural);
    height = std::max (height, natural);
  }
  return height + insets.top + insets.bottom;
}

void
Box::size_allocate (GtkAllocation const& allocation)
{
  auto const width = allocation.width;
  auto const insets = get_insets (widget);
  auto const rtl = is_rtl (widget);

  auto needed = end_padding + SPACING;
  for (auto const info : tabs)
    needed += calculate_width (info, tab_width (info)) + SPACING;
  allocated_width = std::max ({ needed, last_width, width });

  if (tabs.empty ())
    return;

  if (resize_mode == ResizeMode::FIXED_TAB_WIDTH) {
    end_padding = final_end_padding = allocated_width - SPACING;
    for (auto const info : tabs) {
      info->width = calculate_width (info, info->last_width);
      end_padding -= info->width + SPACING;
      info->final_width = info->last_width;
      final_end_padding -= info->final_width + SPACING;
    }
  } else {
    auto const tab_width = base_tab_width (false, false);
    auto const final_tab_width = base_tab_width (false, true);
    auto excess = allocated_width - SPACING - end_padding;
    auto final_excess = excess;
    for (auto const info : tabs) {
      info->width = calculate_width (info, tab_width);
      info->final_width = final_tab_width;
      excess -= info->width + SPACING;
      final_excess -= info->final_width + SPACING;
    }
    // They were rounded up
    for (auto const info : tabs) {
      if (excess >= 0 && final_excess >= 0)
        break;
      if (excess < 0) {
        info->width--;
        excess++;
      }
      if (final_excess < 0) {
        info->final_width--;
        final_excess++;
      }
    }
  }

  auto pos = rtl ? allocated_width - SPACING : SPACING;
  auto final_pos = pos;
  for (auto const info : tabs) {
    info->unshifted_pos = final_pos;
    info->pos = pos + calculate_offset (info, false);
    info->final_pos = final_pos + calculate_offset (info, true);
    if (rtl) {
      info->pos -= info->width;
      info->final_pos -= info->final_width;
    }
    pos += (rtl ? -1 : 1) * (info->width + SPACING);
    final_pos += (rtl ? -1 : 1) * (info->final_width + SPACING);
  }

  block_scrolling = true;
  gtk_adjustment_configure (adjustment, scroll_animation_value (), 0, allocated_width,
                            width * 0.1, width * 0.9, width);
  block_scrolling = false;

  auto const value = int (floor (scroll_value ()));
  for (auto const info : tabs) {
    // While it appears or vanishes it keeps its width, and draw() shows the middle
    auto const visible = std::max (0, info->width);
    auto const tab_width = std::max (visible, info->final_width);
    GtkAllocation a { position (info) - value - (tab_width - visible) / 2, insets.top,
                      tab_width, std::max (1, allocation.height - insets.top - insets.bottom) };
    gtk_widget_size_allocate (GTK_WIDGET (info->tab), &a);
  }

  update_visible ();
  update_hover ();
}

/* Drawing */

void
Box::draw (cairo_t *cr)
{
  auto const w = page_size (), h = height ();
  auto const rtl = is_rtl (widget);
  auto const context = gtk_widget_get_style_context (widget);
  gtk_render_background (context, cr, 0, 0, w, h);
  gtk_render_frame (context, cr, 0, 0, w, h);
  if (tabs.empty ())
    return;

  auto const value = scroll_value ();
  auto const scroll_start = int (floor (value));
  auto const upper = gtk_adjustment_get_upper (adjustment);
  auto const insets = get_insets (widget);

  auto const draw_tab = [&] (TabInfo *info) {
    if (info->hidden)
      return;
    auto const x = position (info) - scroll_start;
    if (info->width > 0 && x + info->width >= 0 && x <= w) {
      cairo_save (cr);
      if (info->width < gtk_widget_get_allocated_width (GTK_WIDGET (info->tab))) {
        // Rounded also while there is only a part of it
        int border_radius;
        auto const tab_context = gtk_widget_get_style_context (GTK_WIDGET (info->tab));
        gtk_style_context_get (tab_context, gtk_style_context_get_state (tab_context),
                               "border-radius", &border_radius, nullptr);
        double const top = insets.top, bottom = h - insets.bottom;
        auto const r = std::min (double (border_radius), info->width / 2.0);
        cairo_arc (cr, x + r, top + r, r, G_PI, 1.5 * G_PI);
        cairo_arc (cr, x + info->width - r, top + r, r, 1.5 * G_PI, 2 * G_PI);
        cairo_arc (cr, x + info->width - r, bottom - r, r, 0, 0.5 * G_PI);
        cairo_arc (cr, x + r, bottom - r, r, 0.5 * G_PI, G_PI);
        cairo_close_path (cr);
      } else {
        cairo_rectangle (cr, x, 0, info->width, h);
      }
      cairo_clip (cr);
      gtk_container_propagate_draw (GTK_CONTAINER (widget), GTK_WIDGET (info->tab), cr);
      cairo_restore (cr);

      if (info == selected_tab && gtk_widget_has_visible_focus (widget)) {
        auto const focus = gtk_widget_get_style_context (GTK_WIDGET (info->tab));
        gtk_render_focus (focus, cr, x, insets.top, info->width, h - insets.top - insets.bottom);
      }
    }
    if (info->separator_opacity > 0) {
      // In the space before the tab
      GdkRGBA color;
      gtk_style_context_get_color (context, gtk_widget_get_state_flags (widget), &color);
      color.alpha *= 0.15 * info->separator_opacity;
      auto const line = rtl ? x + info->width + (SPACING - 1) / 2 : x - (SPACING + 1) / 2;
      gdk_cairo_set_source_rgba (cr, &color);
      cairo_rectangle (cr, line, insets.top + 3, 1, h - insets.top - insets.bottom - 6);
      cairo_fill (cr);
    }
  };

  cairo_save (cr);
  cairo_rectangle (cr, 0, 0, w, h);
  cairo_clip (cr);

  // Tabs are translucent, so nothing is drawn below the one that moves
  auto const on_top = reordered_tab && !reordered_tab->hidden ? reordered_tab : nullptr;
  auto const fade_left = value > 0, fade_right = value + w < upper;
  if (fade_left || fade_right)
    cairo_push_group (cr);
  cairo_save (cr);
  if (on_top) {
    auto const x = reorder_window_x - scroll_start;
    cairo_rectangle (cr, 0, 0, std::max (0, x), h);
    auto const end = x + std::max (0, on_top->width);
    cairo_rectangle (cr, end, 0, std::max (0, w - end), h);
    cairo_clip (cr);
  }
  for (auto const info : tabs) {
    if (info != on_top)
      draw_tab (info);
  }
  cairo_restore (cr);
  if (fade_left || fade_right) {
    if (fade_left)
      fade_out (cr, FADE_OFFSET, FADE_OFFSET + FADE_WIDTH, 0, h, std::min (value / FADE_OFFSET, 1.0));
    if (fade_right)
      fade_out (cr, w - FADE_OFFSET, w - FADE_OFFSET - FADE_WIDTH, w, h,
                std::min ((upper - value - w) / FADE_OFFSET, 1.0));
    cairo_pop_group_to_source (cr);
    cairo_paint (cr);
  }

  if (on_top)
    draw_tab (on_top);
  cairo_restore (cr);
}

/* There are none next to a tab with a background */
void
Box::update_separators ()
{
  for (auto i = 0; i < int (tabs.size ()); ++i) {
    auto const info = tabs[i];
    auto const prev = i > 0 ? tabs[i - 1] : nullptr;
    auto const prev_prev = i > 1 ? tabs[i - 2] : nullptr;
    auto visually_prev = prev;

    // It was moved away, so the tabs at its sides are neighbors now
    if (prev && prev_prev && prev == reordered_tab &&
        (prev_prev->end_reorder_offset > 0 || info->end_reorder_offset < 0))
      visually_prev = prev_prev;
    // There is a gap for it
    if (prev && reordered_tab && info->end_reorder_offset - prev->end_reorder_offset > 0)
      visually_prev = reordered_tab;

    auto show = false;
    if (visually_prev) {
      auto const flags = gtk_widget_get_state_flags (GTK_WIDGET (info->tab)) |
                         gtk_widget_get_state_flags (GTK_WIDGET (visually_prev->tab));
      show = !(flags & SEPARATOR_MASK);
    }
    if (show == info->separator)
      continue;
    info->separator = show;
    info->separator_animation = std::make_shared<Animation> (
      widget, info->separator_opacity, show ? 1 : 0, SEPARATOR_DURATION,
      [this, info] (double value) {
        info->separator_opacity = value;
        gtk_widget_queue_draw (widget);
      }, std::function<void()> {}, Ease::EASE_IN_OUT);
    info->separator_animation->play ();
  }
}

/* It has no background */
void
Box::update_single_tab ()
{
  auto const context = gtk_widget_get_style_context (widget);
  if (count_alive () <= 1 && resize_mode == ResizeMode::NORMAL)
    gtk_style_context_add_class (context, "single-tab");
  else
    gtk_style_context_remove_class (context, "single-tab");
}

/* After closing a tab with the pointer the others keep their size until it leaves */

void
Box::set_resize_mode (ResizeMode mode)
{
  if (resize_mode == mode)
    return;

  if (mode == ResizeMode::FIXED_TAB_WIDTH) {
    last_width = allocated_width;
    for (auto const info : tabs)
      info->last_width = info->appear_animation ? info->final_width : info->width;
  } else {
    last_width = 0;
  }
  resize_mode = mode;
  update_single_tab ();

  if (mode == ResizeMode::NORMAL) {
    initial_end_padding = end_padding;
    resize_animation = std::make_shared<Animation> (
      widget, 0, 1, RESIZE_DURATION, [this] (double value) {
        end_padding = int (floor (initial_end_padding * (1 - value)));
        gtk_widget_queue_allocate (widget);
      }, [this] {
        resize_animation.reset ();
        end_padding = final_end_padding = 0;
        gtk_widget_queue_allocate (widget);
      });
    resize_animation->play ();
  } else {
    resize_animation.reset ();
  }
}

void
Box::update_hover ()
{
  if (!dragging && !inside)
    set_resize_mode (ResizeMode::NORMAL);

  TabInfo *hovered = nullptr;
  if (pressed_tab)
    hovered = pressed_tab;
  else if (inside && !session)
    hovered = find_at (pointer_x + scroll_value ());

  auto changed = false;
  for (auto const info : tabs) {
    auto const tab = info->tab;
    bool const hovering = info == hovered && info->page, pressed = info == pressed_tab;
    if (tab->hovering == hovering && tab->pressed == pressed)
      continue;
    tab->hovering = hovering;
    tab->pressed = pressed;
    tab_update_state (tab);
    changed = true;
  }
  if (changed)
    update_separators ();
}

void
Box::set_inside (bool value)
{
  inside = value;
  update_hover ();
}

/* Scrolling */

void
Box::update_visible ()
{
  auto const value = scroll_value ();
  for (auto const info : tabs) {
    if (!info->page)
      continue;
    auto const pos = position (info);
    info->tab->fully_visible = pos - SPACING >= value && pos + info->width + SPACING <= value + page_size ();
    tab_update_state (info->tab);
  }
}

double
Box::scroll_animation_value ()
{
  if (!scroll_animation)
    return scroll_value ();
  auto to = scroll_offset;
  // Tabs may move meanwhile
  if (scroll_tab)
    to += position (scroll_tab, true);
  to = std::max (0.0, std::min (to, double (allocated_width - page_size ())));
  return round (scroll_from + (to - scroll_from) * scroll_progress);
}

void
Box::adjustment_value_changed ()
{
  auto const value = scroll_value ();
  if (drop_target) {
    drop_x += value - previous_value;
    set_drop_target (find_at (drop_x));
  }
  previous_value = value;
  if (block_scrolling)
    return;
  scroll_animation.reset ();
  gtk_widget_queue_allocate (widget);
}

void
Box::animate_scroll (TabInfo *info, double offset, guint duration)
{
  scroll_from = scroll_value ();
  scroll_tab = info;
  scroll_offset = offset;
  scroll_progress = 0;
  scroll_animation = std::make_shared<Animation> (
    widget, 0, 1, duration, [this] (double value) {
      scroll_progress = value;
      gtk_widget_queue_allocate (widget);
    }, [this] {
      // Not before the last value was used
      auto const last = scroll_animation_value ();
      scroll_animation.reset ();
      scroll_tab = nullptr;
      block_scrolling = true;
      gtk_adjustment_set_value (adjustment, last);
      block_scrolling = false;
      gtk_widget_queue_allocate (widget);
    });
  scroll_animation->play ();
}

void
Box::animate_scroll_relative (double delta, guint duration)
{
  auto value = scroll_value ();
  if (scroll_animation)
    value = scroll_offset + (scroll_tab ? position (scroll_tab, true) : 0);
  animate_scroll (nullptr, value + delta, duration);
}

void
Box::scroll_to (TabInfo *info, guint duration, int pos)
{
  auto width = info->appear_animation ? info->final_width : info->width;
  if (width <= 0)
    width = predict_width (info, false);

  auto value = scroll_value ();
  auto const size = page_size ();
  if (scroll_animation) {
    // Where it will be, also if a new tab isn't completely there yet
    auto final_width = SPACING;
    for (auto const other : tabs) {
      if (other->page)
        final_width += tab_width (other) + SPACING;
    }
    value = std::max (0.0, std::min (scroll_offset + (scroll_tab ? position (scroll_tab, true) : 0),
                                     double (final_width - size)));
  }
  auto const padding = std::min (width, size - width) / 2.0;
  if (pos < 0)
    pos = position (info, true);

  if (pos - SPACING < value)
    animate_scroll (info, -padding, duration);
  else if (pos + width + SPACING > value + size)
    animate_scroll (info, width + padding - size, duration);
}

bool
Box::scroll (GdkEventScroll *event)
{
  // GDK sends each event of a trackpad also as one of a wheel
  if (gdk_event_get_pointer_emulated (reinterpret_cast<GdkEvent*> (event)))
    return true;
  auto const rtl = is_rtl (widget);
  auto const size = page_size ();
  if (allocated_width <= size)
    return true;

  if (event->direction == GDK_SCROLL_SMOOTH) {
    auto const dy = rtl ? -event->delta_y : event->delta_y;
    auto const delta = std::abs (event->delta_x) > std::abs (dy) ? event->delta_x : dy;
    gtk_adjustment_set_value (adjustment, scroll_value () + delta);
    return true;
  }

  auto delta = 0;
  switch (event->direction) {
  case GDK_SCROLL_UP: delta = rtl ? 1 : -1; break;
  case GDK_SCROLL_DOWN: delta = rtl ? -1 : 1; break;
  case GDK_SCROLL_LEFT: delta = -1; break;
  case GDK_SCROLL_RIGHT: delta = 1; break;
  default: break;
  }
  // As in GtkRange
  auto const unit = std::min (pow (size, 2.0 / 3.0), size / 2.0);
  animate_scroll_relative (delta * unit, SCROLL_DURATION);
  return true;
}

/* Reordering */

void
Box::force_end_reordering ()
{
  if (dragging || !reordered_tab)
    return;
  if (auto const animation = reorder_animation)
    animation->skip ();
  for (auto const info : Infos (tabs)) {
    if (auto const animation = info->reorder_animation)
      animation->skip ();
  }
}

void
Box::check_end_reordering ()
{
  if (dragging || !reordered_tab || continue_reorder || reorder_animation)
    return;
  for (auto const info : tabs) {
    if (info->reorder_animation)
      return;
  }

  for (auto const info : tabs)
    info->end_reorder_offset = info->reorder_offset = 0;
  auto const info = reordered_tab;
  info->reorder_ignore_bounds = false;
  tabs.erase (tabs.begin () + index_of (info));
  tabs.insert (tabs.begin () + std::min (reorder_index, int (tabs.size ())), info);
  reordered_tab = nullptr;
  gtk_widget_queue_allocate (widget);
  update_separators ();
}

void
Box::start_reordering (TabInfo *info)
{
  reordered_tab = info;
  reorder_window_x = info->pos;
  gtk_widget_queue_allocate (widget);
}

int
Box::reorder_position () const
{
  if (reordered_tab->reorder_ignore_bounds)
    return reorder_x;
  int lower, upper;
  get_visible_range (&lower, &upper);
  return std::max (lower, std::min (reorder_x, upper - reordered_tab->width));
}

/* To the place of another tab */
void
Box::animate_reordering (TabInfo *dest)
{
  reorder_animation = std::make_shared<Animation> (
    widget, 0, 1, REORDER_DURATION, [this, dest] (double value) {
      double const x1 = reorder_position ();
      double x2 = dest->pos - calculate_offset (dest, false);
      if (dest->end_reorder_offset * (is_rtl (widget) ? 1 : -1) > 0)
        x2 += dest->width - reordered_tab->width;
      reorder_window_x = int (round (x1 + (x2 - x1) * value));
      gtk_widget_queue_allocate (widget);
    }, [this] {
      reorder_animation.reset ();
      check_end_reordering ();
    });
  reorder_animation->play ();
  check_end_reordering ();
}

void
Box::animate_reorder_offset (TabInfo *info, double offset)
{
  if (is_rtl (widget))
    offset = -offset;
  if (info->end_reorder_offset == offset)
    return;
  info->end_reorder_offset = offset;

  auto const start = info->reorder_offset;
  // Without its end, which could end the reordering
  info->reorder_animation = std::make_shared<Animation> (
    widget, start, offset, REORDER_DURATION, [this, info] (double value) {
      info->reorder_offset = value;
      gtk_widget_queue_allocate (widget);
    }, [this, info] {
      info->reorder_animation.reset ();
      check_end_reordering ();
    });
  info->reorder_animation->play ();
}

/* The tab was already on its way to somewhere else */
void
Box::reset_reorder_animations ()
{
  auto const original = index_of (reordered_tab);
  auto const step = reorder_index > original ? 1 : -1;
  for (auto i = original; i != reorder_index && i + step >= 0 && i + step < int (tabs.size ()); i += step)
    animate_reorder_offset (tabs[i + step], 0);
  update_separators ();
}

/* Tabs between both places move by one */
void
Box::shift_between (int from, int to)
{
  auto const rtl = is_rtl (widget);
  for (auto i = 0; i < int (tabs.size ()); ++i) {
    auto offset = 0;
    if (i > from && i <= to)
      offset = rtl ? 1 : -1;
    if (i < from && i >= to)
      offset = rtl ? -1 : 1;
    animate_reorder_offset (tabs[i], offset);
  }
}

/* The notebook has moved it */
void
Box::page_reordered (TerminalScreen *page)
{
  if (block_notebook || !find (page))
    return;
  // The pointer has another tab, so this one just jumps
  abort_drag_reordering ();

  continue_reorder = reordered_tab && page == reordered_tab->page;
  if (!continue_reorder)
    force_end_reordering ();

  auto const info = find (page);
  auto const original = index_of (info);
  if (!continue_reorder)
    start_reordering (info);
  reorder_x = continue_reorder ? reorder_window_x : info->pos;

  // The notebook has only pages that aren't being closed, and maybe one that is being dragged
  auto position = 0;
  for (auto i = 0; i < gtk_notebook_get_n_pages (notebook); ++i) {
    auto const other = get_page (gtk_notebook_get_nth_page (notebook, i));
    if (other == page)
      break;
    if (find (other))
      ++position;
  }
  reorder_index = std::min (index_of_nth_alive (position), int (tabs.size ()) - 1);
  auto const dest = tabs[reorder_index];

  if (info == selected_tab)
    scroll_to (info, REORDER_DURATION, dest->final_pos);

  // All of them are started before one can end
  continue_reorder = true;
  auto const to = reorder_index;
  shift_between (original, to);
  animate_reordering (dest);
  continue_reorder = false;
  check_end_reordering ();
  update_separators ();
}

/* With the pointer */

void
Box::update_drag_reordering ()
{
  if (!dragging)
    return;

  auto const x = reorder_position ();
  auto const width = reordered_tab->final_width;
  auto const rtl = is_rtl (widget);
  reorder_window_x = x;
  gtk_widget_queue_allocate (widget);

  auto old_index = -1, new_index = -1;
  for (auto i = 0; i < int (tabs.size ()) && (old_index < 0 || new_index < 0); ++i) {
    auto const info = tabs[i];
    auto const center = info->unshifted_pos + (rtl ? -1 : 1) * info->final_width / 2;
    if (info == reordered_tab)
      old_index = i;
    if (new_index < 0 && x + width + SPACING > center && center > x - SPACING)
      new_index = i;
  }
  if (new_index < 0)
    new_index = int (tabs.size ()) - 1;

  shift_between (old_index, new_index);
  reorder_index = new_index;
  update_separators ();
}

void
Box::autoscroll (gint64 time)
{
  double x;
  int width;
  if (reordered_tab) {
    width = tab_width (reordered_tab);
    x = reorder_x - SPACING;
  } else if (drop_target) {
    width = tab_width (drop_target);
    x = drop_x - width / 2;
  } else {
    autoscroll_time = time;
    return;
  }

  auto const value = scroll_value ();
  double const area = width / 2;
  x = std::max (area, std::min (x, allocated_width - width - area));

  auto const delta = (time - autoscroll_time) / 1000.0;
  autoscroll_time = time;
  auto const start = value + area, end = value + page_size () - width - area;
  auto factor = 0.0;
  if (x < start)
    factor = -(start - x) / area;
  else if (x > end)
    factor = (x - end) / area;
  factor = pow (std::max (-1.0, std::min (factor, 1.0)), 3);
  if (std::abs (factor) < 1e-9)
    return;

  auto offset = factor * delta * AUTOSCROLL_SPEED;
  offset = offset > 0 ? ceil (offset) : floor (offset);
  auto const old = value;
  gtk_adjustment_set_value (adjustment, value + offset);
  // Not further than it could be scrolled
  reorder_x += int (scroll_value () - old);
  update_drag_reordering ();
}

void
Box::start_autoscroll ()
{
  if (autoscroll_id)
    return;
  autoscroll_time = gdk_frame_clock_get_frame_time (gtk_widget_get_frame_clock (widget));
  autoscroll_id = gtk_widget_add_tick_callback (widget, [] (GtkWidget *, GdkFrameClock *clock, void *data) -> gboolean {
    static_cast<Box*> (data)->autoscroll (gdk_frame_clock_get_frame_time (clock));
    return G_SOURCE_CONTINUE;
  }, this, nullptr);
}

void
Box::end_autoscroll ()
{
  if (autoscroll_id)
    gtk_widget_remove_tick_callback (widget, autoscroll_id);
  autoscroll_id = 0;
}

void
Box::start_drag_reordering (TabInfo *info, double x)
{
  if (dragging)
    return;

  continue_reorder = info == reordered_tab;
  if (continue_reorder) {
    if (auto const animation = reorder_animation)
      animation->skip ();
    reset_reorder_animations ();
    reorder_x = int (round (x - drag_offset_x));
  } else {
    force_end_reordering ();
  }
  start_autoscroll ();
  dragging = true;
  if (!continue_reorder)
    start_reordering (info);
}

void
Box::end_drag_reordering ()
{
  if (!dragging)
    return;
  dragging = false;
  end_autoscroll ();

  auto const dest = tabs[reorder_index];
  if (!indirect_reordering && notebook) {
    // It is already there in this bar
    auto order = tabs;
    order.erase (order.begin () + index_of (reordered_tab));
    order.insert (order.begin () + reorder_index, reordered_tab);
    auto index = 0;
    for (auto const info : order) {
      if (info == reordered_tab)
        break;
      if (info->page)
        ++index;
    }
    block_notebook = true;
    gtk_notebook_reorder_child (notebook, get_child (reordered_tab->page), index);
    block_notebook = false;
  }
  continue_reorder = false;
  animate_reordering (dest);
}

/* Back to where it was, at once */
void
Box::abort_drag_reordering ()
{
  if (!dragging || indirect_reordering)
    return;
  dragging = false;
  end_autoscroll ();
  pressed_tab = nullptr;
  auto const info = reordered_tab;
  reorder_index = index_of (info);
  continue_reorder = true;
  for (auto const other : tabs)
    animate_reorder_offset (other, 0);
  animate_reordering (info);
  continue_reorder = false;
  force_end_reordering ();
  check_end_reordering ();
}

/* Pages */

TabInfo *
Box::create_info (TerminalScreen *page)
{
  auto const info = new TabInfo;
  info->page = page;
  info->tab = tab_new (page);
  g_signal_connect (info->tab, "close", G_CALLBACK (+[] (TerminalTab *tab, GtkWidget *widget) {
    struct Data { GtkWidget *widget; TerminalScreen *page; };
    if (!tab->screen)
      return;
    // Not while the button handles the click, since that may destroy it
    g_idle_add ([] (void *data) -> gboolean {
      auto const d = static_cast<Data*> (data);
      if (gtk_widget_get_parent (d->widget))
        g_signal_emit (d->widget, box_signals[BOX_CLOSE_SCREEN], 0, d->page);
      g_object_unref (d->widget);
      g_object_unref (d->page);
      delete d;
      return G_SOURCE_REMOVE;
    }, new Data { GTK_WIDGET (g_object_ref (widget)), TERMINAL_SCREEN (g_object_ref (tab->screen)) });
  }), widget);
  gtk_widget_set_parent (GTK_WIDGET (info->tab), widget);
  gtk_widget_show (GTK_WIDGET (info->tab));
  return info;
}

void
Box::free_info (TabInfo *info)
{
  for (auto const pointer : { &selected_tab, &pressed_tab, &middle_clicked_tab, &reordered_tab,
                              &placeholder, &scroll_tab }) {
    if (*pointer == info)
      *pointer = nullptr;
  }
  if (drop_target == info)
    set_drop_target (nullptr);
  tabs.erase (tabs.begin () + index_of (info));
  gtk_widget_unparent (GTK_WIDGET (info->tab));
  delete info;
}

void
Box::insert (int index, TerminalScreen *page)
{
  set_resize_mode (ResizeMode::NORMAL);
  force_end_reordering ();

  auto const info = create_info (page);
  info->appear_animation = std::make_shared<Animation> (
    widget, 0, 1, OPEN_DURATION, [this, info] (double value) {
      info->appear_progress = value;
      gtk_widget_queue_allocate (widget);
    }, [info] {
      info->appear_animation.reset ();
    });
  auto const next = index < int (tabs.size ()) ? tabs[index] : nullptr;
  tabs.insert (tabs.begin () + index, info);
  update_single_tab ();
  if (reordered_tab && reorder_index >= index) // It is being dragged
    ++reorder_index;
  // Its size may be needed for scrolling
  gtk_widget_queue_resize (widget);
  info->appear_animation->play ();

  auto const current = gtk_notebook_get_nth_page (notebook, gtk_notebook_get_current_page (notebook));
  if (current && get_page (current) == page)
    select (page);
  else if (gtk_widget_get_mapped (widget))
    scroll_to (info, OPEN_DURATION, next ? next->final_pos : -1);
  update_separators ();
}

void
Box::page_added (TerminalScreen *page)
{
  if (block_notebook || find (page))
    return;
  auto position = 0;
  for (auto i = 0; i < gtk_notebook_get_n_pages (notebook); ++i) {
    auto const other = get_page (gtk_notebook_get_nth_page (notebook, i));
    if (other == page)
      break;
    if (find (other))
      ++position;
  }
  insert (index_of_nth_alive (position), page);
}

/* The page is gone, or outside of the bar. Its tab gets closed. */
void
Box::detach (TabInfo *info)
{
  force_end_reordering ();

  if (inside && gtk_widget_get_mapped (widget)) {
    auto const next = std::find_if (tabs.begin () + index_of (info) + 1, tabs.end (),
                                    [] (TabInfo *other) { return other->page; });
    set_resize_mode (next == tabs.end () ? ResizeMode::FIXED_END_PADDING : ResizeMode::FIXED_TAB_WIDTH);
  }

  if (info == selected_tab)
    selected_tab = nullptr;
  if (info == pressed_tab)
    pressed_tab = nullptr;
  if (info == middle_clicked_tab)
    middle_clicked_tab = nullptr;
  tab_set_screen (info->tab, nullptr);
  tab_set_selected (info->tab, false);
  info->page = nullptr;
  update_single_tab ();

  info->appear_animation = std::make_shared<Animation> (
    widget, info->appear_progress, 0, CLOSE_DURATION, [this, info] (double value) {
      info->appear_progress = value;
      gtk_widget_queue_allocate (widget);
    }, [this, info] {
      force_end_reordering ();
      free_info (info);
      update_drag_reordering ();
      gtk_widget_queue_allocate (widget);
      update_separators ();
    });
  info->appear_animation->play ();
}

void
Box::page_removed (TerminalScreen *page)
{
  if (session && session->page == page && !block_notebook)
    session.reset ();
  if (block_notebook)
    return;
  auto const info = find (page);
  if (!info)
    return;
  if (info == reordered_tab)
    abort_drag_reordering ();
  detach (info);
}

void
Box::select (TerminalScreen *page)
{
  auto const info = find (page);
  selected_tab = info;
  for (auto const other : tabs) {
    if (other->tab->selected != (other == info))
      tab_set_selected (other->tab, other == info);
  }
  update_separators ();
  gtk_widget_queue_draw (widget);
  if (info && info->width >= 0 && gtk_widget_get_mapped (widget))
    scroll_to (info, FOCUS_DURATION);
}

/* Input. All coordinates are relative to the widget, also if a button got the event. */

static void
event_position (GtkWidget *widget, double x_root, double y_root, double *x, double *y)
{
  int origin_x, origin_y;
  gdk_window_get_origin (gtk_widget_get_window (widget), &origin_x, &origin_y);
  *x = x_root - origin_x;
  *y = y_root - origin_y;
}

bool
Box::contains_root (int x, int y) const
{
  if (!gtk_widget_get_mapped (widget))
    return false;
  int origin_x, origin_y;
  gdk_window_get_origin (gtk_widget_get_window (widget), &origin_x, &origin_y);
  return x >= origin_x && x < origin_x + page_size () && y >= origin_y && y < origin_y + height ();
}

bool
Box::button_press (GdkEventButton *event)
{
  if (event->type != GDK_BUTTON_PRESS)
    return true; // Of a double click, the clicks were handled
  if (session)
    return true;

  double x, y;
  event_position (widget, event->x_root, event->y_root, &x, &y);
  pointer_x = x;
  auto const info = find_at (x + scroll_value ());
  if (!info || !info->page)
    return true;

  if (gdk_event_triggers_context_menu (reinterpret_cast<GdkEvent*> (event))) {
    // Its items are for the current tab
    gtk_notebook_set_current_page (notebook, gtk_notebook_page_num (notebook, get_child (info->page)));
    g_signal_emit (widget, box_signals[BOX_SHOW_MENU], 0, event);
    return true;
  }
  if (event->button == GDK_BUTTON_MIDDLE) {
    middle_clicked_tab = info;
    return true;
  }
  if (event->button != GDK_BUTTON_PRIMARY || event->window != gtk_widget_get_window (widget))
    return true;

  auto const value = scroll_value ();
  auto const pos = position (info);
  if (allocated_width > page_size () &&
      (pos - SPACING < value || pos + info->width + SPACING > value + page_size ())) {
    scroll_to (info, SCROLL_DURATION);
    return true;
  }

  pressed_tab = info;
  press_x = x;
  press_y = y;
  drag_offset_x = x + value - pos;
  drag_offset_y = y - get_insets (widget).top;
  update_hover ();
  if (info != selected_tab)
    gtk_notebook_set_current_page (notebook, gtk_notebook_page_num (notebook, get_child (info->page)));
  // As with flat tabs one can go on typing, also after a click on the current tab
  gtk_widget_grab_focus (GTK_WIDGET (notebook));
  return true;
}

bool
Box::button_release (GdkEventButton *event)
{
  double x, y;
  event_position (widget, event->x_root, event->y_root, &x, &y);
  pointer_x = x;

  if (event->button == GDK_BUTTON_PRIMARY) {
    pressed_tab = nullptr;
    if (session && session->source == this) {
      session->motion (int (event->x_root), int (event->y_root));
      session->drop ();
    } else {
      end_drag_reordering ();
    }
    inside = x >= 0 && x < page_size () && y >= 0 && y < height ();
    update_hover ();
  } else if (event->button == GDK_BUTTON_MIDDLE) {
    auto const info = y >= 0 && y < height () ? find_at (x + scroll_value ()) : nullptr;
    auto const clicked = middle_clicked_tab;
    middle_clicked_tab = nullptr;
    if (info && info == clicked && info->page)
      g_signal_emit (widget, box_signals[BOX_CLOSE_SCREEN], 0, info->page);
  }
  return true;
}

bool
Box::is_outside (double x, double y) const
{
  int threshold;
  g_object_get (gtk_widget_get_settings (widget), "gtk-dnd-drag-threshold", &threshold, nullptr);
  threshold *= DND_THRESHOLD_MULTIPLIER;
  return x < -threshold || x > allocated_width + threshold || y < -threshold || y > height () + threshold;
}

bool
Box::motion (GdkEventMotion *event)
{
  if (session && session->source == this) {
    session->motion (int (event->x_root), int (event->y_root));
    return true;
  }

  double x, y;
  event_position (widget, event->x_root, event->y_root, &x, &y);
  pointer_x = x;

  if (!pressed_tab) {
    inside = x >= 0 && x < page_size () && y >= 0 && y < height ();
    update_hover ();
    return true;
  }
  if (!pressed_tab->page)
    return true;
  if (!dragging) {
    if (!gtk_drag_check_threshold (widget, int (press_x), int (press_y), int (x), int (y)))
      return true;
    start_drag_reordering (pressed_tab, x + scroll_value ());
  }

  reorder_x = int (round (x + scroll_value () - drag_offset_x));
  if (count_alive () > 1 && is_outside (x + scroll_value (), y))
    begin_drag (event);
  else
    update_drag_reordering ();
  return true;
}

bool
Box::crossing (GdkEventCrossing *event)
{
  // Of a close button
  if (event->detail == GDK_NOTIFY_INFERIOR || event->window != gtk_widget_get_window (widget))
    return false;
  double y;
  event_position (widget, event->x_root, event->y_root, &pointer_x, &y);
  set_inside (event->type == GDK_ENTER_NOTIFY);
  return false;
}

bool
Box::key_press (GdkEventKey *event)
{
  auto const rtl = is_rtl (widget);
  auto const state = event->state & gtk_accelerator_get_default_mod_mask ();
  auto const n = gtk_notebook_get_n_pages (notebook);
  auto const current = gtk_notebook_get_current_page (notebook);
  if (state & ~GDK_SHIFT_MASK)
    return false;

  int position;
  switch (event->keyval) {
  case GDK_KEY_Left: case GDK_KEY_KP_Left: position = current + (rtl ? 1 : -1); break;
  case GDK_KEY_Right: case GDK_KEY_KP_Right: position = current + (rtl ? -1 : 1); break;
  case GDK_KEY_Home: case GDK_KEY_KP_Home: position = 0; break;
  case GDK_KEY_End: case GDK_KEY_KP_End: position = n - 1; break;
  case GDK_KEY_Return: case GDK_KEY_KP_Enter: case GDK_KEY_ISO_Enter:
  case GDK_KEY_space: case GDK_KEY_Escape: case GDK_KEY_Down: case GDK_KEY_KP_Down:
    gtk_widget_grab_focus (GTK_WIDGET (notebook));
    return true;
  default:
    return false;
  }
  if (position < 0 || position >= n)
    gtk_widget_error_bell (widget);
  else if (state & GDK_SHIFT_MASK)
    gtk_notebook_reorder_child (notebook, gtk_notebook_get_nth_page (notebook, current), position);
  else
    gtk_notebook_set_current_page (notebook, position);
  gtk_widget_grab_focus (widget);
  return true;
}

/* Something else is dragged over a tab, which then gets the current one */

void
Box::set_drop_target (TabInfo *info)
{
  if (info && !info->page)
    info = nullptr;
  if (drop_target == info)
    return;
  if (drop_switch_id)
    g_source_remove (drop_switch_id);
  drop_switch_id = 0;
  drop_target = info;
  if (info)
    drop_switch_id = g_timeout_add (DROP_SWITCH_TIMEOUT, [] (void *data) -> gboolean {
      auto const box = static_cast<Box*> (data);
      box->drop_switch_id = 0;
      if (box->drop_target && box->drop_target->page)
        gtk_notebook_set_current_page (box->notebook, gtk_notebook_page_num (box->notebook, get_child (box->drop_target->page)));
      return G_SOURCE_REMOVE;
    }, this);
}

void
Box::set_drop_x (double x)
{
  drop_x = x + scroll_value ();
  set_drop_target (find_at (drop_x));
  start_autoscroll ();
}

void
Box::drop_leave ()
{
  set_drop_target (nullptr);
  if (!dragging)
    end_autoscroll ();
}

/* Dragging tabs to other places */

int
Box::placeholder_index (int x) const
{
  int lower, upper;
  get_visible_range (&lower, &upper);
  x = std::max (lower, std::min (x, upper));

  auto const rtl = is_rtl (widget);
  auto pos = rtl ? allocated_width - SPACING : SPACING;
  auto i = 0;
  for (auto const info : tabs) {
    if (!info->page) {
      ++i;
      continue;
    }
    auto const width = const_cast<Box*> (this)->predict_width (info, true) * (rtl ? -1 : 1);
    auto const end = pos + width + calculate_offset (info, false);
    if (rtl ? x >= end : x <= end)
      break;
    pos += width + (rtl ? -SPACING : SPACING);
    ++i;
  }
  return i;
}

/* An empty place that moves with the pointer */
void
Box::insert_placeholder (TerminalScreen *page, int pos)
{
  auto progress = 0.0;
  if (placeholder) {
    progress = placeholder->appear_progress;
    placeholder->appear_animation.reset ();
    placeholder->page = page;
  } else {
    force_end_reordering ();
    placeholder_scroll_offset = 0;
    auto const info = create_info (page);
    info->hidden = true;
    info->reorder_ignore_bounds = true;
    gtk_widget_set_child_visible (GTK_WIDGET (info->tab), false);
    tab_set_dragging (info->tab, true);
    if (allocated_width > page_size ())
      placeholder_scroll_offset = tab_width (info) / 2;

    auto const index = placeholder_index (pos + placeholder_scroll_offset);
    tabs.insert (tabs.begin () + index, info);
    placeholder = info;
    reorder_index = index;
    animate_scroll_relative (placeholder_scroll_offset, OPEN_DURATION);
  }

  auto const info = placeholder;
  info->appear_animation = std::make_shared<Animation> (
    widget, progress, 1, OPEN_DURATION, [this, info] (double value) {
      info->appear_progress = value;
      gtk_widget_queue_allocate (widget);
      update_drag_reordering ();
    }, [info] {
      info->appear_animation.reset ();
    });
  info->appear_animation->play ();
  update_separators ();
}

void
Box::remove_placeholder ()
{
  auto const info = placeholder;
  if (!info || !info->page)
    return;
  tab_set_screen (info->tab, nullptr);
  info->page = nullptr;
  animate_scroll_relative (-placeholder_scroll_offset, CLOSE_DURATION);
  placeholder_scroll_offset = 0;

  info->appear_animation = std::make_shared<Animation> (
    widget, info->appear_progress, 0, CLOSE_DURATION, [this, info] (double value) {
      info->appear_progress = value;
      gtk_widget_queue_allocate (widget);
    }, [this, info] {
      force_end_reordering ();
      free_info (info);
      gtk_widget_queue_allocate (widget);
      update_separators ();
    });
  info->appear_animation->play ();
}

/* It becomes a real tab. Returns the position for the notebook. */
int
Box::replace_placeholder ()
{
  auto const info = placeholder;
  placeholder = nullptr;
  placeholder_scroll_offset = 0;
  info->hidden = false;
  gtk_widget_set_child_visible (GTK_WIDGET (info->tab), true);
  tab_set_dragging (info->tab, false);

  auto order = tabs;
  order.erase (order.begin () + index_of (info));
  order.insert (order.begin () + std::min (reorder_index, int (order.size ())), info);
  auto index = 0;
  for (auto const other : order) {
    if (other == info)
      break;
    if (other->page)
      ++index;
  }
  if (dragging)
    end_drag_reordering ();
  indirect_reordering = false;
  update_single_tab ();
  return index;
}

void
Box::drag_motion (double x)
{
  auto const scrolled = x + scroll_value ();
  if (!placeholder || !placeholder->page) {
    // One that is still being removed
    if (placeholder && dragging)
      return;
    insert_placeholder (session->page, int (scrolled - session->hotspot_x + session->width / 2));
    indirect_reordering = true;
    session->resize (predict_width (placeholder, true));
    drag_offset_x = session->hotspot_x;
    reorder_x = int (round (scrolled - session->hotspot_x));
    start_drag_reordering (placeholder, scrolled);
    tab_set_screen (placeholder->tab, session->page);
  }
  reorder_x = int (round (scrolled - session->hotspot_x));
  update_drag_reordering ();
}

void
Box::drag_leave ()
{
  if (!indirect_reordering)
    return;
  end_drag_reordering ();
  remove_placeholder ();
  indirect_reordering = false;
}

void
Box::begin_drag (GdkEventMotion *event)
{
  auto const info = pressed_tab;
  auto const page = info->page;
  pressed_tab = nullptr;
  inside = false;

  session = std::make_unique<DragSession> (this, page, predict_width (info, false), drag_offset_x, drag_offset_y);

  // The other tabs go back
  indirect_reordering = true;
  end_drag_reordering ();
  indirect_reordering = false;
  force_end_reordering ();
  info->hidden = true;
  detach (info);
  auto const offset = allocated_width > page_size () ? tab_width (tabs.front ()) / 2 : 0;
  if (offset)
    animate_scroll_relative (-offset, CLOSE_DURATION);

  // The window shows another tab meanwhile, as if this one was already gone
  auto const current = gtk_notebook_page_num (notebook, get_child (page));
  gtk_notebook_set_current_page (notebook, current + 1 < gtk_notebook_get_n_pages (notebook) ? current + 1 : current - 1);

  session->motion (int (event->x_root), int (event->y_root));
}

void
Box::session_ended (bool cancelled, TerminalScreen *page)
{
  if (!cancelled || !notebook)
    return;
  auto const child = get_child (page);
  auto const position = child ? gtk_notebook_page_num (notebook, child) : -1;
  if (position < 0)
    return;
  if (!find (page))
    page_added (page);
  gtk_notebook_set_current_page (notebook, position);
}

DragSession::DragSession (Box *source_, TerminalScreen *page_, int width_, double x, double y)
  : source (source_), page (TERMINAL_SCREEN (g_object_ref (page_))), hotspot_x (x), hotspot_y (y),
    width (width_), target_width (width_)
{
  icon = gtk_window_new (GTK_WINDOW_POPUP);
  gtk_window_set_type_hint (GTK_WINDOW (icon), GDK_WINDOW_TYPE_HINT_DND);
  gtk_window_set_accept_focus (GTK_WINDOW (icon), false);
  gtk_widget_set_app_paintable (icon, true);
  gtk_widget_set_direction (icon, gtk_widget_get_direction (source->widget));
  if (auto const visual = gdk_screen_get_rgba_visual (gtk_widget_get_screen (icon)))
    gtk_widget_set_visual (icon, visual);
  gtk_style_context_add_class (gtk_widget_get_style_context (icon), "terminal-tab-drag");

  tab = tab_new (page);
  tab_set_dragging (tab, true);
  auto const child = GTK_WIDGET (tab);
  g_object_set (child, "margin", ICON_MARGIN, nullptr);
  gtk_widget_set_size_request (child, int (width), -1);
  gtk_container_add (GTK_CONTAINER (icon), child);
  gtk_widget_show (child);
  gtk_widget_realize (icon);
  gdk_window_set_pass_through (gtk_widget_get_window (icon), true);

  toplevel = gtk_widget_get_toplevel (source->widget);
  g_object_add_weak_pointer (G_OBJECT (toplevel), reinterpret_cast<void**> (&toplevel));
  key_id = g_signal_connect (toplevel, "key-press-event", G_CALLBACK (+[] (GtkWidget *, GdkEventKey *event) -> gboolean {
    if (session && event->keyval == GDK_KEY_Escape)
      session->cancel ();
    return true;
  }), nullptr);
  focus_id = g_signal_connect (source->widget, "grab-broken-event", G_CALLBACK (+[] () -> gboolean {
    if (session)
      session->cancel ();
    return false;
  }), nullptr);
}

DragSession::~DragSession ()
{
  resize_animation.reset ();
  gtk_widget_destroy (icon);
  if (toplevel) {
    g_signal_handler_disconnect (toplevel, key_id);
    g_signal_handler_disconnect (source->widget, focus_id);
    g_object_remove_weak_pointer (G_OBJECT (toplevel), reinterpret_cast<void**> (&toplevel));
  }
  if (target)
    target->drag_leave ();
  g_object_unref (page);
}

void
DragSession::place ()
{
  gtk_window_move (GTK_WINDOW (icon), int (round (root_x - hotspot_x)) - ICON_MARGIN, int (round (root_y - hotspot_y)) - ICON_MARGIN);
}

/* The tab gets the size that it will have where it is */
void
DragSession::resize (int new_width)
{
  if (new_width == target_width)
    return;
  target_width = new_width;
  resize_animation = std::make_shared<Animation> (
    source->widget, width, new_width, ICON_RESIZE_DURATION, [this] (double value) {
      hotspot_x = hotspot_x / width * value;
      width = value;
      gtk_widget_set_size_request (GTK_WIDGET (tab), int (round (width)), -1);
      gtk_window_resize (GTK_WINDOW (icon), 1, 1);
      place ();
    });
  resize_animation->play ();
}

static Box *
find_box (GtkWidget *widget)
{
  if (TERMINAL_IS_TAB_BOX (widget))
    return TERMINAL_TAB_BOX (widget)->impl;
  Box *res = nullptr;
  if (GTK_IS_CONTAINER (widget)) {
    gs_free_list auto children = gtk_container_get_children (GTK_CONTAINER (widget));
    for (auto l = children; l && !res; l = l->next)
      res = find_box (GTK_WIDGET (l->data));
  }
  return res;
}

void
DragSession::motion (int x, int y)
{
  root_x = x;
  root_y = y;
  place ();
  gtk_widget_show (icon);

  auto const window = static_cast<GtkWidget*> (terminal_macos_window_below_pointer (icon));
  auto box = window && TERMINAL_IS_WINDOW (window) ? find_box (window) : nullptr;
  if (box && !box->contains_root (x, y))
    box = nullptr;

  if (target && target != box)
    std::exchange (target, nullptr)->drag_leave ();
  if (box) {
    target = box;
    double widget_x, widget_y;
    event_position (box->widget, x, y, &widget_x, &widget_y);
    box->drag_motion (widget_x);
  }
}

void
DragSession::drop ()
{
  // Nothing of this may refer to the session afterwards
  auto const from = source;
  auto to = std::exchange (target, nullptr);
  auto const window = static_cast<GtkWidget*> (terminal_macos_window_below_pointer (icon));
  auto const x = root_x, y = root_y;
  auto const from_window = TERMINAL_WINDOW (toplevel);
  gs_unref_object auto const screen = TERMINAL_SCREEN (g_object_ref (page));
  auto const from_notebook = from->notebook;
  session.reset ();

  auto position = -1;
  if (to) {
    position = to->replace_placeholder ();
  } else if (window && TERMINAL_IS_WINDOW (window)) {
    // On the terminal it gets the last tab
    auto const box = find_box (window);
    int origin_x, origin_y;
    GtkAllocation a;
    auto const content = GTK_WIDGET (box->notebook);
    gtk_widget_get_allocation (content, &a);
    gdk_window_get_origin (gtk_widget_get_window (content), &origin_x, &origin_y);
    if (!gtk_widget_get_has_window (content)) {
      origin_x += a.x;
      origin_y += a.y;
    }
    if (x >= origin_x && x < origin_x + a.width && y >= origin_y && y < origin_y + a.height)
      to = box;
  }

  if (!to) {
    terminal_window_detach_screen (from_window, screen, x, y);
    return;
  }

  if (to->notebook == from_notebook) {
    to->block_notebook = true;
    auto const child = get_child (screen);
    gtk_notebook_reorder_child (from_notebook, child, position);
    to->block_notebook = false;
    to->page_added (screen);
    gtk_notebook_set_current_page (from_notebook, gtk_notebook_page_num (from_notebook, child));
    gtk_widget_grab_focus (GTK_WIDGET (from_notebook));
    return;
  }

  auto const to_widget = gtk_widget_get_toplevel (to->widget);
  // The tab may already be there, see page_added()
  terminal_window_move_screen (from_window, TERMINAL_WINDOW (to_widget), screen, position);
  if (position < 0)
    gtk_notebook_reorder_child (to->notebook, get_child (screen), -1);
  gtk_window_present_with_time (GTK_WINDOW (to_widget), gtk_get_current_event_time ());
  gtk_widget_grab_focus (GTK_WIDGET (screen));
}

void
DragSession::cancel ()
{
  auto const from = source;
  gs_unref_object auto const screen = TERMINAL_SCREEN (g_object_ref (page));
  session.reset ();
  from->session_ended (true, screen);
}

/* The rest */

void
Box::unmapped ()
{
  if (session && (session->source == this || session->target == this)) {
    if (session->source == this && gtk_widget_in_destruction (gtk_widget_get_toplevel (widget)))
      session.reset ();
    else if (session->source == this)
      session->cancel ();
    else
      std::exchange (session->target, nullptr)->drag_leave ();
  }
  if (dragging && !indirect_reordering)
    end_drag_reordering ();
  pressed_tab = nullptr;
  middle_clicked_tab = nullptr;
  end_autoscroll ();
  set_drop_target (nullptr);
  force_end_reordering ();
  // Animations need a mapped widget
  for (auto const info : Infos (tabs)) {
    if (index_of (info) >= 0 && info->appear_animation) {
      auto const animation = info->appear_animation;
      animation->skip ();
    }
  }
  if (auto const animation = resize_animation)
    animation->skip ();
  if (auto const animation = scroll_animation)
    animation->skip ();
  inside = false;
  update_hover ();
}

void
Box::forall (GtkCallback callback, void *data)
{
  for (auto const info : Infos (tabs))
    callback (GTK_WIDGET (info->tab), data);
}

void
Box::direction_changed ()
{
  auto const upper = gtk_adjustment_get_upper (adjustment);
  gtk_adjustment_set_value (adjustment, upper - page_size () - previous_value);
}

void
Box::set_notebook (GtkNotebook *notebook_)
{
  notebook = notebook_;
  g_object_add_weak_pointer (G_OBJECT (notebook), reinterpret_cast<void**> (&notebook));

  auto const data = G_OBJECT (widget);
  g_signal_connect_object (notebook, "page-added", G_CALLBACK (+[] (GtkNotebook *, GtkWidget *child, guint, TerminalTabBox *box) {
    box->impl->page_added (get_page (child));
  }), data, GConnectFlags (0));
  g_signal_connect_object (notebook, "page-removed", G_CALLBACK (+[] (GtkNotebook *, GtkWidget *child, guint, TerminalTabBox *box) {
    if (auto const page = get_page (child))
      box->impl->page_removed (page);
  }), data, GConnectFlags (0));
  g_signal_connect_object (notebook, "page-reordered", G_CALLBACK (+[] (GtkNotebook *, GtkWidget *child, guint, TerminalTabBox *box) {
    box->impl->page_reordered (get_page (child));
  }), data, GConnectFlags (0));
  g_signal_connect_object (notebook, "switch-page", G_CALLBACK (+[] (GtkNotebook *, GtkWidget *child, guint, TerminalTabBox *box) {
    box->impl->select (get_page (child));
  }), data, G_CONNECT_AFTER);

  for (auto i = 0; i < gtk_notebook_get_n_pages (notebook); ++i)
    page_added (get_page (gtk_notebook_get_nth_page (notebook, i)));
}

void
Box::clear ()
{
  if (session && session->source == this)
    session.reset ();
  if (session && session->target == this)
    session->target = nullptr;
  end_autoscroll ();
  set_drop_target (nullptr);
  resize_animation.reset ();
  scroll_animation.reset ();
  reorder_animation.reset ();
  while (!tabs.empty ())
    free_info (tabs.back ());
  if (notebook) {
    g_signal_handlers_disconnect_by_data (notebook, widget);
    g_object_remove_weak_pointer (G_OBJECT (notebook), reinterpret_cast<void**> (&notebook));
    notebook = nullptr;
  }
}

G_DEFINE_TYPE (TerminalTabBox, terminal_tab_box, GTK_TYPE_CONTAINER)

static void
terminal_tab_box_init (TerminalTabBox *box)
{
  auto const widget = GTK_WIDGET (box);
  box->impl = new Box (widget);
  gtk_widget_set_has_window (widget, true);
  gtk_widget_set_can_focus (widget, true);
  // Only to know what is above
  gtk_drag_dest_set (widget, GtkDestDefaults (0), nullptr, 0, GdkDragAction (0));
  gtk_drag_dest_set_track_motion (widget, true);
}

static void
terminal_tab_box_destroy (GtkWidget *widget)
{
  TERMINAL_TAB_BOX (widget)->impl->clear ();
  GTK_WIDGET_CLASS (terminal_tab_box_parent_class)->destroy (widget);
}

static void
terminal_tab_box_finalize (GObject *object)
{
  delete TERMINAL_TAB_BOX (object)->impl;
  G_OBJECT_CLASS (terminal_tab_box_parent_class)->finalize (object);
}

static void
terminal_tab_box_realize (GtkWidget *widget)
{
  GtkAllocation a;
  GdkWindowAttr attributes { };
  gtk_widget_set_realized (widget, true);
  gtk_widget_get_allocation (widget, &a);
  attributes.x = a.x;
  attributes.y = a.y;
  attributes.width = a.width;
  attributes.height = a.height;
  attributes.window_type = GDK_WINDOW_CHILD;
  attributes.wclass = GDK_INPUT_OUTPUT;
  attributes.visual = gtk_widget_get_visual (widget);
  attributes.event_mask = gtk_widget_get_events (widget) | GDK_BUTTON_PRESS_MASK | GDK_BUTTON_RELEASE_MASK |
                          GDK_POINTER_MOTION_MASK | GDK_ENTER_NOTIFY_MASK | GDK_LEAVE_NOTIFY_MASK |
                          GDK_SCROLL_MASK | GDK_SMOOTH_SCROLL_MASK;
  auto const window = gdk_window_new (gtk_widget_get_parent_window (widget), &attributes,
                                      GDK_WA_X | GDK_WA_Y | GDK_WA_VISUAL);
  gtk_widget_set_window (widget, window);
  gtk_widget_register_window (widget, window);
  TERMINAL_TAB_BOX (widget)->impl->forall ([] (GtkWidget *child, void *data) {
    gtk_widget_set_parent_window (child, static_cast<GdkWindow*> (data));
  }, window);
}

static void
terminal_tab_box_unmap (GtkWidget *widget)
{
  auto const impl = TERMINAL_TAB_BOX (widget)->impl;
  auto const focus = gtk_widget_has_focus (widget);
  impl->unmapped ();
  GTK_WIDGET_CLASS (terminal_tab_box_parent_class)->unmap (widget);
  if (focus && impl->notebook && !gtk_widget_in_destruction (widget))
    gtk_widget_grab_focus (GTK_WIDGET (impl->notebook));
}

static void
terminal_tab_box_get_preferred_width (GtkWidget *widget, int *minimum, int *natural)
{
  *minimum = *natural = 1;
}

static void
terminal_tab_box_get_preferred_height (GtkWidget *widget, int *minimum, int *natural)
{
  *minimum = *natural = TERMINAL_TAB_BOX (widget)->impl->measure_height ();
}

static void
terminal_tab_box_size_allocate (GtkWidget *widget, GtkAllocation *allocation)
{
  gtk_widget_set_allocation (widget, allocation);
  if (gtk_widget_get_realized (widget))
    gdk_window_move_resize (gtk_widget_get_window (widget), allocation->x, allocation->y,
                            allocation->width, allocation->height);
  TERMINAL_TAB_BOX (widget)->impl->size_allocate (*allocation);
  gtk_widget_queue_draw (widget);
}

static gboolean
terminal_tab_box_draw (GtkWidget *widget, cairo_t *cr)
{
  if (gtk_cairo_should_draw_window (cr, gtk_widget_get_window (widget)))
    TERMINAL_TAB_BOX (widget)->impl->draw (cr);
  return false;
}

static void
terminal_tab_box_forall (GtkContainer *container, gboolean internals, GtkCallback callback, void *data)
{
  if (internals && TERMINAL_TAB_BOX (container)->impl)
    TERMINAL_TAB_BOX (container)->impl->forall (callback, data);
}

static void
terminal_tab_box_remove (GtkContainer *container, GtkWidget *child)
{
}

static gboolean
terminal_tab_box_focus (GtkWidget *widget, GtkDirectionType direction)
{
  if (gtk_widget_has_focus (widget))
    return false;
  gtk_widget_grab_focus (widget);
  return true;
}

static gboolean
terminal_tab_box_popup_menu (GtkWidget *widget)
{
  g_signal_emit (widget, box_signals[BOX_SHOW_MENU], 0, nullptr);
  return true;
}

static gboolean
terminal_tab_box_drag_motion (GtkWidget *widget, GdkDragContext *context, int x, int y, guint time)
{
  TERMINAL_TAB_BOX (widget)->impl->set_drop_x (x);
  gdk_drag_status (context, GdkDragAction (0), time);
  return true;
}

static void
terminal_tab_box_direction_changed (GtkWidget *widget, GtkTextDirection previous)
{
  if (gtk_widget_get_direction (widget) != previous)
    TERMINAL_TAB_BOX (widget)->impl->direction_changed ();
  GTK_WIDGET_CLASS (terminal_tab_box_parent_class)->direction_changed (widget, previous);
}

template<typename Event, bool (Box::*handler) (Event*)>
static gboolean
box_event (GtkWidget *widget, Event *event)
{
  return (TERMINAL_TAB_BOX (widget)->impl->*handler) (event);
}

static void
terminal_tab_box_class_init (TerminalTabBoxClass *klass)
{
  auto const widget_class = GTK_WIDGET_CLASS (klass);
  auto const container_class = GTK_CONTAINER_CLASS (klass);
  G_OBJECT_CLASS (klass)->finalize = terminal_tab_box_finalize;
  widget_class->destroy = terminal_tab_box_destroy;
  widget_class->realize = terminal_tab_box_realize;
  widget_class->unmap = terminal_tab_box_unmap;
  widget_class->get_preferred_width = terminal_tab_box_get_preferred_width;
  widget_class->get_preferred_height = terminal_tab_box_get_preferred_height;
  widget_class->size_allocate = terminal_tab_box_size_allocate;
  widget_class->draw = terminal_tab_box_draw;
  widget_class->focus = terminal_tab_box_focus;
  widget_class->popup_menu = terminal_tab_box_popup_menu;
  widget_class->drag_motion = terminal_tab_box_drag_motion;
  widget_class->drag_leave = [] (GtkWidget *widget, GdkDragContext *, guint) {
    TERMINAL_TAB_BOX (widget)->impl->drop_leave ();
  };
  widget_class->direction_changed = terminal_tab_box_direction_changed;
  widget_class->button_press_event = box_event<GdkEventButton, &Box::button_press>;
  widget_class->button_release_event = box_event<GdkEventButton, &Box::button_release>;
  widget_class->motion_notify_event = box_event<GdkEventMotion, &Box::motion>;
  widget_class->enter_notify_event = box_event<GdkEventCrossing, &Box::crossing>;
  widget_class->leave_notify_event = box_event<GdkEventCrossing, &Box::crossing>;
  widget_class->scroll_event = box_event<GdkEventScroll, &Box::scroll>;
  widget_class->key_press_event = box_event<GdkEventKey, &Box::key_press>;
  container_class->forall = terminal_tab_box_forall;
  container_class->remove = terminal_tab_box_remove;
  gtk_widget_class_set_css_name (widget_class, "terminal-tab-box");

  box_signals[BOX_CLOSE_SCREEN] =
    g_signal_new (I_("close-screen"), G_OBJECT_CLASS_TYPE (klass), G_SIGNAL_RUN_LAST, 0,
                  nullptr, nullptr, g_cclosure_marshal_VOID__OBJECT, G_TYPE_NONE, 1, TERMINAL_TYPE_SCREEN);
  box_signals[BOX_SHOW_MENU] =
    g_signal_new (I_("show-menu"), G_OBJECT_CLASS_TYPE (klass), G_SIGNAL_RUN_LAST, 0,
                  nullptr, nullptr, g_cclosure_marshal_VOID__POINTER, G_TYPE_NONE, 1, G_TYPE_POINTER);
}

/* TerminalTabBar */

struct _TerminalTabBar {
  GtkBox parent_instance;
  GtkWidget *box;
  GtkWidget *action_box;
};

enum { BAR_CLOSE_SCREEN, BAR_SHOW_MENU, N_BAR_SIGNALS };
static guint bar_signals[N_BAR_SIGNALS];

G_DEFINE_TYPE (TerminalTabBar, terminal_tab_bar, GTK_TYPE_BOX)

static void
terminal_tab_bar_init (TerminalTabBar *bar)
{
  // For the background of the header bar
  gtk_style_context_add_class (gtk_widget_get_style_context (GTK_WIDGET (bar)), GTK_STYLE_CLASS_TITLEBAR);
  gtk_widget_set_no_show_all (GTK_WIDGET (bar), true);

  bar->box = GTK_WIDGET (g_object_new (TERMINAL_TYPE_TAB_BOX, nullptr));
  gtk_box_pack_start (GTK_BOX (bar), bar->box, true, true, 0);
  gtk_widget_show (bar->box);

  bar->action_box = gtk_box_new (GTK_ORIENTATION_HORIZONTAL, 0);
  gtk_style_context_add_class (gtk_widget_get_style_context (bar->action_box), "end-action");
  gtk_box_pack_end (GTK_BOX (bar), bar->action_box, false, false, 0);
  gtk_widget_show (bar->action_box);

  g_signal_connect_swapped (bar->box, "close-screen", G_CALLBACK (+[] (TerminalTabBar *b, TerminalScreen *screen) {
    g_signal_emit (b, bar_signals[BAR_CLOSE_SCREEN], 0, screen);
  }), bar);
  g_signal_connect_swapped (bar->box, "show-menu", G_CALLBACK (+[] (TerminalTabBar *b, GdkEvent *event) {
    g_signal_emit (b, bar_signals[BAR_SHOW_MENU], 0, event);
  }), bar);
}

static void
terminal_tab_bar_class_init (TerminalTabBarClass *klass)
{
  gtk_widget_class_set_css_name (GTK_WIDGET_CLASS (klass), "terminal-tab-bar");

  bar_signals[BAR_CLOSE_SCREEN] =
    g_signal_new (I_("close-screen"), G_OBJECT_CLASS_TYPE (klass), G_SIGNAL_RUN_LAST, 0,
                  nullptr, nullptr, g_cclosure_marshal_VOID__OBJECT, G_TYPE_NONE, 1, TERMINAL_TYPE_SCREEN);
  bar_signals[BAR_SHOW_MENU] =
    g_signal_new (I_("show-menu"), G_OBJECT_CLASS_TYPE (klass), G_SIGNAL_RUN_LAST, 0,
                  nullptr, nullptr, g_cclosure_marshal_VOID__POINTER, G_TYPE_NONE, 1, G_TYPE_POINTER);
}

GtkWidget *
terminal_tab_bar_new (GtkNotebook *notebook)
{
  auto const bar = TERMINAL_TAB_BAR (g_object_new (TERMINAL_TYPE_TAB_BAR, nullptr));
  TERMINAL_TAB_BOX (bar->box)->impl->set_notebook (notebook);
  return GTK_WIDGET (bar);
}

GtkWidget *
terminal_tab_bar_get_action_box (TerminalTabBar *bar)
{
  return bar->action_box;
}

void
terminal_tab_bar_set_position (TerminalTabBar *bar,
                               GtkPositionType position)
{
  auto const context = gtk_widget_get_style_context (GTK_WIDGET (bar));
  if (position == GTK_POS_BOTTOM)
    gtk_style_context_add_class (context, GTK_STYLE_CLASS_BOTTOM);
  else
    gtk_style_context_remove_class (context, GTK_STYLE_CLASS_BOTTOM);
}
