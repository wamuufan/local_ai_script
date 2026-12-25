#!/usr/bin/env python3
"""
localai-viewer — Ultra-lightweight native WebKitGTK kiosk/app window
No address bar, no navigation buttons, no Ctrl+S web-save dialog.
Automatically detects and sets window & taskbar icon from web app favicon.
"""
import sys
import os

# A private runtime directory; the display socket is given by absolute path
if not os.path.isdir(os.environ.get("XDG_RUNTIME_DIR", "")):
    os.environ["XDG_RUNTIME_DIR"] = "/tmp/localai-runtime"
    os.makedirs("/tmp/localai-runtime", mode=0o700, exist_ok=True)

url = sys.argv[1] if len(sys.argv) > 1 else "http://localhost:8188"
title = sys.argv[2] if len(sys.argv) > 2 else "LocalAI App"
app_id = sys.argv[3] if len(sys.argv) > 3 else "localai-viewer"
initial_icon = sys.argv[4] if len(sys.argv) > 4 else None

import gi
gi.require_version('GLib', '2.0')
from gi.repository import GLib

# Set Wayland app_id (must match .desktop filename for KDE/GNOME taskbar icon)
GLib.set_prgname(app_id)
GLib.set_application_name(title)

gtk_version = None
for wk_ver in ['4.1', '4.0']:
    try:
        gi.require_version('WebKit2', wk_ver)
        gi.require_version('Gtk', '3.0')
        gtk_version = 3
        break
    except (ValueError, AttributeError):
        pass

if not gtk_version:
    try:
        gi.require_version('WebKit', '6.0')
        gi.require_version('Gtk', '4.0')
        gtk_version = 4
    except (ValueError, AttributeError):
        sys.stderr.write("Error: Required WebKitGTK libraries (gir1.2-webkit2-4.1 or gir1.2-webkit-6.0) not found.\n")
        sys.exit(1)

if gtk_version == 3:
    from gi.repository import Gtk, Gdk, WebKit2, GLib

    win = Gtk.Window(title=title)
    win.set_default_size(1440, 920)
    win.set_position(Gtk.WindowPosition.CENTER)
    win.set_wmclass(app_id, app_id)
    win.set_role(app_id)

    # Set initial icon if provided
    if initial_icon and os.path.isfile(initial_icon):
        try:
            win.set_icon_from_file(initial_icon)
        except Exception:
            pass

    WebKit2.WebContext.get_default().set_cache_model(WebKit2.CacheModel.DOCUMENT_VIEWER)
    view = WebKit2.WebView()
    settings = view.get_settings()
    settings.set_enable_webgl(True)
    settings.set_enable_smooth_scrolling(True)
    settings.set_enable_developer_extras(False)
    settings.set_hardware_acceleration_policy(WebKit2.HardwareAccelerationPolicy.ON_DEMAND)
    settings.set_enable_page_cache(False)

    # Automatically set window & taskbar icon when web app favicon loads
    def on_favicon_changed(web_view, pspec):
        try:
            surface = web_view.get_favicon()
            if surface:
                w = surface.get_width()
                h = surface.get_height()
                if w > 0 and h > 0:
                    pixbuf = Gdk.pixbuf_get_from_surface(surface, 0, 0, w, h)
                    if pixbuf:
                        win.set_icon(pixbuf)
        except Exception:
            pass

    view.connect("notify::favicon", on_favicon_changed)

    # Keyboard shortcuts helper
    def on_key_press(widget, event):
        keyval = event.keyval
        state = event.state

        # F11: Fullscreen toggle
        if keyval == Gdk.KEY_F11:
            if getattr(win, 'is_fullscreen', False):
                win.unfullscreen()
                win.is_fullscreen = False
            else:
                win.fullscreen()
                win.is_fullscreen = True
            return True

        # F5 or Ctrl+R: Reload
        ctrl = bool(state & Gdk.ModifierType.CONTROL_MASK)
        if keyval == Gdk.KEY_F5 or (ctrl and keyval in (Gdk.KEY_r, Gdk.KEY_R)):
            view.reload()
            return True

        # Ctrl + / Ctrl - : Zoom
        if ctrl and keyval in (Gdk.KEY_plus, Gdk.KEY_equal, Gdk.KEY_KP_Add):
            view.set_zoom_level(view.get_zoom_level() + 0.1)
            return True
        if ctrl and keyval in (Gdk.KEY_minus, Gdk.KEY_KP_Subtract):
            view.set_zoom_level(max(0.2, view.get_zoom_level() - 0.1))
            return True
        if ctrl and keyval in (Gdk.KEY_0, Gdk.KEY_KP_0):
            view.set_zoom_level(1.0)
            return True

        # Pass all other keys (including Ctrl+S) directly to the web view
        return False

    win.is_fullscreen = False
    win.connect("key-press-event", on_key_press)
    win.connect("destroy", Gtk.main_quit)

    win.add(view)
    view.load_uri(url)
    win.show_all()
    Gtk.main()

else:
    # GTK 4 + WebKit 6.0
    from gi.repository import Gtk, Gdk, WebKit, GLib

    clean_id = "".join(c if c.isalnum() or c == "-" else "-" for c in app_id).strip("-") or "viewer"
    app = Gtk.Application(application_id=f"com.localai.{clean_id}")

    def on_activate(application):
        win = Gtk.ApplicationWindow(application=application, title=title)
        win.set_default_size(1440, 920)
        win._is_fullscreen = False

        view = WebKit.WebView()
        settings = view.get_settings()
        settings.set_enable_webgl(True)
        settings.set_enable_smooth_scrolling(True)
        settings.set_enable_developer_extras(False)
        settings.set_enable_page_cache(False)

        # Keyboard shortcuts helper
        key_controller = Gtk.EventControllerKey.new()

        def on_key_pressed(controller, keyval, keycode, state):
            # F11: Fullscreen toggle
            if keyval == Gdk.KEY_F11:
                is_fs = win.is_fullscreen() if callable(getattr(win, "is_fullscreen", None)) else getattr(win, "_is_fullscreen", False)
                if is_fs:
                    win.unfullscreen()
                    win._is_fullscreen = False
                else:
                    win.fullscreen()
                    win._is_fullscreen = True
                return True

            # F5 or Ctrl+R: Reload
            ctrl = bool(state & Gdk.ModifierType.CONTROL_MASK)
            if keyval == Gdk.KEY_F5 or (ctrl and keyval in (Gdk.KEY_r, Gdk.KEY_R)):
                view.reload()
                return True

            # Ctrl + / Ctrl - : Zoom
            if ctrl and keyval in (Gdk.KEY_plus, Gdk.KEY_equal, Gdk.KEY_KP_Add):
                view.set_zoom_level(view.get_zoom_level() + 0.1)
                return True
            if ctrl and keyval in (Gdk.KEY_minus, Gdk.KEY_KP_Subtract):
                view.set_zoom_level(max(0.2, view.get_zoom_level() - 0.1))
                return True
            if ctrl and keyval in (Gdk.KEY_0, Gdk.KEY_KP_0):
                view.set_zoom_level(1.0)
                return True

            # Pass all other keys (including Ctrl+S) directly to the web view
            return False

        key_controller.connect("key-pressed", on_key_pressed)
        win.add_controller(key_controller)

        view.load_uri(url)
        win.set_child(view)
        win.present()

    app.connect("activate", on_activate)
    app.run(None)
