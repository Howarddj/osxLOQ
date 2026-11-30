"""Follow the desktop's appearance in a Tk app: light/dark, accent colour, the GTK or KDE colour theme, and fonts.

Sources, best first:
  1. the XDG desktop portal (org.freedesktop.appearance color-scheme and accent-color: GNOME 42+/47+, KDE Plasma 5.24+/6,
     and every desktop with xdg-desktop-portal), read with gdbus
  2. GNOME's gsettings (color-scheme, accent-color, gtk-theme, font-name, monospace-font-name)
  3. KDE's kdeglobals ([Colors:*] of the active colour scheme, [General] font/fixed)
  4. the GTK 3 theme's gtk.css / gtk-dark.css (@define-color theme_bg_color …) for non-Adwaita themes
  5. GTK_THEME=Name:dark
Live changes arrive through the portal's SettingChanged signal (gdbus monitor); without gdbus the settings are polled.
Run as root for a user (sudo, pkexec: SUDO_UID / PKEXEC_UID), everything is read as that user: gdbus and gsettings run
as them on their session bus, kdeglobals and GTK themes come from their home, the desktop from their session.

    theme = Theme(root)                 # reads the desktop, fills theme.c (colours) and theme.fonts()
    theme.style_ttk(scale)              # clam-based ttk styles in those colours
    theme.follow(on_change)             # restyle live; on_change() re-applies app-specific styles
Tk (non-ttk) widgets are recoloured by value: every palette entry is unique, so each old colour maps to one new one.
"""
import colorsys, configparser, glob, os, pwd, re, shutil, subprocess, threading

_LIB_VARS = ("LD_LIBRARY_PATH", "LD_PRELOAD", "PYTHONHOME", "PYTHONPATH", "TCL_LIBRARY", "TK_LIBRARY")
PORTAL = ["--session", "--dest", "org.freedesktop.portal.Desktop", "--object-path", "/org/freedesktop/portal/desktop"]
GNOME_ACCENTS = {"blue": "#3584e4", "teal": "#2190a4", "green": "#3a944a", "yellow": "#c88800", "orange": "#ed5b00",
                 "red": "#e62d42", "pink": "#d56199", "purple": "#9141ac", "slate": "#6f8396"}
DEFAULT_ACCENT = "#3584e4"


def desktop_user():
    """The desktop's user when we run as root for someone (sudo, pkexec), else None."""
    if os.geteuid() != 0:
        return None
    uid = os.environ.get("PKEXEC_UID") or os.environ.get("SUDO_UID")
    try:
        return pwd.getpwuid(int(uid)) if uid and int(uid) != 0 else None
    except (KeyError, ValueError):
        return None


def _home():
    u = desktop_user()
    return u.pw_dir if u else os.path.expanduser("~")


def _env():
    # a PyInstaller onefile app points LD_LIBRARY_PATH at its bundled libraries; gdbus/gsettings need the system's
    e = dict(os.environ)
    for k in _LIB_VARS:
        e.pop(k, None); e.pop(k + "_ORIG", None)
    u = desktop_user()
    if u:   # the user's session: their bus (the portal, dconf) and home
        run_dir = f"/run/user/{u.pw_uid}"
        e.update(HOME=u.pw_dir, USER=u.pw_name, LOGNAME=u.pw_name, XDG_RUNTIME_DIR=run_dir,
                 DBUS_SESSION_BUS_ADDRESS=f"unix:path={run_dir}/bus")
        for k in ("XDG_CONFIG_HOME", "XDG_DATA_HOME"):
            e.pop(k, None)
    return e


def _as_user(cmd):
    u = desktop_user()
    if not u:
        return cmd
    if shutil.which("setpriv"):
        return ["setpriv", f"--reuid={u.pw_uid}", f"--regid={u.pw_gid}", "--init-groups", "--"] + cmd
    if shutil.which("runuser"):
        return ["runuser", "-u", u.pw_name, "--"] + cmd
    return ["sudo", "-u", u.pw_name] + cmd


def _out(cmd, timeout=2):
    if not shutil.which(cmd[0]):
        return ""
    try:
        return subprocess.run(_as_user(cmd), capture_output=True, text=True, timeout=timeout, env=_env()).stdout.strip()
    except Exception:
        return ""


def _session_desktop():
    """XDG_CURRENT_DESKTOP, or — when sudo dropped it — the desktop of the user's own session processes."""
    d = os.environ.get("XDG_CURRENT_DESKTOP", "") + ":" + os.environ.get("DESKTOP_SESSION", "")
    if d.strip(":") or not desktop_user():
        return d
    uid = desktop_user().pw_uid
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            if os.stat(f"/proc/{pid}").st_uid != uid:
                continue
            env = open(f"/proc/{pid}/environ", "rb").read().split(b"\0")
        except OSError:
            continue
        for kv in env:
            if kv.startswith(b"XDG_CURRENT_DESKTOP="):
                return kv.split(b"=", 1)[1].decode(errors="replace")
    return d


# ------------------------------------------------------------------------------------------------- colour maths
def _rgb(h):
    h = h.lstrip("#")
    if len(h) == 3:
        h = "".join(ch * 2 for ch in h)
    return tuple(int(h[i:i + 2], 16) for i in (0, 2, 4))


def _hex(r, g, b):
    return "#%02x%02x%02x" % tuple(max(0, min(255, int(round(v)))) for v in (r, g, b))


def mix(a, b, t):
    """t of b over a."""
    (r1, g1, b1), (r2, g2, b2) = _rgb(a), _rgb(b)
    return _hex(r1 + (r2 - r1) * t, g1 + (g2 - g1) * t, b1 + (b2 - b1) * t)


def lum(h):
    def ch(v):
        v /= 255
        return v / 12.92 if v <= 0.03928 else ((v + 0.055) / 1.055) ** 2.4
    r, g, b = _rgb(h)
    return 0.2126 * ch(r) + 0.7152 * ch(g) + 0.0722 * ch(b)


def contrast(a, b):
    la, lb = sorted((lum(a), lum(b)), reverse=True)
    return (la + 0.05) / (lb + 0.05)


def on(colour):
    """Text colour for a filled colour: white, as GNOME and KDE put on their accents, unless the fill is too light
    for it (yellow, light theme accents)."""
    return "#ffffff" if contrast(colour, "#ffffff") >= 3.0 else "#1e1e22"


def readable(colour, bg, want=4.0):
    """Lighten or darken colour until it reads on bg (accent text, status colours from a theme)."""
    toward = "#ffffff" if lum(bg) < 0.4 else "#000000"
    c = colour
    for i in range(1, 11):
        if contrast(c, bg) >= want:
            break
        c = mix(colour, toward, i / 10)
    return c


def _css_colour(v):
    v = v.strip().rstrip(";").strip()
    if re.fullmatch(r"#[0-9a-fA-F]{3}|#[0-9a-fA-F]{6}", v):
        return _hex(*_rgb(v))
    m = re.fullmatch(r"rgba?\(\s*([\d.]+)\s*,\s*([\d.]+)\s*,\s*([\d.]+)(?:\s*,\s*[\d.]+)?\s*\)", v)
    if m:
        return _hex(*(float(x) for x in m.groups()))
    return None


# ------------------------------------------------------------------------------------------------- reading the desktop
def _portal(key):
    """org.freedesktop.appearance <key> from the portal: ReadOne (v2) or Read (v1, value wrapped twice)."""
    for method in ("ReadOne", "Read"):
        o = _out(["gdbus", "call"] + PORTAL + ["--method", f"org.freedesktop.portal.Settings.{method}",
                                               "org.freedesktop.appearance", key])
        if o:
            return o
    return ""


def _gsettings(key, schema="org.gnome.desktop.interface"):
    v = _out(["gsettings", "get", schema, key])
    return v.strip("'") if v and not v.startswith("No such") else ""


def _font(spec):
    """'Cantarell 11' / 'Noto Sans,10,-1,5,…' -> (family, size)."""
    if not spec:
        return None
    if "," in spec:                                     # Qt/KDE: family,size,…
        parts = spec.split(",")
        try:
            return parts[0].strip(), int(round(float(parts[1])))
        except (IndexError, ValueError):
            return None
    m = re.match(r"(.+?)\s+(\d+(?:\.\d+)?)$", spec.strip())      # Pango: "Family [Style…] Size"
    if not m:
        return None
    fam = m.group(1).strip()
    style = r"\s+(Regular|Book|Medium|Light|Thin|Bold|Semi-?Bold|Demi-?Bold|Extra-?Bold|Heavy|Black|Italic|Oblique|Condensed)$"
    while re.search(style, fam, re.I):
        fam = re.sub(style, "", fam, flags=re.I)
    return fam, int(round(float(m.group(2))))


def _kde():
    """Colours and fonts from kdeglobals, if this is (or was) a Plasma session."""
    cfg = os.path.join((None if desktop_user() else os.environ.get("XDG_CONFIG_HOME")) or os.path.join(_home(), ".config"), "kdeglobals")
    if not os.path.isfile(cfg):
        return None
    p = configparser.ConfigParser(interpolation=None, strict=False)
    p.optionxform = str
    try:
        p.read(cfg, encoding="utf-8")
    except (configparser.Error, UnicodeDecodeError):
        return None

    def col(sec, key):
        try:
            r, g, b = (int(x) for x in p[sec][key].split(",")[:3])
            return _hex(r, g, b)
        except (KeyError, ValueError):
            return None
    k = {n: col(s, key) for n, (s, key) in {
        "bg": ("Colors:Window", "BackgroundNormal"), "fg": ("Colors:Window", "ForegroundNormal"),
        "alt": ("Colors:Window", "BackgroundAlternate"), "mute": ("Colors:Window", "ForegroundInactive"),
        "view": ("Colors:View", "BackgroundNormal"), "viewalt": ("Colors:View", "BackgroundAlternate"),
        "viewfg": ("Colors:View", "ForegroundNormal"), "header": ("Colors:Header", "BackgroundNormal"),
        "headerfg": ("Colors:Header", "ForegroundNormal"), "button": ("Colors:Button", "BackgroundNormal"),
        "buttonfg": ("Colors:Button", "ForegroundNormal"), "sel": ("Colors:Selection", "BackgroundNormal"),
        "selfg": ("Colors:Selection", "ForegroundNormal"), "ok": ("Colors:View", "ForegroundPositive"),
        "warn": ("Colors:View", "ForegroundNeutral"), "bad": ("Colors:View", "ForegroundNegative"),
        "deco": ("Colors:View", "DecorationFocus")}.items()}
    if not (k["bg"] and k["fg"]):
        return None
    gen = p["General"] if p.has_section("General") else {}
    k["font"] = _font(gen.get("font", "")); k["mono"] = _font(gen.get("fixed", ""))
    k["name"] = gen.get("ColorScheme", "") or "KDE"
    return k


def _gtk_css(name, dark):
    """@define-color values of a GTK 3 theme (None for Adwaita, which is built into GTK)."""
    if not name or name.lower().startswith(("adwaita", "default")):
        return None
    dirs = [os.path.join(_home(), ".themes"),
            os.path.join((None if desktop_user() else os.environ.get("XDG_DATA_HOME")) or os.path.join(_home(), ".local", "share"), "themes")]
    dirs += [os.path.join(d, "themes") for d in (os.environ.get("XDG_DATA_DIRS") or "/usr/local/share:/usr/share").split(":")]
    for d in dirs:
        for f in (["gtk-dark.css", "gtk.css"] if dark else ["gtk.css"]):
            path = os.path.join(d, name, "gtk-3.0", f)
            if os.path.isfile(path):
                try:
                    css = open(path, encoding="utf-8", errors="replace").read()
                except OSError:
                    continue
                cols = {}
                for key, val in re.findall(r"@define-color\s+([\w-]+)\s+([^;]+);", css):
                    c = _css_colour(val)
                    if c:
                        cols[key] = c
                if cols.get("theme_bg_color") and cols.get("theme_fg_color"):
                    return cols
    return None


def read_appearance():
    """{'dark', 'accent', 'font', 'mono', 'kde', 'gtk', 'source'} for the current desktop."""
    a = dict(dark=None, accent=None, font=None, mono=None, kde=None, gtk=None, source=[])
    o = _portal("color-scheme")
    m = re.search(r"uint32 (\d)", o)
    if m and m.group(1) in "12":
        a["dark"] = m.group(1) == "1"; a["source"].append("portal color-scheme")
    o = _portal("accent-color")
    m = re.search(r"\(\s*([\d.]+),\s*([\d.]+),\s*([\d.]+)\s*\)", o)
    if m and all(0 <= float(x) <= 1 for x in m.groups()):
        a["accent"] = _hex(*(float(x) * 255 for x in m.groups())); a["source"].append("portal accent")
    desk = _session_desktop().lower()
    gtk_theme = ""
    if shutil.which("gsettings"):
        if a["dark"] is None:
            cs = _gsettings("color-scheme")
            if cs in ("prefer-dark", "prefer-light"):
                a["dark"] = cs == "prefer-dark"; a["source"].append("gsettings color-scheme")
        if not a["accent"]:
            acc = _gsettings("accent-color")
            if acc in GNOME_ACCENTS:
                a["accent"] = GNOME_ACCENTS[acc]; a["source"].append("gsettings accent-color")
        gtk_theme = _gsettings("gtk-theme")
        a["font"] = _font(_gsettings("font-name")); a["mono"] = _font(_gsettings("monospace-font-name"))
    env_theme = os.environ.get("GTK_THEME", "")
    if env_theme:
        gtk_theme = env_theme.split(":")[0]
        if a["dark"] is None and env_theme.endswith(":dark"):
            a["dark"] = True; a["source"].append("GTK_THEME")
    if a["dark"] is None and gtk_theme and re.search(r"dark", gtk_theme, re.I):
        a["dark"] = True; a["source"].append("gtk-theme name")
    if "kde" in desk or "plasma" in desk:
        a["kde"] = _kde()
        if a["kde"]:
            a["source"].append("kdeglobals " + a["kde"]["name"])
            a["font"] = a["kde"]["font"] or a["font"]; a["mono"] = a["kde"]["mono"] or a["mono"]
            if a["dark"] is None:
                a["dark"] = lum(a["kde"]["bg"]) < 0.3
    if not a["kde"]:
        a["gtk"] = _gtk_css(gtk_theme, bool(a["dark"]))
        if a["gtk"]:
            a["source"].append(f"GTK theme {gtk_theme}")
            if a["dark"] is None:
                a["dark"] = lum(a["gtk"]["theme_bg_color"]) < 0.3
    a["dark"] = bool(a["dark"])
    if not a["source"]:
        a["source"].append("defaults")
    return a


# ------------------------------------------------------------------------------------------------- palettes
def palette(a):
    """Every colour the apps use, from an appearance. Keys are roles; all values distinct (see _distinct)."""
    dark = a["dark"]
    if dark:   # libadwaita dark
        c = dict(bg="#242428", panel="#2f2f34", side="#1d1d20", fg="#f2f2f4", mute="#a8a7ad", dim="#77767b",
                 line="#3e3e44", field="#38383e", btn="#3a3a40", textbg="#1f1f23",
                 ok="#8ff0a4", warn="#f8e45c", bad="#ff7b63")
    else:      # libadwaita light
        c = dict(bg="#f6f6f8", panel="#ffffff", side="#ebebee", fg="#1e1e22", mute="#5e5c64", dim="#9a9996",
                 line="#dcdce0", field="#fdfdfe", btn="#e6e6e9", textbg="#f3f3f5",
                 ok="#1b8553", warn="#9c6e03", bad="#c01c28")
    accent = a["accent"] or DEFAULT_ACCENT
    k, g = a.get("kde"), a.get("gtk")
    if k:      # the active KDE colour scheme
        c.update(bg=k["bg"], fg=k["fg"], panel=k["view"] or k["bg"], field=k["view"] or k["bg"],
                 textbg=k["viewalt"] or mix(k["view"] or k["bg"], k["fg"], 0.04),
                 side=k["header"] or k["alt"] or mix(k["bg"], k["fg"], 0.06),
                 btn=k["button"] or mix(k["bg"], k["fg"], 0.08), mute=k["mute"] or mix(k["fg"], k["bg"], 0.4))
        accent = k["sel"] or accent
        for n in ("ok", "warn", "bad"):
            if k[n]:
                c[n] = k[n]
    elif g:    # a GTK 3 theme's own colours
        c.update(bg=g["theme_bg_color"], fg=g["theme_fg_color"],
                 panel=g.get("theme_base_color", g["theme_bg_color"]), field=g.get("theme_base_color", g["theme_bg_color"]),
                 side=g.get("sidebar_bg_color", g.get("headerbar_bg_color", mix(g["theme_bg_color"], g["theme_fg_color"], 0.06))),
                 mute=g.get("insensitive_fg_color", mix(g["theme_fg_color"], g["theme_bg_color"], 0.4)),
                 btn=mix(g["theme_bg_color"], g["theme_fg_color"], 0.08),
                 textbg=mix(g.get("theme_base_color", g["theme_bg_color"]), g["theme_fg_color"], 0.04),
                 line=g.get("borders", mix(g["theme_bg_color"], g["theme_fg_color"], 0.15)))
        accent = g.get("theme_selected_bg_color", accent)
        for n, key in (("ok", "success_color"), ("warn", "warning_color"), ("bad", "error_color")):
            if key in g:
                c[n] = g[key]
    if k or g:
        c["line"] = c.get("line") if g and "borders" in g else mix(c["bg"], c["fg"], 0.15)
        c["dim"] = mix(c["fg"], c["bg"], 0.55)
        for n in ("ok", "warn", "bad"):
            c[n] = readable(c[n], c["panel"], 3.5)
        c["mute"] = readable(c["mute"], c["panel"], 3.5)
    sidefg = mix(c["fg"], c["side"], 0.2)
    c.update(
        # the theme's own text-on-accent when it reads (KDE Selection foreground), else white or dark by contrast
        sel=accent, selfg=(k["selfg"] if k and k.get("selfg") and contrast(k["selfg"], accent) >= 3 else on(accent)),
        selact=mix(accent, "#000000" if lum(accent) > 0.25 else "#ffffff", 0.14),
        seldis=mix(accent, c["panel"], 0.55), accenttext=readable(accent, c["panel"], 4.5),
        badfg=on(c["bad"]), badact=mix(c["bad"], "#000000", 0.14), baddis=mix(c["bad"], c["panel"], 0.55),
        sidefg=sidefg, sidetitle=c["fg"], sidedim=mix(c["fg"], c["side"], 0.5), sidehover=mix(c["side"], c["fg"], 0.07),
        btnhover=mix(c["btn"], c["fg"], 0.07), btnpress=mix(c["btn"], c["fg"], 0.14),
        textsel=mix(c["panel"], accent, 0.35), headbg=mix(c["panel"], c["fg"], 0.05),
        logbg=c["textbg"], logfg=c["fg"], logok=c["ok"], logwarn=c["warn"], logbad=c["bad"],
        logcmd=readable(accent, c["textbg"], 4.5))
    return _distinct(c)


# roles that keep their exact value; derived roles are the ones nudged when two coincide
PRIMARY = ("bg", "panel", "fg", "sel", "side", "selfg", "mute", "ok", "warn", "bad", "line", "field", "btn", "textbg")


def _distinct(c):
    """Nudge equal colours apart by one step, so recolouring by value can tell every role apart."""
    seen, out = set(), {}
    for key in [k for k in PRIMARY if k in c] + sorted(k for k in c if k not in PRIMARY):
        v = c[key].lower()
        r, g, b = _rgb(v)
        i = 0
        while v in seen:
            i += 1
            b2 = b + i if b + i <= 255 else b - i
            v = _hex(r, g, b2)
        seen.add(v); out[key] = v
    return out


# ------------------------------------------------------------------------------------------------- applying
COLOUR_OPTS = ("background", "foreground", "activebackground", "activeforeground", "highlightbackground",
               "highlightcolor", "insertbackground", "selectbackground", "selectforeground", "disabledforeground",
               "troughcolor", "readonlybackground", "disabledbackground", "inactiveselectbackground")


class Theme:
    def __init__(self, root):
        self.root = root
        self.a = read_appearance()
        self.c = palette(self.a)
        self._watch = None
        self._changed = threading.Event()
        self._cb = None
        self.k = 1.0

    @property
    def dark(self):
        return self.a["dark"]

    def describe(self):
        return f"{'dark' if self.dark else 'light'}, accent {self.c['sel']} ({', '.join(self.a['source'])})"

    def fonts(self):
        fams = set(self.root.tk.call("font", "families"))
        fam, size = self.a["font"] or (None, 10)
        if not fam or fam not in fams:
            fam = next((f for f in ("Inter", "Cantarell", "Noto Sans", "DejaVu Sans") if f in fams), "TkDefaultFont")
        size = max(9, min(14, size or 10))
        mono, msize = self.a["mono"] or (None, size - 1)
        if not mono or mono not in fams:
            mono = next((f for f in ("Source Code Pro", "JetBrains Mono", "Noto Sans Mono", "DejaVu Sans Mono") if f in fams),
                        "TkFixedFont")
        msize = max(8, min(13, msize or size - 1))
        return dict(base=(fam, size), h1=(fam, size + 5, "bold"), h2=(fam, size + 1, "bold"), mono=(mono, msize),
                    side=(fam, size + 1), big=(fam, size + 2, "bold"), small=(fam, max(8, size - 2)),
                    sub=(fam, max(8, size - 1)), head=(fam, size, "bold"))

    def _options(self):
        c, o = self.c, self.root.option_add
        for pat, val in (("*Background", c["bg"]), ("*Foreground", c["fg"]), ("*Text.Background", c["textbg"]),
                         ("*Text.Foreground", c["fg"]), ("*Text.insertBackground", c["fg"]),
                         ("*Text.selectBackground", c["textsel"]), ("*Text.selectForeground", c["fg"]),
                         ("*Listbox.background", c["field"]), ("*Listbox.foreground", c["fg"]),
                         ("*Listbox.selectBackground", c["sel"]), ("*Listbox.selectForeground", c["selfg"]),
                         ("*TCombobox*Listbox.background", c["field"]), ("*TCombobox*Listbox.foreground", c["fg"]),
                         ("*TCombobox*Listbox.selectBackground", c["sel"]),
                         ("*TCombobox*Listbox.selectForeground", c["selfg"]),
                         ("*Menu.background", c["panel"]), ("*Menu.foreground", c["fg"]),
                         ("*Menu.activeBackground", c["sel"]), ("*Menu.activeForeground", c["selfg"])):
            o(pat, val)

    def style_ttk(self, k=1.0):
        """clam, recoloured: every ttk widget class the apps use, plus their named styles."""
        from tkinter import ttk
        self.k = k
        c, f = self.c, self.fonts()
        s = ttk.Style(self.root)
        if s.theme_use() != "clam":
            s.theme_use("clam")
        self._options()
        self.root.configure(bg=c["bg"])
        s.configure(".", background=c["bg"], foreground=c["fg"], font=f["base"], bordercolor=c["line"],
                    darkcolor=c["bg"], lightcolor=c["bg"], troughcolor=c["textbg"], fieldbackground=c["field"],
                    selectbackground=c["textsel"], selectforeground=c["fg"], insertcolor=c["fg"], focuscolor=c["sel"],
                    arrowcolor=c["fg"])
        s.map(".", foreground=[("disabled", c["dim"])])
        s.configure("TFrame", background=c["bg"]); s.configure("TLabel", background=c["bg"], foreground=c["fg"])
        s.configure("Panel.TFrame", background=c["panel"])
        s.configure("Panel.TLabel", background=c["panel"], foreground=c["fg"])
        s.configure("Mute.TLabel", background=c["panel"], foreground=c["mute"])
        s.configure("H1.TLabel", background=c["bg"], foreground=c["fg"], font=f["h1"])
        s.configure("Sub.TLabel", background=c["bg"], foreground=c["mute"])
        s.configure("H2.TLabel", background=c["panel"], foreground=c["fg"], font=f["h2"])
        s.configure("TButton", padding=(12, 6), background=c["btn"], foreground=c["fg"], bordercolor=c["line"],
                    lightcolor=c["btn"], darkcolor=c["btn"])
        s.map("TButton", background=[("disabled", c["bg"]), ("pressed", c["btnpress"]), ("active", c["btnhover"])],
              foreground=[("disabled", c["dim"])], lightcolor=[("pressed", c["btnpress"]), ("active", c["btnhover"])],
              darkcolor=[("pressed", c["btnpress"]), ("active", c["btnhover"])])
        s.configure("Accent.TButton", background=c["sel"], foreground=c["selfg"], bordercolor=c["sel"],
                    lightcolor=c["sel"], darkcolor=c["sel"])
        s.map("Accent.TButton", background=[("disabled", c["seldis"]), ("pressed", c["selact"]), ("active", c["selact"])],
              lightcolor=[("disabled", c["seldis"]), ("active", c["selact"])],
              darkcolor=[("disabled", c["seldis"]), ("active", c["selact"])],
              foreground=[("disabled", c["selfg"])], bordercolor=[("disabled", c["seldis"])])
        s.configure("Danger.TButton", background=c["bad"], foreground=c["badfg"], bordercolor=c["bad"],
                    lightcolor=c["bad"], darkcolor=c["bad"])
        s.map("Danger.TButton", background=[("disabled", c["baddis"]), ("active", c["badact"])],
              lightcolor=[("disabled", c["baddis"]), ("active", c["badact"])],
              darkcolor=[("disabled", c["baddis"]), ("active", c["badact"])],
              foreground=[("disabled", c["badfg"])], bordercolor=[("disabled", c["baddis"])])
        for w in ("TEntry", "TCombobox", "TSpinbox"):
            s.configure(w, fieldbackground=c["field"], foreground=c["fg"], background=c["btn"], insertcolor=c["fg"],
                        bordercolor=c["line"], lightcolor=c["field"], darkcolor=c["field"], arrowcolor=c["fg"],
                        selectbackground=c["textsel"], selectforeground=c["fg"])
            s.map(w, fieldbackground=[("readonly", c["field"]), ("disabled", c["bg"])],
                  foreground=[("disabled", c["dim"])], bordercolor=[("focus", c["sel"])],
                  lightcolor=[("focus", c["sel"])], background=[("active", c["btnhover"])],
                  selectbackground=[("readonly", c["field"])], selectforeground=[("readonly", c["fg"])])
        for w in ("TCheckbutton", "TRadiobutton", "Panel.TCheckbutton"):
            s.configure(w, background=c["panel"], foreground=c["fg"], indicatorbackground=c["field"],
                        indicatorforeground=c["sel"], upperbordercolor=c["line"], lowerbordercolor=c["line"])
            s.map(w, background=[("active", c["panel"])], indicatorbackground=[("selected", c["field"]), ("active", c["field"])],
                  foreground=[("disabled", c["dim"])])
        s.configure("Treeview", rowheight=int(26 * k), background=c["panel"], fieldbackground=c["panel"],
                    foreground=c["fg"], bordercolor=c["line"], lightcolor=c["panel"], darkcolor=c["panel"])
        s.map("Treeview", background=[("selected", c["sel"])], foreground=[("selected", c["selfg"])])
        s.configure("Treeview.Heading", font=f["head"], background=c["headbg"], foreground=c["fg"],
                    bordercolor=c["line"], lightcolor=c["headbg"], darkcolor=c["headbg"])
        s.map("Treeview.Heading", background=[("active", c["btnhover"])])
        s.configure("TScrollbar", background=c["btn"], troughcolor=c["bg"], bordercolor=c["bg"], arrowcolor=c["fg"],
                    lightcolor=c["btn"], darkcolor=c["btn"], gripcount=0)
        s.map("TScrollbar", background=[("active", c["btnhover"]), ("pressed", c["btnpress"])])
        for w in ("Horizontal.TProgressbar", "Big.Horizontal.TProgressbar"):
            s.configure(w, background=c["sel"], troughcolor=c["textbg"], bordercolor=c["line"],
                        lightcolor=c["sel"], darkcolor=c["sel"])
        s.configure("Big.Horizontal.TProgressbar", thickness=int(14 * k))
        s.configure("TLabelframe", background=c["panel"], bordercolor=c["line"])
        s.configure("TLabelframe.Label", background=c["panel"], foreground=c["fg"])
        s.configure("TSeparator", background=c["line"])
        return s

    # --- live changes
    def apply(self, new):
        """Switch to a new appearance: ttk styles, then every Tk widget and Text/Treeview tag, by colour value."""
        old = dict(self.c)
        self.a, newc = new, palette(new)
        mapping = {old[key].lower(): newc[key] for key in old if key in newc}
        self.c.clear(); self.c.update(newc)          # same dict object: the app's self.c follows
        self.style_ttk(self.k)
        recolour(self.root, mapping)
        if self._cb:
            self._cb()

    def follow(self, on_change=None, poll_ms=500):
        """Watch the desktop; on a change, re-read and apply. on_change() runs after, for app-specific styles."""
        self._cb = on_change
        self._sig = self._signature(self.a)
        if shutil.which("gdbus") and _portal("color-scheme"):
            threading.Thread(target=self._monitor, daemon=True).start()
        else:
            threading.Thread(target=self._poll, daemon=True).start()
        self.root.after(poll_ms, self._check, poll_ms)

    @staticmethod
    def _signature(a):
        return (a["dark"], a["accent"], repr(a["kde"]), repr(a["gtk"]))

    def _monitor(self):
        try:
            self._watch = subprocess.Popen(_as_user(["gdbus", "monitor"] + PORTAL), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                           text=True, env=_env())
            for line in self._watch.stdout:
                if "SettingChanged" in line:
                    self._changed.set()
        except Exception:
            pass
        self._poll()                                 # monitor gone (portal restarted): keep following by polling

    def _poll(self):
        import time
        while True:
            time.sleep(3)
            self._changed.set()

    def _check(self, poll_ms):
        if self._changed.is_set():
            self._changed.clear()
            threading.Thread(target=self._reread, daemon=True).start()
        if getattr(self, "_pending", None) is not None:
            new, self._pending = self._pending, None
            sig = self._signature(new)
            if sig != self._sig:
                self._sig = sig
                self.apply(new)
        self.root.after(poll_ms, self._check, poll_ms)

    def _reread(self):
        import time
        time.sleep(0.25)                              # a scheme switch sends several signals; read once they settle
        self._pending = read_appearance()


def _walk(w):
    yield w
    for ch in w.winfo_children():
        yield from _walk(ch)


def recolour(root, mapping):
    from tkinter import ttk
    for w in _walk(root):
        for o in COLOUR_OPTS:
            try:
                v = str(w.cget(o)).lower()
            except Exception:
                continue
            if v in mapping:
                try:
                    w.configure(**{o: mapping[v]})
                except Exception:
                    pass
        cls = w.winfo_class()
        if cls == "Text":
            for tag in w.tag_names():
                for o in ("foreground", "background"):
                    v = str(w.tag_cget(tag, o)).lower()
                    if v in mapping:
                        w.tag_configure(tag, **{o: mapping[v]})
        elif cls == "Treeview":
            for tag in ("ok", "warn", "bad", "dim", "cmd", "mute"):
                try:
                    v = str(w.tag_configure(tag, "foreground")).lower()
                except Exception:
                    continue
                if v in mapping:
                    w.tag_configure(tag, foreground=mapping[v])
