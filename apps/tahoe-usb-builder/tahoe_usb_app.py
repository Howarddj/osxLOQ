#!/usr/bin/env python3
"""Tahoe USB Builder — GUI for the tahoe-usb-kit scripts (bundled inside the executable).

Builds a bootable macOS Tahoe installer USB for an OpenCore hackintosh, on Linux:
  1. Tools      — checks/installs gdisk, dosfstools, exfatprogs, parted, curl, python
  2. Version    — lists the Tahoe full installers Apple still serves (default 26.6.2)
  3. OpenCore   — picks and checks the EFI folder to copy onto the stick
  4. USB stick  — picks the stick (32 GB+); shows model, size and connection
  5. Build      — typed ERASE confirmation, then runs the kit's make-tahoe-usb.sh via pkexec
                  with live progress; ends with the install steps
Two builds share this file: VARIANT "arch" (pacman, EFI auto-detect, fetches OpenCore's loader
when the ESP holds systemd-boot/GRUB) and "generic" (apt/dnf/zypper/pacman, EFI folder required).
"""
import glob, json, os, pwd, queue, re, shutil, subprocess, sys, threading, time
import tkinter as tk
# shared with the other apps: follow the desktop's light/dark mode, accent colour, GTK/KDE theme and fonts
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "common"))
import systheme  # noqa: E402

from tkinter import ttk, filedialog, messagebox

VARIANT = os.environ.get("TAHOE_VARIANT", "generic")   # entry scripts set this before import
VERSION = "1.2.0"
MIN_SIZE = 28_000_000_000
TOOLS = ["python3", "sgdisk", "mkfs.vfat", "mkfs.exfat", "partprobe", "curl", "lsblk", "findmnt", "pkexec"]
PKG = {  # tool -> package per package manager
    "pacman": {"python3": "python", "sgdisk": "gptfdisk", "mkfs.vfat": "dosfstools", "mkfs.exfat": "exfatprogs",
               "partprobe": "parted", "curl": "curl", "lsblk": "util-linux", "findmnt": "util-linux", "pkexec": "polkit"},
    "apt": {"python3": "python3", "sgdisk": "gdisk", "mkfs.vfat": "dosfstools", "mkfs.exfat": "exfatprogs",
            "partprobe": "parted", "curl": "curl", "lsblk": "util-linux", "findmnt": "util-linux", "pkexec": "pkexec"},
    "dnf": {"python3": "python3", "sgdisk": "gdisk", "mkfs.vfat": "dosfstools", "mkfs.exfat": "exfatprogs",
            "partprobe": "parted", "curl": "curl", "lsblk": "util-linux", "findmnt": "util-linux", "pkexec": "polkit"},
    "zypper": {"python3": "python3", "sgdisk": "gptfdisk", "mkfs.vfat": "dosfstools", "mkfs.exfat": "exfatprogs",
               "partprobe": "parted", "curl": "curl", "lsblk": "util-linux", "findmnt": "util-linux", "pkexec": "polkit"},
}
INSTALL_CMD = {"pacman": ["pacman", "-S", "--needed", "--noconfirm"], "apt": ["apt-get", "install", "-y"],
               "dnf": ["dnf", "install", "-y"], "zypper": ["zypper", "--non-interactive", "install"]}
LOADERS = [("GNU GRUB", "GRUB"), ("grub_", "GRUB"), ("UEFI SHIM", "shim"), ("systemd-boot", "systemd-boot"),
           ("LoaderInfo", "systemd-boot"), ("rEFInd", "rEFInd"), ("imine", "Limine"), ("Windows Boot Manager", "Windows")]


# ---------------------------------------------------------------------------------- helpers
def bundled(*p):
    return os.path.join(getattr(sys, "_MEIPASS", os.path.dirname(os.path.abspath(__file__))), *p)


def user_info():
    pw = pwd.getpwuid(int(os.environ.get("PKEXEC_UID", os.getuid())))
    return pw.pw_name, pw.pw_dir


def kit_dir():
    if os.environ.get("TAHOE_KIT_DIR"):          # test hook
        return os.environ["TAHOE_KIT_DIR"]
    _, home = user_info()
    dest = os.path.join(os.environ.get("XDG_DATA_HOME", os.path.join(home, ".local", "share")),
                        "tahoe-usb-builder", f"{VARIANT}-kit-{VERSION}")
    src = bundled("kit")
    # copy the bundled kit, and refresh any file that differs: a rebuilt app with the same version number
    # must not keep running an older kit left in ~/.local/share by the previous build
    os.makedirs(dest, exist_ok=True)
    for name in os.listdir(src):
        s, d = os.path.join(src, name), os.path.join(dest, name)
        if not os.path.isfile(s):
            continue
        with open(s, "rb") as f:
            new = f.read()
        try:
            with open(d, "rb") as f:
                same = f.read() == new
        except OSError:
            same = False
        if not same:
            with open(d + ".new", "wb") as f:
                f.write(new)
            os.replace(d + ".new", d)
        if name.endswith((".sh", ".py")):
            os.chmod(d, 0o755)
    return dest


# PyInstaller's onefile bootloader points LD_LIBRARY_PATH at its own unpacked folder, which holds the build
# machine's libexpat, libssl, libz…; every program this app starts would load those instead of the system's.
# The system python3 then fails to import pyexpat (plistlib): "undefined symbol: XML_GetCurrentByteIndex64".
# Children get the environment the user started the app with, minus the variables that swap libraries.
_LIB_VARS = ("LD_LIBRARY_PATH", "LD_PRELOAD", "PYTHONHOME", "PYTHONPATH", "TCL_LIBRARY", "TK_LIBRARY")


def child_env():
    e = dict(os.environ)
    for k in _LIB_VARS:
        e.pop(k, None); e.pop(k + "_ORIG", None)
    return e


def have(c):
    return shutil.which(c) is not None


def run(cmd, timeout=15):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=child_env()).stdout
    except Exception:
        return ""


def newest_postinstall():
    """The newest osxLOQ post-install bundle in ~/Downloads (get-postinstall.sh saves it there), or ''."""
    _, home = user_info()
    c = glob.glob(os.path.join(home, "Downloads", "osxLOQ-postinstall*.tar.gz"))
    return max(c, key=os.path.getmtime) if c else ""


def as_root(cmd):
    user, _ = user_info()
    envs = ["env", f"SUDO_USER={user}", "PYTHONUNBUFFERED=1"]
    return envs + cmd if os.geteuid() == 0 else ["pkexec"] + envs + cmd


def pkg_manager():
    for pm in ("pacman", "apt", "dnf", "zypper"):
        if have(pm if pm != "apt" else "apt-get"):
            return pm
    return None


def ci(folder, name):
    try:
        for e in os.listdir(folder):
            if e.lower() == name.lower():
                return os.path.join(folder, e)
    except OSError:
        pass
    return None


def check_efi(efi):
    """Inspect an EFI folder as the normal user. Returns (level, message, loader)."""
    if not efi:
        return ("ok", "Auto-detect: the ESP is searched when the stick is built.", None) if VARIANT == "arch" else \
               ("bad", "Choose the EFI folder that contains OC/.", None)
    try:
        os.listdir(efi)
    except PermissionError:
        return "warn", "Folder is root-only; it will be checked when the stick is built.", None
    except OSError:
        return "bad", "Folder not found.", None
    oc = ci(efi, "OC")
    if not oc or not ci(oc, "OpenCore.efi"):
        return "bad", "No OC/OpenCore.efi in this folder.", None
    if not ci(oc, "config.plist"):
        return "bad", "No OC/config.plist in this folder.", None
    boot = ci(efi, "BOOT")
    bx = ci(boot, "BOOTx64.efi") if boot else None
    if not bx:
        if VARIANT == "arch":
            return "ok", "OpenCore found. No BOOT/BOOTx64.efi — OpenCore's will be downloaded.", "none"
        return "bad", "BOOT/BOOTx64.efi missing — copy OpenCore's from the OpenCore release.", "none"
    try:
        data = open(bx, "rb").read()
    except OSError:
        return "warn", "OpenCore found; BOOT/BOOTx64.efi is not readable without root.", None
    loader = next((name for sig, name in LOADERS if sig.encode() in data), "OpenCore")
    if loader == "OpenCore":
        return "ok", "OpenCore found, and BOOT/BOOTx64.efi is OpenCore's.", loader
    if VARIANT == "arch":
        return "ok", f"OpenCore found. BOOT/BOOTx64.efi is {loader} — OpenCore's own loader will be downloaded for the stick.", loader
    return "bad", f"BOOT/BOOTx64.efi is {loader}, not OpenCore. Copy EFI/OC to a new folder with OpenCore's BOOT/BOOTx64.efi.", loader


def list_disks():
    out = run(["lsblk", "-J", "-b", "-o", "NAME,PATH,SIZE,MODEL,VENDOR,TRAN,RM,TYPE,MOUNTPOINTS"])
    if not out:
        out = run(["lsblk", "-J", "-b", "-o", "NAME,PATH,SIZE,MODEL,VENDOR,TRAN,RM,TYPE,MOUNTPOINT"])
    try:
        devs = json.loads(out)["blockdevices"]
    except Exception:
        return []
    show_loop = os.environ.get("TAHOE_SHOW_LOOP") == "1"   # test hook
    sysmounts = {"/", "/boot", "/efi", "/boot/efi", "/home", "[SWAP]"}
    res = []
    for d in devs:
        if d.get("type") not in ("disk",) + (("loop",) if show_loop else ()):
            continue
        if d.get("type") == "loop" and not int(d.get("size") or 0):
            continue
        mps = set()
        def walk(n):
            for m in (n.get("mountpoints") or [n.get("mountpoint")]):
                if m:
                    mps.add(m)
            for c in n.get("children", []) or []:
                walk(c)
        walk(d)
        size = int(d.get("size") or 0)
        usb = d.get("tran") == "usb" or str(d.get("rm")).lower() in ("1", "true")
        reason = ""
        if mps & sysmounts:
            reason = "system disk"
        elif size < MIN_SIZE:
            reason = "smaller than 32 GB"
        elif not usb and d.get("type") != "loop":
            reason = "not a USB/removable disk"
        res.append(dict(path=d.get("path") or "/dev/" + d["name"], size=size,
                        model=" ".join(x for x in ((d.get("vendor") or "").strip(), (d.get("model") or "").strip()) if x) or "—",
                        tran=(d.get("tran") or d.get("type") or "").upper(), mounts=sorted(mps), reason=reason))
    return res


# ---------------------------------------------------------------------------------- app
class App(tk.Tk):
    STEPS = [("tools", "Tools"), ("version", "macOS version"), ("efi", "OpenCore EFI"),
             ("usb", "USB stick"), ("build", "Build")]

    def __init__(self):
        super().__init__()
        self.title(f"Tahoe USB Builder{' (Arch)' if VARIANT == 'arch' else ''}")
        try:
            self.iconphoto(True, tk.PhotoImage(file=bundled("icon.png")))
        except tk.TclError:
            pass
        self._scale()
        self.geometry(f"{int(1000*self.k)}x{int(720*self.k)}")
        self.minsize(int(860*self.k), int(620*self.k))
        self.q = queue.Queue()
        self.busy = False
        self.proc = None
        self.capture = []
        self.versions = []
        self.missing = []
        self.disks = {}
        self.kit = kit_dir()
        self.pm = pkg_manager()
        self.ver_var = tk.StringVar(value="26.6.2")
        self.efi_var = tk.StringVar()
        self.pi_var = tk.StringVar(value=newest_postinstall())
        self.dev_var = tk.StringVar()
        self._style()
        self._build()
        self.theme.follow()
        self.protocol("WM_DELETE_WINDOW", self.on_close)
        self.after(80, self._pump)
        self.after(150, self.refresh_tools)

    # ----- look
    def _scale(self):
        dpi = None
        m = re.search(r"Xft\.dpi:\s*(\d+)", run(["xrdb", "-query"]) if have("xrdb") else "")
        if m:
            dpi = int(m.group(1))
        if os.environ.get("GDK_SCALE", "").isdigit():
            dpi = max(dpi or 96, 96 * int(os.environ["GDK_SCALE"]))
        self.k = max(1.0, (dpi or 96) / 96)
        self.tk.call("tk", "scaling", 1.333 * self.k)

    def _style(self):
        # colours and fonts follow the desktop (systheme); self.c is updated in place when it changes
        self.theme = systheme.Theme(self)
        self.c = self.theme.c
        self.f = self.theme.fonts()
        self.theme.style_ttk(self.k)

    def _build(self):
        c = self.c
        side = tk.Frame(self, bg=c["side"], width=int(210*self.k)); side.pack(side="left", fill="y"); side.pack_propagate(False)
        tk.Label(side, text="Tahoe USB Builder", bg=c["side"], fg=c["sidetitle"], font=self.f["h2"], anchor="w").pack(fill="x", padx=18, pady=(20, 2))
        tk.Label(side, text=("Arch Linux edition" if VARIANT == "arch" else "Linux edition") + "\nmacOS installer for OpenCore",
                 bg=c["side"], fg=c["sidefg"], justify="left", anchor="w", font=(self.f["base"][0], 9)).pack(fill="x", padx=18, pady=(0, 18))
        self.nav = {}
        for i, (key, label) in enumerate(self.STEPS, 1):
            b = tk.Label(side, text=f"{i}  {label}", bg=c["side"], fg=c["sidefg"], anchor="w", font=self.f["side"],
                         padx=18, pady=9, cursor="hand2")
            b.pack(fill="x"); b.bind("<Button-1>", lambda e, k=key: self.show(k))
            self.nav[key] = b
        tk.Label(side, text=f"v{VERSION}", bg=c["side"], fg=c["sidedim"], anchor="w", font=(self.f["base"][0], 8)).pack(side="bottom", fill="x", padx=18, pady=14)

        main = ttk.Frame(self, padding=(22, 18, 22, 10)); main.pack(side="left", fill="both", expand=True)
        self.host = ttk.Frame(main); self.host.pack(fill="both", expand=True)
        bar = ttk.Frame(main); bar.pack(fill="x", pady=(10, 2))
        ttk.Label(bar, text="Output", font=self.f["h2"]).pack(side="left")
        self.status = ttk.Label(bar, text="Ready", foreground=c["mute"]); self.status.pack(side="left", padx=12)
        ttk.Button(bar, text="Copy", command=self.copy_log).pack(side="right")
        ttk.Button(bar, text="Clear", command=lambda: self.log.delete("1.0", "end")).pack(side="right", padx=6)
        lf = tk.Frame(main, bg=c["line"]); lf.pack(fill="both")
        self.log = tk.Text(lf, height=9, wrap="word", font=self.f["mono"], bg=c["logbg"], fg=c["logfg"], insertbackground=c["logfg"], selectbackground=c["textsel"], relief="flat", padx=10, pady=8)
        sb = ttk.Scrollbar(lf, command=self.log.yview); self.log.configure(yscrollcommand=sb.set)
        sb.pack(side="right", fill="y"); self.log.pack(fill="both", expand=True)
        for tag, col in (("ok", c["logok"]), ("warn", c["logwarn"]), ("bad", c["logbad"]), ("cmd", c["logcmd"])):
            self.log.tag_configure(tag, foreground=col)
        self.pages = {}
        for key, _ in self.STEPS:
            f = ttk.Frame(self.host); getattr(self, f"_page_{key}")(f); self.pages[key] = f
        self.show("tools")

    def header(self, p, title, sub):
        ttk.Label(p, text=title, style="H1.TLabel").pack(anchor="w")
        ttk.Label(p, text=sub, style="Sub.TLabel", wraplength=int(720*self.k), justify="left").pack(anchor="w", pady=(2, 12))

    def card(self, p, **kw):
        o = tk.Frame(p, bg=self.c["line"]); o.pack(fill=kw.pop("fill", "x"), expand=kw.pop("expand", False), **kw)
        i = ttk.Frame(o, style="Panel.TFrame", padding=14); i.pack(fill="both", expand=True, padx=1, pady=1)
        return i

    def tree(self, parent, cols, height=7):
        t = ttk.Treeview(parent, columns=[c[0] for c in cols], show="headings", height=height, selectmode="browse")
        for key, title, w, stretch in cols:
            t.heading(key, text=title, anchor="w"); t.column(key, width=int(w*self.k), minwidth=int(60*self.k), anchor="w", stretch=stretch)
        for tag, col in (("ok", self.c["ok"]), ("warn", self.c["warn"]), ("bad", self.c["bad"]), ("dim", self.c["dim"])):
            t.tag_configure(tag, foreground=col)
        return t

    def nav_buttons(self, parent, back=None, nxt=None, nxt_text=None):
        row = ttk.Frame(parent, style="Panel.TFrame"); row.pack(fill="x", side="bottom", pady=(12, 0))
        if nxt:
            ttk.Button(row, text=nxt_text or "Next →", command=lambda: self.show(nxt)).pack(side="right")
        if back:
            ttk.Button(row, text="← Back", command=lambda: self.show(back)).pack(side="right", padx=8)
        return row

    def show(self, key):
        if self.busy and key != "build":
            pass
        for p in self.pages.values():
            p.pack_forget()
        self.pages[key].pack(fill="both", expand=True)
        for k, b in self.nav.items():
            b.configure(bg=self.c["sel"] if k == key else self.c["side"], fg=self.c["selfg"] if k == key else self.c["sidefg"])
        {"efi": self.refresh_efi, "usb": self.refresh_disks, "build": self.refresh_summary}.get(key, lambda: None)()

    def mark(self, key, ok):
        i = [k for k, _ in self.STEPS].index(key) + 1
        label = dict(self.STEPS)[key]
        self.nav[key].configure(text=f"{'✓' if ok else i}  {label}")

    # ----- 1 tools
    def _page_tools(self, f):
        self.header(f, "Tools", "The stick is partitioned and formatted with standard Linux tools. "
                    "This checks they are installed. Nothing is changed until you press Build.")
        card = self.card(f, fill="both", expand=True)
        self.tools_tree = self.tree(card, [("tool", "Tool", 150, False), ("pkg", "Package", 160, False), ("state", "Status", 300, True)], 9)
        self.tools_tree.pack(fill="both", expand=True)
        row = self.nav_buttons(card, nxt="version")
        self.btn_tools = ttk.Button(row, text="Install missing", style="Accent.TButton", command=self.install_tools)
        self.btn_tools.pack(side="left")
        ttk.Button(row, text="Re-check", command=self.refresh_tools).pack(side="left", padx=8)

    def refresh_tools(self):
        t = self.tools_tree; t.delete(*t.get_children())
        names = PKG.get(self.pm or "apt", PKG["apt"])
        self.missing = []
        for tool in TOOLS:
            ok = have(tool) or (tool == "pkexec" and os.geteuid() == 0)
            if not ok:
                self.missing.append(names[tool])
            t.insert("", "end", values=(tool, names[tool], "installed" if ok else "missing"), tags=("ok" if ok else "bad",))
        self.missing = sorted(set(self.missing))
        if not self.pm:
            t.insert("", "end", values=("package manager", "—", "none found (pacman/apt/dnf/zypper) — install the packages yourself"), tags=("warn",))
        if VARIANT == "arch" and self.pm and self.pm != "pacman":
            t.insert("", "end", values=("distribution", self.pm, "this is the Arch edition — use the Linux edition here"), tags=("warn",))
        self.btn_tools.state(["!disabled"] if self.missing and self.pm and have("pkexec") or (self.missing and os.geteuid() == 0 and self.pm) else ["disabled"])
        self.mark("tools", not self.missing)

    def install_tools(self):
        if not self.missing or not self.pm:
            return
        cmds = []
        if self.pm == "apt":
            cmds.append(as_root(["apt-get", "update"]))
        cmds.append(as_root(INSTALL_CMD[self.pm] + self.missing))
        self.run_steps("Installing tools", cmds, done=self.refresh_tools)

    # ----- 2 version
    def _page_version(self, f):
        self.header(f, "macOS version", "The stick carries Apple's full installer for the version you pick. "
                    "26.6.2 is the version nullarc is tested on. (Apple's recovery on the stick only boots the installer; "
                    "on its own it would install the newest Tahoe.)")
        card = self.card(f, fill="both", expand=True)
        row = ttk.Frame(card, style="Panel.TFrame"); row.pack(fill="x", pady=(0, 10))
        ttk.Label(row, text="Version", style="Panel.TLabel").pack(side="left")
        ttk.Entry(row, textvariable=self.ver_var, width=12).pack(side="left", padx=8)
        ttk.Button(row, text="Load list from Apple", command=self.load_versions).pack(side="left")
        ttk.Label(row, text="Exact (26.6.2) or a prefix (26.6 = newest 26.6.x)", style="Mute.TLabel").pack(side="left", padx=10)
        self.ver_tree = self.tree(card, [("ver", "Version", 110, False), ("build", "Build", 110, False),
                                         ("size", "Size", 100, False), ("date", "Posted", 140, True)], 8)
        self.ver_tree.pack(fill="both", expand=True)
        self.ver_tree.bind("<<TreeviewSelect>>", lambda e: self.ver_tree.selection() and self.ver_var.set(self.ver_tree.selection()[0]))
        self.nav_buttons(card, back="tools", nxt="efi")

    def load_versions(self):
        self.capture = []
        self.run_steps("Reading Apple's catalog", [["python3", os.path.join(self.kit, "fetch_tahoe.py"), "--list"]],
                       done=self.show_versions, root=False)

    def show_versions(self):
        t = self.ver_tree; t.delete(*t.get_children()); self.versions = []
        key = lambda l: tuple(int(x) for x in re.findall(r"\d+", l.split()[0])) if l.strip() and l.strip()[0].isdigit() else ()
        for l in sorted(self.capture, key=key, reverse=True):
            m = re.match(r"^(\d+\.\d+(?:\.\d+)?)\s+(\S+)\s+([\d.]+) GB\s+posted (\S+)", l.strip())
            if m and m.group(1) not in t.get_children():
                self.versions.append(m.group(1))
                t.insert("", "end", iid=m.group(1), values=(m.group(1), m.group(2), m.group(3) + " GB", m.group(4)))
        if self.ver_var.get() in t.get_children():
            t.selection_set(self.ver_var.get()); t.see(self.ver_var.get())
        self.mark("version", bool(self.versions))

    # ----- 3 EFI
    def _page_efi(self, f):
        sub = ("Your OpenCore EFI folder (the one containing OC/). Leave it empty to find it automatically "
               "(bootctl, then /efi, /boot, /boot/efi). Only EFI/OC is copied; if EFI/BOOT holds systemd-boot, GRUB, "
               "rEFInd or Limine, OpenCore's own loader is downloaded for the stick.") if VARIANT == "arch" else \
              ("Your OpenCore EFI folder (the one containing OC/ and BOOT/). OC and BOOT are copied onto the stick; "
               "BOOT/BOOTx64.efi must be OpenCore's. Your EFI is only read.")
        self.header(f, "OpenCore EFI", sub)
        card = self.card(f)
        row = ttk.Frame(card, style="Panel.TFrame"); row.pack(fill="x")
        ttk.Label(row, text="EFI folder", style="Panel.TLabel").pack(side="left")
        e = ttk.Entry(row, textvariable=self.efi_var); e.pack(side="left", fill="x", expand=True, padx=8)
        e.bind("<KeyRelease>", lambda ev: self.refresh_efi())
        ttk.Button(row, text="Browse…", command=self.pick_efi).pack(side="left")
        quick = ttk.Frame(card, style="Panel.TFrame"); quick.pack(fill="x", pady=(8, 0))
        ttk.Label(quick, text="Mounted ESPs:", style="Mute.TLabel").pack(side="left")
        self.esp_box = ttk.Frame(quick, style="Panel.TFrame"); self.esp_box.pack(side="left", padx=6)
        self.efi_msg = tk.Label(card, text="", bg=self.c["panel"], anchor="w", justify="left",
                                wraplength=int(680*self.k), font=self.f["base"])
        self.efi_msg.pack(fill="x", pady=(12, 0))
        self.nav_buttons(card, back="version", nxt="usb")

    def pick_efi(self):
        d = filedialog.askdirectory(title="Choose the EFI folder (contains OC/)", initialdir=self.efi_var.get() or "/")
        if d:
            self.efi_var.set(d); self.refresh_efi()

    def refresh_efi(self):
        for w in self.esp_box.winfo_children():
            w.destroy()
        out = run(["findmnt", "-rno", "TARGET,FSTYPE"])
        for line in out.splitlines():
            p = line.split()
            if len(p) == 2 and p[1] == "vfat":
                ttk.Button(self.esp_box, text=p[0] + "/EFI", command=lambda m=p[0]: (self.efi_var.set(ci(m, "EFI") or m + "/EFI"), self.refresh_efi())).pack(side="left", padx=2)
        lvl, msg, _ = check_efi(self.efi_var.get().strip())
        self.efi_msg.configure(text=("✓ " if lvl == "ok" else "! " if lvl == "warn" else "✗ ") + msg,
                               fg={"ok": self.c["ok"], "warn": self.c["warn"], "bad": self.c["bad"]}[lvl])
        self.efi_level = lvl
        self.mark("efi", lvl != "bad")

    # ----- 4 USB
    def _page_usb(self, f):
        self.header(f, "USB stick", "Pick the stick to turn into the installer. It must be 32 GB or bigger. "
                    "EVERYTHING ON IT WILL BE ERASED. Internal and system disks can't be picked.")
        card = self.card(f, fill="both", expand=True)
        self.usb_tree = self.tree(card, [("dev", "Device", 110, False), ("model", "Model", 230, True), ("size", "Size", 90, False),
                                         ("tran", "Bus", 60, False), ("note", "", 190, False)], 7)
        self.usb_tree.pack(fill="both", expand=True)
        self.usb_tree.bind("<<TreeviewSelect>>", self.pick_disk)
        self.usb_msg = ttk.Label(card, text="", style="Mute.TLabel"); self.usb_msg.pack(anchor="w", pady=(8, 0))
        row = self.nav_buttons(card, back="efi", nxt="build")
        ttk.Button(row, text="Refresh", command=self.refresh_disks).pack(side="left")

    def refresh_disks(self):
        t = self.usb_tree; t.delete(*t.get_children())
        self.disks = {d["path"]: d for d in list_disks()}
        for d in self.disks.values():
            t.insert("", "end", iid=d["path"], values=(d["path"], d["model"], f"{d['size']/1e9:.1f} GB", d["tran"],
                                                       d["reason"] or ("in use: " + ", ".join(d["mounts"]) if d["mounts"] else "ready")),
                     tags=("dim" if d["reason"] else "ok",))
        cur = self.dev_var.get()
        if cur in self.disks and not self.disks[cur]["reason"]:
            t.selection_set(cur)
        else:
            self.dev_var.set("")
        ok = [d for d in self.disks.values() if not d["reason"]]
        self.usb_msg.configure(text="Plug in the stick and press Refresh." if not ok else "Select the stick.")
        self.mark("usb", bool(self.dev_var.get()))

    def pick_disk(self, _=None):
        sel = self.usb_tree.selection()
        if not sel:
            return
        d = self.disks.get(sel[0])
        if d and d["reason"]:
            self.usb_tree.selection_remove(sel[0])
            self.usb_msg.configure(text=f"{d['path']} can't be used: {d['reason']}.")
            return
        self.dev_var.set(sel[0])
        self.usb_msg.configure(text=f"Selected {d['path']}{' — ' + d['model'] if d['model'] != '—' else ''}, {d['size']/1e9:.1f} GB.")
        self.mark("usb", True)

    # ----- 5 build
    def _page_build(self, f):
        self.header(f, "Build", "Erases the stick, writes OpenCore + Apple's recovery to a 2 GB FAT32 partition and "
                    "Apple's full installer to the rest. Expect about 20 GB of downloads; an interrupted download "
                    "resumes when you build again.")
        card = self.card(f)
        self.summary = tk.Label(card, text="", bg=self.c["panel"], anchor="w", justify="left", font=self.f["base"])
        self.summary.pack(fill="x")
        pr = ttk.Frame(card, style="Panel.TFrame"); pr.pack(fill="x", pady=(12, 0))
        ttk.Label(pr, text="osxLOQ post-install", style="Panel.TLabel").pack(side="left")
        ttk.Entry(pr, textvariable=self.pi_var).pack(side="left", fill="x", expand=True, padx=8)
        ttk.Button(pr, text="Choose…", command=self.choose_postinstall).pack(side="left")
        ttk.Button(pr, text="Get from GitHub", command=self.get_postinstall).pack(side="left", padx=(6, 0))
        hint = ttk.Label(card, text="Optional. Puts the osxLOQ Post-Install app on the stick: run in recovery after the install, "
                         "it stages the 780M + RTX 4060 drivers for the first boot and sets up the Realtek Wi-Fi.",
                         style="Mute.TLabel", justify="left")
        hint.pack(anchor="w", fill="x", pady=(4, 0))
        card.bind("<Configure>", lambda e: hint.configure(wraplength=max(200, e.width - 40)), add="+")
        self.pi_var.trace_add("write", lambda *a: self.refresh_summary())
        row = ttk.Frame(card, style="Panel.TFrame"); row.pack(fill="x", pady=(12, 0))
        self.btn_build = ttk.Button(row, text="Erase stick and build", style="Danger.TButton", command=self.build)
        self.btn_build.pack(side="left")
        ttk.Button(row, text="Install steps", command=self.show_steps).pack(side="left", padx=8)
        self.needed = tk.Label(row, text="", bg=self.c["panel"], fg=self.c["warn"], font=self.f["base"])
        self.needed.pack(side="left", padx=8)
        pc = self.card(f, pady=(10, 0))
        self.stage = ttk.Label(pc, text="Not started", style="H2.TLabel"); self.stage.pack(anchor="w")
        self.bar = ttk.Progressbar(pc, style="Big.Horizontal.TProgressbar", mode="determinate", maximum=100)
        self.bar.pack(fill="x", pady=(8, 4))
        self.detail = ttk.Label(pc, text="", style="Mute.TLabel"); self.detail.pack(anchor="w")
        self.stages = ttk.Frame(pc, style="Panel.TFrame"); self.stages.pack(fill="x", pady=(8, 0))
        self.stage_lbls = {}
        for key, txt in (("check", "Check"), ("part", "Partition"), ("efi", "OpenCore"), ("rec", "Recovery"),
                         ("pkg", "Installer"), ("osx", "osxLOQ app"), ("done", "Done")):
            l = tk.Label(self.stages, text="○ " + txt, bg=self.c["panel"], fg=self.c["mute"], font=self.f["base"])
            l.pack(side="left", padx=(0, 16)); self.stage_lbls[key] = l

    def refresh_summary(self):
        d = self.disks.get(self.dev_var.get()) if hasattr(self, "disks") else None
        efi = self.efi_var.get().strip() or ("auto-detect" if VARIANT == "arch" else "— not set")
        lines = [f"macOS:       Tahoe {self.ver_var.get()}",
                 f"OpenCore:  {efi}",
                 "USB stick:  " + (f"{d['path']}{' — ' + d['model'] if d['model'] != '—' else ''}, {d['size']/1e9:.1f} GB" if d else "— not selected"),
                 "Post-install: " + (os.path.basename(self.pi_var.get().strip()) if self.pi_var.get().strip() else "— none (the stick works without it)")]
        self.summary.configure(text="\n".join(lines))
        problems = []
        if self.missing:
            problems.append("tools missing")
        if getattr(self, "efi_level", None) == "bad" or (VARIANT != "arch" and not self.efi_var.get().strip()):
            problems.append("EFI folder")
        if not d:
            problems.append("USB stick")
        pi = self.pi_var.get().strip()
        if pi and not os.path.isfile(pi):
            problems.append("post-install file not found")
        self.btn_build.state(["disabled"] if problems or self.busy else ["!disabled"])
        self.needed.configure(text=("Still needed: " + ", ".join(problems)) if problems and not self.busy else "")

    def build(self):
        d = self.disks.get(self.dev_var.get())
        if not d:
            return
        if not self.confirm_erase(d):
            return
        efi = self.efi_var.get().strip()
        cmd = ["bash", os.path.join(self.kit, "make-tahoe-usb.sh"), d["path"], efi, self.ver_var.get().strip() or "26.6.2"]
        if self.pi_var.get().strip():
            cmd += ["--postinstall", os.path.abspath(self.pi_var.get().strip())]
        if have("systemd-inhibit") and subprocess.run(["systemd-inhibit", "--list"], capture_output=True, env=child_env()).returncode == 0:
            # keep the laptop awake during the ~20 GB of downloads (only if logind is reachable)
            cmd = ["systemd-inhibit", "--what=sleep:idle", "--who=Tahoe USB Builder", "--why=Writing the macOS installer USB"] + cmd
        self.capture = []
        self.set_stage("check")
        self.bar.configure(mode="indeterminate"); self.bar.start(12)
        self.run_steps("Building the USB stick", [as_root(cmd)], done=self.build_done, stdin="ERASE\n")

    def confirm_erase(self, d):
        w = tk.Toplevel(self); w.title("Erase the USB stick?"); w.transient(self); w.resizable(False, False)
        w.configure(bg=self.c["panel"])
        fr = ttk.Frame(w, style="Panel.TFrame", padding=20); fr.pack(fill="both", expand=True)
        ttk.Label(fr, text="Everything on this stick will be erased", style="H2.TLabel").pack(anchor="w")
        ttk.Label(fr, text="   ".join(x for x in (d['path'], d['model'] if d['model'] != "—" else "", f"{d['size']/1e9:.1f} GB") if x), style="Panel.TLabel",
                  font=self.f["big"]).pack(anchor="w", pady=(10, 4))
        if d["mounts"]:
            ttk.Label(fr, text="Mounted now: " + ", ".join(d["mounts"]), style="Mute.TLabel").pack(anchor="w")
        ttk.Label(fr, text="Type ERASE to confirm:", style="Panel.TLabel").pack(anchor="w", pady=(14, 4))
        v = tk.StringVar(); e = ttk.Entry(fr, textvariable=v, width=20); e.pack(anchor="w"); e.focus_set()
        res = {"ok": False}
        row = ttk.Frame(fr, style="Panel.TFrame"); row.pack(fill="x", pady=(16, 0))
        go = ttk.Button(row, text="Erase and build", style="Danger.TButton", state="disabled",
                        command=lambda: (res.update(ok=True), w.destroy()))
        go.pack(side="right")
        ttk.Button(row, text="Cancel", command=w.destroy).pack(side="right", padx=8)
        v.trace_add("write", lambda *a: go.state(["!disabled"] if v.get() == "ERASE" else ["disabled"]))
        w.bind("<Escape>", lambda e: w.destroy())
        w.update_idletasks()
        x = self.winfo_rootx() + (self.winfo_width() - w.winfo_reqwidth()) // 2
        y = self.winfo_rooty() + (self.winfo_height() - w.winfo_reqheight()) // 3
        w.geometry(f"+{max(x, 0)}+{max(y, 0)}")
        self.confirm_win = w; self._erase_var = v; self._erase_go = go   # (used by the self-test)
        w.wait_visibility(); w.grab_set(); self.wait_window(w)
        return res["ok"]

    def set_stage(self, key):
        order = [k for k in self.stage_lbls]
        idx = order.index(key)
        for i, k in enumerate(order):
            txt = self.stage_lbls[k].cget("text")[2:]
            if i < idx or key == "done":
                self.stage_lbls[k].configure(text="✓ " + txt, fg=self.c["ok"])
            elif i == idx:
                self.stage_lbls[k].configure(text="● " + txt, fg=self.c["sel"])
            else:
                self.stage_lbls[k].configure(text="○ " + txt, fg=self.c["mute"])

    def on_line(self, line):
        """Map the script's output to stages and the progress bar."""
        s = line.strip()
        if s.startswith("== looking up"):
            self.set_stage("check"); self.stage.configure(text="Checking Apple's catalog")
        elif s.startswith("== partitioning"):
            self.set_stage("part"); self.stage.configure(text="Partitioning and formatting the stick")
        elif s.startswith(("== copying your OpenCore", "== EFI/BOOT")):
            self.set_stage("efi"); self.stage.configure(text="Copying OpenCore")
        elif s.startswith("== downloading Apple's Tahoe recovery"):
            self.set_stage("rec"); self.stage.configure(text="Downloading Apple's recovery image (~1 GB)")
            self.bar.stop(); self.bar.configure(mode="determinate", value=0)
        elif s.startswith("== osxLOQ post-install app"):
            self.set_stage("osx"); self.stage.configure(text="Copying the osxLOQ Post-Install app to the stick")
        elif s.startswith("== downloading the full"):
            t = s[3:].replace(" to the stick", ""); self.set_stage("pkg"); self.stage.configure(text=t[:1].upper() + t[1:])
            self.bar.stop(); self.bar.configure(mode="determinate", value=0)
        m = re.search(r"([\d.]+)\s*/\s*([\d.]+)\s*GB\s+([\d.]+)\s*MB/s", s)
        if m:
            done, total, rate = float(m.group(1)), float(m.group(2)), float(m.group(3))
            self.bar.configure(value=100 * done / total if total else 0)
            eta = (total - done) * 1000 / rate if rate > 0 else 0
            self.detail.configure(text=f"{done:.2f} of {total:.2f} GB · {rate:.1f} MB/s · about {int(eta//60)} min {int(eta%60)} s left")
            return True
        m = re.search(r"(\d{1,3}(?:\.\d+)?)\s*% downloaded", s)
        if m and self.stage_lbls["rec"].cget("text").startswith("●"):
            self.bar.configure(value=float(m.group(1)))
            mb = re.search(r"([\d.]+)/([\d.]+) MB", s)
            self.detail.configure(text=f"Recovery image: {float(mb.group(1)):.0f} of {float(mb.group(2)):.0f} MB · {m.group(1)}%"
                                  if mb else f"Recovery image {m.group(1)}%")
            return True
        return False

    def build_done(self):
        self.bar.stop()
        if self.last_rc == 0:
            self.set_stage("done"); self.bar.configure(mode="determinate", value=100)
            self.stage.configure(text="✓ The USB stick is ready"); self.detail.configure(text="Boot the laptop from it and follow the install steps.")
            self.show_steps()
        else:
            self.stage.configure(text="✗ Build failed — see Output"); self.bar.configure(value=0)
            last = next((l for l in reversed(self.capture) if l.strip().startswith("✗")), "")
            self.detail.configure(text=last.strip())
        self.refresh_disks(); self.refresh_summary()

    def choose_postinstall(self):
        _, home = user_info()
        f = filedialog.askopenfilename(title="Choose osxLOQ-postinstall.tar.gz", initialdir=os.path.join(home, "Downloads"),
                                       filetypes=[("osxLOQ post-install", "*.tar.gz"), ("All files", "*")])
        if f:
            self.pi_var.set(f)

    def get_postinstall(self):
        """Fetch the newest CI build with gh (get-postinstall.sh), into ~/Downloads."""
        _, home = user_info()
        self.capture = []
        def done():
            path = next((l.strip() for l in reversed(self.capture) if l.strip().endswith(".tar.gz")), "")
            if self.last_rc == 0 and os.path.isfile(path):
                self.pi_var.set(path)
        self.run_steps("Downloading the osxLOQ post-install bundle",
                       [["bash", os.path.join(self.kit, "get-postinstall.sh"), os.path.join(home, "Downloads")]], done=done)

    def show_steps(self):
        p = os.path.join(self.kit, "INSTALL-FROM-RECOVERY.txt")
        w = tk.Toplevel(self); w.title("Installing macOS from the stick"); w.geometry(f"{int(760*self.k)}x{int(560*self.k)}")
        t = tk.Text(w, wrap="word", font=self.f["mono"], padx=14, pady=12, relief="flat",
                    bg=self.c["panel"], fg=self.c["fg"], selectbackground=self.c["textsel"])
        sb = ttk.Scrollbar(w, command=t.yview); t.configure(yscrollcommand=sb.set)
        sb.pack(side="right", fill="y"); t.pack(fill="both", expand=True)
        t.insert("1.0", open(p).read() if os.path.exists(p) else "INSTALL-FROM-RECOVERY.txt not found")
        t.configure(state="disabled")
        self.steps_win = w

    # ----- process runner
    def run_steps(self, title, cmds, done=None, stdin=None, root=True):
        if self.busy:
            return
        self.busy = True; self.last_rc = None
        self.status.configure(text=title + "…", foreground=self.c["sel"])
        threading.Thread(target=self._worker, args=(title, cmds, done, stdin), daemon=True).start()
        if hasattr(self, "btn_build"):
            self.btn_build.state(["disabled"])

    def _worker(self, title, cmds, done, stdin):
        rc = 0
        for cmd in cmds:
            self.q.put(("cmd", "$ " + " ".join(cmd[cmd.index("bash") + 1:] if "bash" in cmd else cmd) + "\n"))
            try:
                p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=child_env(),
                                     stdin=subprocess.PIPE if stdin else subprocess.DEVNULL)
                self.proc = p
                if stdin:
                    p.stdin.write(stdin.encode()); p.stdin.close()
                buf = b""
                while True:
                    ch = p.stdout.read1(4096) if hasattr(p.stdout, "read1") else p.stdout.read(1)
                    if not ch:
                        break
                    buf += ch
                    parts = re.split(rb"(\r|\n)", buf)
                    buf = parts.pop()  # incomplete tail
                    for i in range(0, len(parts), 2):
                        txt = parts[i].decode("utf-8", "replace"); sep = parts[i + 1]
                        self.q.put(("progress" if sep == b"\r" else "line", re.sub(r"\x1b\[[0-9;]*m", "", txt)))
                if buf:
                    self.q.put(("line", buf.decode("utf-8", "replace")))
                rc = p.wait()
            except FileNotFoundError as e:
                self.q.put(("bad", f"✗ {e}\n")); rc = 127
            if rc in (126, 127) and cmd[0] == "pkexec":
                self.q.put(("bad", "✗ authorisation cancelled or pkexec unavailable\n"))
            if rc:
                break
        self.proc = None
        self.q.put(("done", (title, rc, done)))

    def _pump(self):
        try:
            while True:
                kind, val = self.q.get_nowait()
                if kind == "done":
                    title, rc, done = val
                    self.busy = False; self.last_rc = rc
                    self.status.configure(text=f"{title}: {'done' if rc == 0 else f'failed (exit {rc})'}",
                                          foreground=self.c["ok"] if rc == 0 else self.c["bad"])
                    if done:
                        done()
                    if hasattr(self, "btn_build"):
                        self.refresh_summary()
                    continue
                if kind == "progress":
                    if val.strip():
                        self.on_line(val)
                        self.status.configure(text=val.strip()[:90])
                    continue
                if kind == "line":
                    if re.search(r"Type ERASE to continue:", val):
                        val = re.sub(r".*Type ERASE to continue:\s*", "✓ erase confirmed in the app\n", val)
                    self.capture.append(val)
                    if self.on_line(val):
                        continue
                    s = val.lstrip()
                    tag = "ok" if s.startswith("✓") else "bad" if s.startswith("✗") else "warn" if s.startswith("!") else ""
                    self.log.insert("end", val + "\n", tag)
                else:
                    self.log.insert("end", val, kind)
                self.log.see("end")
        except queue.Empty:
            pass
        self.after(80, self._pump)

    def copy_log(self):
        self.clipboard_clear(); self.clipboard_append(self.log.get("1.0", "end"))

    def on_close(self):
        if self.busy and not messagebox.askyesno("Tahoe USB Builder", "The stick is still being built. Quit anyway?\n\n"
                                                 "The stick will be unusable until you build it again "
                                                 "(downloads resume where they stopped)."):
            return
        self.destroy()


def main():
    if "--version" in sys.argv:
        print(VERSION, VARIANT); return
    if "--appearance" in sys.argv:     # what systheme reads from the desktop
        a = systheme.read_appearance(); c = systheme.palette(a)
        print(f"{'dark' if a['dark'] else 'light'}, accent {c['sel']}, font {a['font']}, mono {a['mono']} "
              f"({', '.join(a['source'])})"); return
    if "--check-python" in sys.argv:   # what the kit's scripts will see: the system python3 reading a plist
        probe = ["python3", "-c", "import plistlib, pyexpat; print('python3 OK, expat', pyexpat.EXPAT_VERSION)"]
        r = subprocess.run(probe, capture_output=True, text=True, env=child_env())
        print((r.stdout + r.stderr).strip()); sys.exit(r.returncode)
    App().mainloop()


if __name__ == "__main__":
    main()
