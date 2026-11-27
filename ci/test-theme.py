#!/usr/bin/env python3
"""CI: the apps follow the desktop's appearance (apps/common/systheme.py). Run under Xvfb:
    xvfb-run -a -s "-screen 0 1280x860x24" python3 ci/test-theme.py <repo root> [screenshot dir]
The desktop is faked: gdbus (portal Settings.ReadOne/Read and `monitor`) and gsettings read a state file; KDE's
kdeglobals and a GTK theme's gtk.css are written to a scratch HOME. Scenarios:
  GNOME light, default accent | GNOME dark + purple accent (portal) | KDE Breeze Dark (kdeglobals) | a GTK 3 theme's
  colours (gtk.css @define-color) | live: light -> dark + green accent while the window is open (portal SettingChanged)
Checks: detection, text contrast of every role, and after the live switch no Tk widget or tag keeps a colour of the
old palette and the ttk styles carry the new one. osxLOQ Setup, on two of its pages, for each scenario.
"""
import os, shutil, subprocess, sys, tempfile, time

R = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else ".")
SHOTS = sys.argv[2] if len(sys.argv) > 2 else None
T = tempfile.mkdtemp(prefix="theme-test.")
BIN, HOME, STATE = os.path.join(T, "bin"), os.path.join(T, "home"), os.path.join(T, "state")
os.makedirs(BIN); os.makedirs(os.path.join(HOME, ".config"))
fails, n = [], 0


def ok(cond, what, detail=""):
    global n
    n += 1
    print(("ok    " if cond else "FAIL  ") + what + ("" if cond or not detail else f"\n      {detail}"), flush=True)
    if not cond:
        fails.append(what)


# --- fake desktop: state file "scheme accent gtk-theme" (scheme 0/1/2 as the portal; accent r,g,b or -)
open(os.path.join(BIN, "gdbus"), "w").write(f"""#!/bin/bash
S={STATE}
read -r scheme accent theme < "$S"
if [ "$1" = monitor ]; then
    last=$(stat -c %Y.%s "$S")
    while sleep 0.2; do now=$(stat -c %Y.%s "$S"); [ "$now" != "$last" ] || continue; last=$now
        read -r scheme accent theme < "$S"
        echo "/org/freedesktop/portal/desktop: org.freedesktop.portal.Settings.SettingChanged ('org.freedesktop.appearance', 'color-scheme', <uint32 $scheme>)"
    done
fi
case "$*" in
  *ReadOne*color-scheme*) echo "(<uint32 $scheme>,)" ;;
  *ReadOne*accent-color*) [ "$accent" = - ] && exit 1; echo "(<($(echo $accent | sed 's/,/, /g'))>,)" ;;
  *) exit 1 ;;
esac
""")
open(os.path.join(BIN, "gsettings"), "w").write(f"""#!/bin/bash
read -r scheme accent theme < {STATE}
case "$3" in
  color-scheme) [ "$scheme" = 1 ] && echo "'prefer-dark'" || echo "'default'" ;;
  gtk-theme) echo "'$theme'" ;;
  font-name) echo "'DejaVu Sans 11'" ;;
  monospace-font-name) echo "'DejaVu Sans Mono 10'" ;;
  accent-color) echo "'blue'" ;;
  *) echo "No such key" ;;
esac
""")
for f in ("gdbus", "gsettings"):
    os.chmod(os.path.join(BIN, f), 0o755)
os.environ.update(PATH=BIN + ":" + os.environ["PATH"], HOME=HOME, XDG_CONFIG_HOME=os.path.join(HOME, ".config"),
                  XDG_DATA_HOME=os.path.join(HOME, ".local", "share"), XDG_DATA_DIRS="/nonexistent",
                  XDG_CURRENT_DESKTOP="GNOME", OSXLOQ_KIT_DIR=os.path.join(T, "kits"))
os.makedirs(os.path.join(T, "kits"))
os.symlink(os.path.join(R, "opencore-kit"), os.path.join(T, "kits", "opencore"))
os.symlink(os.path.join(R, "tahoe-kit"), os.path.join(T, "kits", "tahoe"))
os.environ.pop("GTK_THEME", None)


def state(scheme, accent="-", theme="Adwaita"):
    with open(STATE, "w") as f:
        f.write(f"{scheme} {accent} {theme}\n")
    time.sleep(0.05)


sys.path[:0] = [os.path.join(R, "apps", "common"), os.path.join(R, "apps", "osxloq-setup")]
import systheme  # noqa: E402
import tkinter as tk  # noqa: E402
import osxloq_setup  # noqa: E402
# (name, class, page): the one app, on a "this laptop" page and on the installer-USB build page
APPS = [("osxloq-setup-opencore", osxloq_setup.App, "opencore"), ("osxloq-setup-build", osxloq_setup.App, "build")]


def contrasts(c, label):
    C = systheme.contrast
    checks = [("fg on bg", C(c["fg"], c["bg"]), 4.5), ("fg on panel", C(c["fg"], c["panel"]), 4.5),
              ("muted text on panel", C(c["mute"], c["panel"]), 3.5), ("sidebar text", C(c["sidefg"], c["side"]), 4.5),
              ("accent button text", C(c["selfg"], c["sel"]), 3), ("ok on panel", C(c["ok"], c["panel"]), 3.5),
              ("warn on panel", C(c["warn"], c["panel"]), 3.5), ("bad on panel", C(c["bad"], c["panel"]), 3.5),
              ("log text", C(c["logfg"], c["logbg"]), 4.5), ("log command colour", C(c["logcmd"], c["logbg"]), 4.5)]
    low = [f"{w} {v:.1f} < {m}" for w, v, m in checks if v < m]
    ok(not low, f"{label}: text contrast of every role", "; ".join(low))
    ok(len(set(c.values())) == len(c), f"{label}: palette entries all distinct (recolouring by value is unambiguous)")


def shot(name):
    if SHOTS and shutil.which("import"):
        os.makedirs(SHOTS, exist_ok=True)
        subprocess.run(["import", "-window", "root", os.path.join(SHOTS, name + ".png")], check=False)


def close(app):
    for i in app.tk.call("after", "info"):
        app.after_cancel(i)
    app.destroy()


def open_app(cls, page=None):
    app = cls()
    app.update()
    if page:
        app.show(page); app.update()
    return app


def pump(app, secs):
    end = time.time() + secs
    while time.time() < end:
        app.update(); time.sleep(0.05)


def stale_colours(app, old, new):
    """Tk widget options and tags still holding an old-palette colour that changed."""
    gone = {v for k, v in old.items() if new.get(k) != v} - set(new.values())
    left = []
    for w in systheme._walk(app):
        for o in systheme.COLOUR_OPTS:
            try:
                v = str(w.cget(o)).lower()
            except Exception:
                continue
            if v in gone:
                left.append(f"{w.winfo_class()} {o}={v}")
        if w.winfo_class() == "Text":
            for tag in w.tag_names():
                v = str(w.tag_cget(tag, "foreground")).lower()
                if v in gone:
                    left.append(f"Text tag {tag}={v}")
    return left


# ------------------------------------------------------------------------------------------- scenarios
def scenario(label, desk="GNOME", page=None):
    os.environ["XDG_CURRENT_DESKTOP"] = desk
    a = systheme.read_appearance(); c = systheme.palette(a)
    print(f"== {label}: {'dark' if a['dark'] else 'light'}, accent {c['sel']} ({', '.join(a['source'])})")
    contrasts(c, label)
    if not (a["kde"] or a["gtk"]):     # the built-in Adwaita-like palettes aim higher than a third-party theme must
        ok(systheme.contrast(c["fg"], c["bg"]) >= 7 and systheme.contrast(c["logfg"], c["logbg"]) >= 7,
           f"{label}: built-in palette text at 7:1 or better")
    for name, cls, pg in APPS:
        app = open_app(cls, page or pg)
        ok(str(app.cget("bg")).lower() == c["bg"], f"{label}: {name} window background = palette bg")
        ok(app.theme.dark == a["dark"], f"{label}: {name} sees {'dark' if a['dark'] else 'light'}")
        shot(f"{name}-{label.replace(' ', '-').lower()}")
        close(app)
    return a, c


state(2)
a, c = scenario("GNOME light")
ok(not a["dark"] and c["sel"] == systheme.DEFAULT_ACCENT.lower(), "GNOME light: light, Adwaita blue")
ok(a["font"] == ("DejaVu Sans", 11), "system UI font read (gsettings font-name)", str(a["font"]))

state(1, "0.569,0.255,0.675")
a, c = scenario("GNOME dark purple")
ok(a["dark"] and c["sel"] == "#9141ac", "portal: dark + purple accent (0.569,0.255,0.675)", f"{a['dark']} {c['sel']}")

kde = os.path.join(HOME, ".config", "kdeglobals")
open(kde, "w").write("""[General]
ColorScheme=BreezeDark
font=Noto Sans,10,-1,5,50,0,0,0,0,0
fixed=Hack,9,-1,5,50,0,0,0,0,0

[Colors:Window]
BackgroundNormal=32,35,38
BackgroundAlternate=41,44,48
ForegroundNormal=252,252,252
ForegroundInactive=161,169,177

[Colors:View]
BackgroundNormal=20,22,24
BackgroundAlternate=29,31,34
ForegroundNormal=252,252,252
ForegroundPositive=39,174,96
ForegroundNeutral=246,116,0
ForegroundNegative=218,68,83

[Colors:Header]
BackgroundNormal=41,44,48

[Colors:Button]
BackgroundNormal=41,44,48

[Colors:Selection]
BackgroundNormal=61,174,233
ForegroundNormal=252,252,252
""")
state(0)
a, c = scenario("KDE Breeze Dark", desk="KDE")
ok(a["kde"] and a["dark"] and c["bg"] == "#202326" and c["sel"] == "#3daee9",
   "KDE: the scheme's own colours (window 32,35,38, selection 61,174,233)", f"{c['bg']} {c['sel']}")
ok(a["font"] == ("Noto Sans", 10) and a["mono"] == ("Hack", 9), "KDE fonts from kdeglobals", f"{a['font']} {a['mono']}")
os.remove(kde)

tdir = os.path.join(HOME, ".themes", "Nordic", "gtk-3.0"); os.makedirs(tdir)
open(os.path.join(tdir, "gtk.css"), "w").write("""@define-color theme_fg_color #d8dee9;
@define-color theme_text_color #d8dee9;
@define-color theme_bg_color #2e3440;
@define-color theme_base_color #3b4252;
@define-color theme_selected_bg_color #88c0d0;
@define-color theme_selected_fg_color #2e3440;
@define-color insensitive_fg_color rgba(216, 222, 233, 0.5);
@define-color borders #232831;
@define-color success_color #a3be8c;
@define-color warning_color #ebcb8b;
@define-color error_color #bf616a;
""")
state(0, "-", "Nordic")
a, c = scenario("GTK theme Nordic")
ok(a["gtk"] and a["dark"] and c["bg"] == "#2e3440" and c["sel"] == "#88c0d0",
   "GTK theme: colours from ~/.themes/Nordic/gtk-3.0/gtk.css", f"{c['bg']} {c['sel']}")

# --- live switch while open
print("== live: light -> dark, green accent, while the window is open")
os.environ["XDG_CURRENT_DESKTOP"] = "GNOME"
for name, cls, pg in APPS:
    state(2, "-", "Adwaita")
    app = open_app(cls, pg)
    old = dict(app.theme.c)
    pump(app, 1.0)
    state(1, "0.227,0.580,0.290")
    pump(app, 3.0)
    new = dict(app.theme.c)
    ok(app.theme.dark and new["sel"] == "#3a944a", f"live: {name} switched to dark + green within 3 s", app.theme.describe())
    ok(str(app.cget("bg")).lower() == new["bg"], f"live: {name} window background follows")
    left = stale_colours(app, old, new)
    ok(not left, f"live: {name} no widget or tag kept a light-palette colour", "; ".join(left[:8]))
    from tkinter import ttk
    s = ttk.Style(app)
    ok(str(s.lookup("Accent.TButton", "background")).lower() == new["sel"]
       and str(s.lookup("Treeview", "fieldbackground")).lower() == new["panel"], f"live: {name} ttk styles carry the new palette")
    ok(app.c is app.theme.c, f"live: {name} self.c is the live palette")
    shot(f"{name}-live-dark")
    close(app)

shutil.rmtree(T, ignore_errors=True)
print(f"== theme: {n - len(fails)}/{n} passed")
sys.exit(1 if fails else 0)
