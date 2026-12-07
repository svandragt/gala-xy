namespace Gala.Plugins.Xy {
    /*
     * The on-screen list shown while Super+Left/Right steps through windows.
     *
     * WindowSwitcher freezes an MRU order for the duration of a run of
     * switches; without any feedback there's no way to tell how many more
     * presses reach a given window. This panel renders that frozen order as a
     * vertical list of window titles with the just-focused one highlighted, so
     * the rows above/below the highlight are literally the number of presses
     * away. It only fades in and out; WindowSwitcher owns all the timing —
     * when to show, when to hide, and the modifier-release poll that decides
     * that — since it's the one that knows whether a run is still live (or
     * focus moved for real, which drops the frozen order anyway).
     *
     * Everything is painted in one Cairo pass on a Gala.CanvasActor, the same
     * drawing path FocusRing uses — composing Clutter.Text children would mean
     * relying on rather more of the Mutter 46 vapi than this repo has proven.
     */
    internal class SwitcherPanelContent : Gala.CanvasActor {
        private const int RADIUS = 8;
        private const int ROW_RADIUS = 4;

        // Same fallback accent as FocusRing's, replaced with the real one from
        // Granite.Settings once xdg-desktop-portal is up.
        private Clutter.Color accent = { 0x64, 0xba, 0xff, 0xff };
        private string[] titles = {};
        private int highlighted = -1;

        public void set_accent (Gdk.RGBA rgba) {
            accent = {
                (uint8) Math.round (rgba.red * 255),
                (uint8) Math.round (rgba.green * 255),
                (uint8) Math.round (rgba.blue * 255),
                (uint8) Math.round (rgba.alpha * 255),
            };

            // See FocusRingContent.set_color: CanvasActor caches its Cogl
            // texture, so a repaint that isn't preceded by a resize needs an
            // explicit invalidate () or draw () never re-runs.
            content.invalidate ();
        }

        public void set_items (string[] titles, int highlighted) {
            this.titles = titles;
            this.highlighted = highlighted;
            content.invalidate ();
        }

        // The desktop-wide default font, so the list matches every other bit
        // of Pantheon chrome. Read once: org.gnome.desktop.interface is a base
        // dependency on elementary, so the key is always present.
        private static string? font_name = null;

        // A layout configured exactly like the one draw () renders with, so
        // SwitcherPanel can measure the widest title before sizing the actor.
        public static Pango.Layout create_layout (Cairo.Context cr) {
            if (font_name == null) {
                font_name = new GLib.Settings ("org.gnome.desktop.interface").get_string ("font-name");
                if (font_name == "") {
                    font_name = "Sans 10";
                }
            }

            var layout = Pango.cairo_create_layout (cr);
            layout.set_font_description (Pango.FontDescription.from_string (font_name));
            return layout;
        }

        protected override void draw (Cairo.Context cr, int width, int height) {
            cr.set_operator (Cairo.Operator.CLEAR);
            cr.paint ();
            cr.set_operator (Cairo.Operator.OVER);

            cr.set_source_rgba (0.0, 0.0, 0.0, 0.8);
            Gala.Drawing.Utilities.cairo_rounded_rectangle (cr, 0, 0, width, height, RADIUS);
            cr.fill ();

            var layout = create_layout (cr);
            layout.set_ellipsize (Pango.EllipsizeMode.END);
            layout.set_width ((width - 2 * Logic.PADDING - 2 * Logic.TEXT_PADDING) * Pango.SCALE);

            for (int i = 0; i < titles.length; i++) {
                double row_y = Logic.PADDING + i * Logic.ROW_HEIGHT;

                if (i == highlighted) {
                    cr.set_source_rgba (accent.red / 255.0, accent.green / 255.0,
                        accent.blue / 255.0, accent.alpha / 255.0);
                    Gala.Drawing.Utilities.cairo_rounded_rectangle (cr,
                        Logic.PADDING, row_y, width - 2 * Logic.PADDING, Logic.ROW_HEIGHT, ROW_RADIUS);
                    cr.fill ();
                }

                layout.set_text (titles[i], -1);
                int text_width, text_height;
                layout.get_pixel_size (out text_width, out text_height);

                cr.set_source_rgba (1.0, 1.0, 1.0, 1.0);
                cr.move_to (Logic.PADDING + Logic.TEXT_PADDING, row_y + (Logic.ROW_HEIGHT - text_height) / 2.0);
                Pango.cairo_show_layout (cr, layout);
            }
        }
    }

    public class SwitcherPanel : GLib.Object {
        private const uint FADE_IN_DURATION = 100;
        private const uint FADE_OUT_DURATION = 150;

        private Gala.WindowManager wm;
        private GLib.Settings settings;
        private SwitcherPanelContent panel;
        private uint portal_watch_id = 0;
        private ulong accent_color_id = 0;
        private uint hidden_id = 0;

        public SwitcherPanel (Gala.WindowManager wm) {
            this.wm = wm;
            settings = new GLib.Settings ("org.pantheon.desktop.gala.plugins.xy");

            panel = new SwitcherPanelContent ();
            panel.visible = false;
            panel.opacity = 0;
            wm.ui_group.add_child (panel);

            // Deferred until the portal is up, for the same reason as in
            // FocusRing's constructor.
            portal_watch_id = GLib.Bus.watch_name (
                GLib.BusType.SESSION, FocusRing.PORTAL_NAME, GLib.BusNameWatcherFlags.AUTO_START,
                () => {
                    if (accent_color_id != 0) {
                        return;
                    }

                    var granite_settings = Granite.Settings.get_default ();
                    panel.set_accent (granite_settings.accent_color);
                    accent_color_id = granite_settings.notify["accent-color"].connect (() => {
                        panel.set_accent (granite_settings.accent_color);
                    });
                }
            );
        }

        public void show_for (Gee.List<unowned Meta.Window> windows, int highlighted, int monitor) {
            if (!settings.get_boolean ("switcher-panel") || windows.size == 0) {
                return;
            }

            string[] titles = {};
            foreach (unowned var window in windows) {
                string? title = window.get_title ();
                titles += title != null ? title : "";
            }

            int width, height;
            measure (titles, out width, out height);

            panel.set_items (titles, highlighted);
            panel.set_size (width, height);
            position (width, height, monitor);

            // ui_group holds the focus ring too (until it reparents itself next
            // to the focused window's actor), so make sure the panel is on top
            // of whatever else this group is currently holding.
            wm.ui_group.set_child_above_sibling (panel, null);

            if (hidden_id != 0) {
                GLib.Source.remove (hidden_id);
                hidden_id = 0;
            }

            panel.visible = true;
            panel.save_easing_state ();
            panel.set_easing_duration (FADE_IN_DURATION);
            panel.opacity = 255;
            panel.restore_easing_state ();
        }

        public void hide () {
            if (!panel.visible || hidden_id != 0) {
                return;
            }

            panel.save_easing_state ();
            panel.set_easing_duration (FADE_OUT_DURATION);
            panel.opacity = 0;
            panel.restore_easing_state ();

            // Hide only once the fade has actually run; a timeout rather than a
            // transitions_completed handler so there's exactly one source id to
            // cancel if a new switch comes in mid-fade.
            hidden_id = GLib.Timeout.add (FADE_OUT_DURATION, () => {
                hidden_id = 0;
                panel.visible = false;
                return GLib.Source.REMOVE;
            });
        }

        // Widest title (capped) decides the width; one row per window decides
        // the height. Measured against a throwaway 1x1 surface with the same
        // layout settings draw () uses, so the text can't come out wider than
        // what was reserved for it.
        private void measure (string[] titles, out int width, out int height) {
            int text_width = 0;

            var surface = new Cairo.ImageSurface (Cairo.Format.ARGB32, 1, 1);
            var cr = new Cairo.Context (surface);
            var layout = SwitcherPanelContent.create_layout (cr);
            foreach (unowned string title in titles) {
                layout.set_text (title, -1);
                int w, h;
                layout.get_pixel_size (out w, out h);
                if (w > text_width) {
                    text_width = w;
                }
            }

            Logic.panel_size (text_width, titles.length, out width, out height);
        }

        // Centred on the run's latched monitor — the one the user was looking
        // at when they started switching. WindowSwitcher holds it fixed for the
        // whole run so the panel doesn't hop displays as focus crosses them;
        // primary is the fallback if that window reported no monitor.
        private void position (int width, int height, int monitor) {
            var display = wm.get_display ();
            if (monitor < 0) {
                monitor = display.get_primary_monitor ();
            }

            var geometry = display.get_monitor_geometry (monitor);
            panel.set_position (
                geometry.x + (geometry.width - width) / 2,
                geometry.y + (geometry.height - height) / 2
            );
        }

        public void destroy () {
            if (hidden_id != 0) {
                GLib.Source.remove (hidden_id);
                hidden_id = 0;
            }

            if (portal_watch_id != 0) {
                GLib.Bus.unwatch_name (portal_watch_id);
                portal_watch_id = 0;
            }

            if (accent_color_id != 0) {
                Granite.Settings.get_default ().disconnect (accent_color_id);
                accent_color_id = 0;
            }

            panel.destroy ();
        }
    }
}
