#!/usr/bin/env python3
"""osxLOQ Setup — macOS Tahoe on the Ryzen 7 7840HS / Radeon 780M laptop, from Linux, in one window.

This laptop (the OpenCore kit, opencore-kit/, bundled):
  1. System check  — tools for every step (installed with pacman, apt, dnf or zypper: deps.sh), CPU, GPUs, Wi-Fi, ESP
  2. ACPI tables   — dumps this laptop's ACPI tables, generates and compiles the SSDTs
  3. OpenCore      — previews, then copies kexts + SSDTs into the EFI and updates config.plist (backup first)
                     with “Make macOS Tahoe boot from this EFI” (on): opencore-kit/tahoe_fixes.py
Installer USB (the Tahoe kit, tahoe-kit/, bundled):
  4. macOS version — the Tahoe full installers Apple still serves (default 26.6.2)
  5. Stick EFI     — the EFI the stick boots (the one step 3 prepared), checked by check_efi.py: it must boot macOS here
  6. USB stick     — 32 GB or bigger, never an internal or system disk
  7. Build         — typed ERASE, then make-tahoe-usb.sh; optionally with the osxLOQ Post-Install app on the stick
Restore EFI backup — puts a backup made by step 3 back.
Update built stick — checks a stick built earlier against this version's files (kexts, Wi-Fi kexts, Partition Manager, OpenCore
  settings for a stick, the osxLOQ post-install folder) and updates what is older, without erasing it: stick-update.sh.
Updates — a newer osxLOQ Setup, checked when the app starts and on request (updates.py). Kexts, the graphics driver
  and the other components it is built from are brought up to date by a GitHub workflow (.github/workflows/upstream.yml),
  which tests them and publishes a new release; this check is how they reach you.
Steps that need root run through pkexec. Works on any distribution with one of those package managers.
"""
import glob, importlib.util, json, os, pwd, queue, re, shutil, subprocess, sys, tempfile, threading, time
import plistlib  # noqa: F401  (not used here: the kit's check_efi.py, loaded at run time, needs it bundled)
import tkinter as tk
# shared with the other osxLOQ apps: follow the desktop's light/dark mode, accent colour, GTK/KDE theme and fonts
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "common"))
import systheme  # noqa: E402
import updates  # noqa: E402

from tkinter import ttk, filedialog, messagebox

APP = "osxLOQ Setup"
VERSION = "2.9.0"
MIN_SIZE = 28_000_000_000
# tool -> what it is for (package names per distribution come from deps.sh)
TOOLS = [("python3", "config.plist, Apple's catalog"), ("iasl", "compiling the SSDTs"), ("lspci", "hardware check"),
         ("curl", "downloads"), ("unzip", "Wi-Fi kexts, OpenCore release"), ("tar", "EFI backups"),
         ("findmnt", "finding the ESP"), ("lsblk", "listing disks"), ("sgdisk", "USB: partitions"),
         ("mkfs.vfat", "USB: FAT32"), ("mkfs.exfat", "USB: exFAT"), ("partprobe", "USB: re-reading partitions"),
         ("pkexec", "steps that need root")]
LOADERS = [("GNU GRUB", "GRUB"), ("grub_", "GRUB"), ("UEFI SHIM", "shim"), ("systemd-boot", "systemd-boot"),
           ("LoaderInfo", "systemd-boot"), ("rEFInd", "rEFInd"), ("imine", "Limine"), ("Windows Boot Manager", "Windows")]
RTW89_RE = r"\[10ec:(b851|8852|a85a|b852|b85b|b520|c852|8922|892b|892d|882d|895d)\]"
STEPS = [("system", "System check", "laptop"), ("acpi", "ACPI tables", "laptop"), ("opencore", "OpenCore", "laptop"),
         ("version", "macOS version", "usb"), ("stickefi", "Stick EFI", "usb"), ("usb", "USB stick", "usb"),
         ("build", "Build", "usb")]


# ---------------------------------------------------------------------------------- helpers
def partmgr_version(ockit):
    """The pinned Partition Manager release (opencore-kit/partmgr/fetch-partmgr.sh)."""
    try:
        with open(os.path.join(ockit, "partmgr", "fetch-partmgr.sh")) as f:
            return next((l.split("=", 1)[1].strip() for l in f if l.startswith("VERSION=")), "")
    except OSError:
        return ""

def bundled(*p):
    return os.path.join(getattr(sys, "_MEIPASS", os.path.dirname(os.path.abspath(__file__))), *p)


def user_info():
    pw = pwd.getpwuid(int(os.environ.get("PKEXEC_UID", os.getuid())))
    return pw.pw_name, pw.pw_dir


def desktop_account():
    """The person using the window: the desktop's user even when started with sudo (user_info() is then root)."""
    return systheme.desktop_user() or pwd.getpwuid(int(os.environ.get("PKEXEC_UID", os.getuid())))


def config_home():
    return os.environ.get("OSXLOQ_CONFIG_HOME") or desktop_account().pw_dir


def kit_dir():
    """The bundled kits (kit/opencore, kit/tahoe) copied to a persistent folder; every file that differs from the
    bundle is refreshed, and files the kits make (acpi/out, acpi/dump, wifi/cache, wifi/kexts) are kept."""
    if os.environ.get("OSXLOQ_KIT_DIR"):                    # test hook / running from the repository
        return os.environ["OSXLOQ_KIT_DIR"]
    _, home = user_info()
    dest = os.path.join(os.environ.get("XDG_DATA_HOME", os.path.join(home, ".local", "share")), "osxloq-setup", f"kit-{VERSION}")
    src = bundled("kit")
    for root, dirs, files in os.walk(src):
        rel = os.path.relpath(root, src)
        dirs[:] = [d for d in dirs if d != "__pycache__"]
        os.makedirs(os.path.join(dest, rel), exist_ok=True)
        for f in files:
            s_, d_ = os.path.join(root, f), os.path.join(dest, rel, f)
            with open(s_, "rb") as fh:
                new = fh.read()
            try:
                with open(d_, "rb") as fh:
                    same = fh.read() == new
            except OSError:
                same = False
            if not same:
                with open(d_ + ".new", "wb") as fh:
                    fh.write(new)
                os.replace(d_ + ".new", d_)
            if f.endswith((".sh", ".py")):
                os.chmod(d_, 0o755)
    return dest


# PyInstaller's onefile bootloader points LD_LIBRARY_PATH at its unpacked folder (the build machine's libexpat,
# libssl, libz…); every program started from here would load those instead of the system's. The system python3
# then cannot import pyexpat for plistlib ("undefined symbol: XML_GetCurrentByteIndex64").
_LIB_VARS = ("LD_LIBRARY_PATH", "LD_PRELOAD", "PYTHONHOME", "PYTHONPATH", "TCL_LIBRARY", "TK_LIBRARY")


def child_env():
    e = dict(os.environ)
    for k in _LIB_VARS:
        e.pop(k, None); e.pop(k + "_ORIG", None)
    return e


def have(cmd):
    return shutil.which(cmd) is not None


def run(cmd, timeout=15):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=child_env()).stdout
    except Exception:
        return ""


def as_root(cmd):
    """Run as root: directly if we already are, else through pkexec (which keeps only what env passes)."""
    user, _ = user_info()
    envs = ["env", f"SUDO_USER={user}", "PYTHONUNBUFFERED=1"]
    for k in ("ACPI_TABLES", "DEPS_OS_RELEASE"):            # test hooks only
        if os.environ.get(k):
            envs.append(f"{k}={os.environ[k]}")
    return envs + cmd if os.geteuid() == 0 else ["pkexec"] + envs + cmd


def ci(folder, name):
    try:
        for e in os.listdir(folder):
            if e.lower() == name.lower():
                return os.path.join(folder, e)
    except OSError:
        pass
    return None


def cpu_info():
    try:
        t = open("/proc/cpuinfo").read()
    except OSError:
        return "unknown", None
    model = re.search(r"^model name\s*:\s*(.+)$", t, re.M)
    cores = re.search(r"^cpu cores\s*:\s*(\d+)", t, re.M)
    return (model.group(1).strip() if model else "unknown"), (int(cores.group(1)) if cores else None)


def pci_lines():
    return [l for l in run(["lspci", "-nn"]).splitlines() if l.strip()] if have("lspci") else []


def find_esps():
    """vfat mounts that look like an ESP, best guess first."""
    out = run(["findmnt", "-rno", "TARGET,FSTYPE"])
    mounts = [l.split()[0] for l in out.splitlines() if len(l.split()) == 2 and l.split()[1] == "vfat"]
    bc = run(["bootctl", "--print-esp-path"]).strip() if have("bootctl") else ""
    order = []
    for m in [bc, "/efi", "/boot", "/boot/efi"] + mounts:
        if m and m in mounts and m not in order:
            order.append(m)
    return order


def guess_efi():
    """(efi_path, note). Works without root when the ESP is world-readable."""
    for esp in find_esps():
        e = ci(esp, "EFI")
        if e is None:
            try:
                os.listdir(esp)
            except PermissionError:
                return os.path.join(esp, "EFI"), f"{esp} is root-only; OC/ is checked when needed"
            continue
        oc = ci(e, "OC")
        if oc and ci(oc, "OpenCore.efi"):
            return e, "OpenCore found"
    return "", "no EFI/OC found on a mounted ESP — choose the folder"


def root_only(efi):
    """True when the EFI folder (or the ESP above it) exists but this user can't read it."""
    for p in (efi, os.path.dirname(efi)):
        try:
            os.listdir(p)
        except PermissionError:
            return True
        except OSError:
            continue
        else:
            break
    oc = ci(efi, "OC") if os.path.isdir(efi) else None
    cfg = ci(oc, "config.plist") if oc else None
    try:
        cfg and open(cfg, "rb").close()
    except PermissionError:
        return True
    return False


def loader_of(efi):
    """What EFI/BOOT/BOOTx64.efi is (the stick gets OpenCore's own when it is not OpenCore)."""
    boot = ci(efi, "BOOT") if efi else None
    bx = ci(boot, "BOOTx64.efi") if boot else None
    if not bx:
        return "none"
    try:
        data = open(bx, "rb").read()
    except OSError:
        return None
    return next((name for sig, name in LOADERS if sig.encode() in data), "OpenCore")


def list_disks():
    out = run(["lsblk", "-J", "-b", "-o", "NAME,PATH,SIZE,MODEL,VENDOR,TRAN,RM,TYPE,MOUNTPOINTS"]) or \
          run(["lsblk", "-J", "-b", "-o", "NAME,PATH,SIZE,MODEL,VENDOR,TRAN,RM,TYPE,MOUNTPOINT"])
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
        reason = "system disk" if mps & sysmounts else "smaller than 32 GB" if size < MIN_SIZE else \
                 "not a USB/removable disk" if not usb and d.get("type") != "loop" else ""
        res.append(dict(path=d.get("path") or "/dev/" + d["name"], size=size,
                        model=" ".join(x for x in ((d.get("vendor") or "").strip(), (d.get("model") or "").strip()) if x) or "—",
                        tran=(d.get("tran") or d.get("type") or "").upper(), mounts=sorted(mps), reason=reason))
    return res


def newest_postinstall():
    _, home = user_info()
    c = glob.glob(os.path.join(home, "Downloads", "osxLOQ-postinstall*.tar.gz"))
    return max(c, key=os.path.getmtime) if c else ""


def load_check_efi(path):
    """tahoe-kit/check_efi.py, imported from the kit (one implementation for the app, the script and CI)."""
    spec = importlib.util.spec_from_file_location("check_efi", path)
    mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
    return mod


# ---------------------------------------------------------------------------------- app
class App(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title(APP)
        try:
            self.iconphoto(True, tk.PhotoImage(file=bundled("icon.png")))
        except tk.TclError:
            pass
        self._scale()
        self.geometry(f"{int(1040*self.k)}x{int(760*self.k)}")
        self.minsize(int(880*self.k), int(640*self.k))
        self.q = queue.Queue()
        self.busy = False; self.proc = None; self.last_rc = None
        self.capture = []; self.versions = []; self.missing = []; self.disks = {}; self.efi_result = []
        self.snap = {}; self.asked_read = set()   # root-only EFI -> a copy this user can read (read-efi.sh)
        self.kit = kit_dir()
        self.ockit, self.tkit = os.path.join(self.kit, "opencore"), os.path.join(self.kit, "tahoe")
        self.deps = os.path.join(self.tkit, "deps.sh")
        self.model, self.cores = cpu_info()
        self.distro = run(["bash", self.deps, "--distro"]).strip() or "Linux"
        self.pm = run(["bash", self.deps, "--pm"]).strip()
        self.efi_var = tk.StringVar(); self.cores_var = tk.IntVar(value=0)
        self.wifi_var = tk.StringVar(value="auto"); self.rtw_var = tk.StringVar(value="auto")
        self.nullarc_var = tk.BooleanVar(value=True); self.partmgr_var = tk.BooleanVar(value=True)
        self.tahoe_var = tk.BooleanVar(value=True)
        self.ver_var = tk.StringVar(value="26.6.2"); self.dev_var = tk.StringVar()
        self.pi_var = tk.StringVar(value=newest_postinstall()); self.force_var = tk.BooleanVar(value=False)
        self.settings = updates.load_settings(config_home())
        self.autocheck_var = tk.BooleanVar(value=self.settings["check_on_start"])
        self.app_info = None; self.bg_busy = set()
        self._style()
        self._build()
        self.theme.follow()
        self.protocol("WM_DELETE_WINDOW", self.on_close)
        self.after(80, self._pump)
        self.after(150, self.refresh_system)
        if self.settings["check_on_start"] and not os.environ.get("OSXLOQ_NO_UPDATE_CHECK"):
            self.after(1500, lambda: self.check_app(quiet=True))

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
        side = tk.Frame(self, bg=c["side"], width=int(220*self.k)); side.pack(side="left", fill="y"); side.pack_propagate(False)
        tk.Label(side, text="osxLOQ Setup", bg=c["side"], fg=c["sidetitle"], font=self.f["h2"], anchor="w").pack(fill="x", padx=18, pady=(20, 2))
        tk.Label(side, text=f"Ryzen 7 7840HS\nRadeon 780M · RTX 4060\nmacOS Tahoe from {self.distro}", bg=c["side"], fg=c["sidefg"],
                 justify="left", anchor="w", font=self.f["small"], wraplength=int(175*self.k)).pack(fill="x", padx=18, pady=(0, 10))
        self.nav = {}
        group = None
        for i, (key, label, grp) in enumerate(STEPS, 1):
            if grp != group:
                group = grp
                tk.Label(side, text="THIS LAPTOP" if grp == "laptop" else "INSTALLER USB", bg=c["side"], fg=c["sidedim"],
                         anchor="w", font=self.f["small"]).pack(fill="x", padx=18, pady=(12, 2))
            b = tk.Label(side, text=f"{i}  {label}", bg=c["side"], fg=c["sidefg"], anchor="w", font=self.f["side"],
                         padx=18, pady=8, cursor="hand2")
            b.pack(fill="x"); b.bind("<Button-1>", lambda e, k=key: self.show(k)); self.nav[key] = b
        b = tk.Label(side, text="    Restore EFI backup", bg=c["side"], fg=c["sidefg"], anchor="w", font=self.f["side"],
                     padx=18, pady=8, cursor="hand2")
        b.pack(fill="x", pady=(12, 0)); b.bind("<Button-1>", lambda e: self.show("restore")); self.nav["restore"] = b
        b = tk.Label(side, text="    Update built stick", bg=c["side"], fg=c["sidefg"], anchor="w", font=self.f["side"],
                     padx=18, pady=8, cursor="hand2")
        b.pack(fill="x"); b.bind("<Button-1>", lambda e: self.show("stickupd")); self.nav["stickupd"] = b
        b = tk.Label(side, text="    Updates", bg=c["side"], fg=c["sidefg"], anchor="w", font=self.f["side"],
                     padx=18, pady=8, cursor="hand2")
        b.pack(fill="x"); b.bind("<Button-1>", lambda e: self.show("updates")); self.nav["updates"] = b
        self.ver_label = tk.Label(side, text=f"v{VERSION}\nkits: {self.kit.replace(user_info()[1], '~')}", bg=c["side"],
                                  fg=c["sidedim"], justify="left", wraplength=int(190*self.k), anchor="w", font=self.f["small"])
        self.ver_label.pack(side="bottom", fill="x", padx=18, pady=14)

        main = ttk.Frame(self, padding=(22, 18, 22, 10)); main.pack(side="left", fill="both", expand=True)
        self.host = ttk.Frame(main); self.host.pack(fill="both", expand=True)
        bar = ttk.Frame(main); bar.pack(fill="x", pady=(10, 2))
        ttk.Label(bar, text="Output", font=self.f["h2"]).pack(side="left")
        self.status = ttk.Label(bar, text="Ready", foreground=c["mute"]); self.status.pack(side="left", padx=12)
        ttk.Button(bar, text="Copy", command=self.copy_log).pack(side="right")
        ttk.Button(bar, text="Clear", command=lambda: self.log.delete("1.0", "end")).pack(side="right", padx=6)
        self.prog = ttk.Progressbar(bar, mode="indeterminate", length=int(140*self.k))
        lf = tk.Frame(main, bg=c["line"]); lf.pack(fill="both")
        self.log = tk.Text(lf, height=9, wrap="word", font=self.f["mono"], bg=c["logbg"], fg=c["logfg"],
                           insertbackground=c["logfg"], selectbackground=c["textsel"], relief="flat", padx=10, pady=8)
        sb = ttk.Scrollbar(lf, command=self.log.yview); self.log.configure(yscrollcommand=sb.set)
        sb.pack(side="right", fill="y"); self.log.pack(fill="both", expand=True)
        for tag, col in (("ok", c["logok"]), ("warn", c["logwarn"]), ("bad", c["logbad"]), ("cmd", c["logcmd"])):
            self.log.tag_configure(tag, foreground=col)
        self.pages = {}
        for key in [k for k, _, _ in STEPS] + ["restore", "stickupd", "updates"]:
            f = ttk.Frame(self.host); getattr(self, f"_page_{key}")(f); self.pages[key] = f
        self.show("system")

    def header(self, p, title, sub):
        ttk.Label(p, text=title, style="H1.TLabel").pack(anchor="w")
        lab = ttk.Label(p, text=sub, style="Sub.TLabel", justify="left"); lab.pack(anchor="w", fill="x", pady=(2, 12))
        p.bind("<Configure>", lambda e: lab.configure(wraplength=max(300, e.width - 10)), add="+")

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

    def wrap_label(self, parent, text="", style="Mute.TLabel"):
        lab = ttk.Label(parent, text=text, style=style, justify="left")
        parent.bind("<Configure>", lambda e: lab.configure(wraplength=max(200, e.width - 40)), add="+")
        return lab

    def nav_buttons(self, parent, back=None, nxt=None, nxt_text=None):
        row = ttk.Frame(parent, style="Panel.TFrame"); row.pack(fill="x", side="bottom", pady=(12, 0))
        if nxt:
            ttk.Button(row, text=nxt_text or "Next →", command=lambda: self.show(nxt)).pack(side="right")
        if back:
            ttk.Button(row, text="← Back", command=lambda: self.show(back)).pack(side="right", padx=8)
        return row

    def show(self, key):
        for p in self.pages.values():
            p.pack_forget()
        self.pages[key].pack(fill="both", expand=True)
        for k, b in self.nav.items():
            b.configure(bg=self.c["sel"] if k == key else self.c["side"], fg=self.c["selfg"] if k == key else self.c["sidefg"])
        {"acpi": self.refresh_acpi, "restore": self.refresh_backups, "stickefi": self.refresh_stick_efi,
         "usb": self.refresh_disks, "build": self.refresh_summary, "updates": self.show_updates,
         "stickupd": self.refresh_upd_disks}.get(key, lambda: None)()

    def mark(self, key, ok):
        i = [k for k, _, _ in STEPS].index(key) + 1
        label = next(l for k, l, _ in STEPS if k == key)
        self.nav[key].configure(text=f"{'✓' if ok else i}  {label}")

    # ================================================================= 1 system
    def _page_system(self, f):
        self.header(f, "System check", "What this laptop has, and the tools every step needs. Nothing is changed here; "
                    "missing tools are installed with your distribution's package manager.")
        card = self.card(f, fill="both", expand=True)
        self.sys_tree = self.tree(card, [("item", "Check", 130, False), ("value", "Found", 470, True), ("state", "Status", 110, False)], 12)
        self.sys_tree.pack(fill="both", expand=True)
        row = self.nav_buttons(card, nxt="acpi", nxt_text="Next: ACPI tables →")
        self.btn_deps = ttk.Button(row, text="Install missing tools", style="Accent.TButton", command=self.install_deps)
        self.btn_deps.pack(side="left")
        ttk.Button(row, text="Re-check", command=self.refresh_system).pack(side="left", padx=8)

    def refresh_system(self):
        t = self.sys_tree; t.delete(*t.get_children())
        add = lambda a, b, s, tag: t.insert("", "end", values=(a, b, s), tags=(tag,))
        add("Linux", f"{self.distro} — packages with {self.pm}" if self.pm else f"{self.distro} — no pacman/apt/dnf/zypper: install tools yourself",
            "OK" if self.pm else "Warning", "ok" if self.pm else "warn")
        miss = {}
        for line in run(["bash", self.deps, "--missing"] + [x for x, _ in TOOLS]).splitlines():
            p = line.split()
            if len(p) == 2 and not (p[0] == "pkexec" and os.geteuid() == 0):
                miss[p[0]] = p[1]
        self.missing = sorted(miss)
        add("Tools", "all present" if not miss else "missing: " + ", ".join(f"{k} ({v})" for k, v in sorted(miss.items())),
            "OK" if not miss else "Missing", "ok" if not miss else "bad")
        good_cpu = "7840" in self.model
        add("CPU", f"{self.model} — {self.cores or '?'} physical cores", "OK" if good_cpu else "Check", "ok" if good_cpu else "warn")
        pci = pci_lines()
        gpu = next((l for l in pci if re.search(r"\[1002:(15bf|1900|15c8|164e)\]", l)), None)
        add("Radeon", gpu.split(": ", 1)[-1] if gpu else ("lspci missing" if not pci else "no Radeon 780M/760M/740M found"),
            "OK" if gpu else "Check", "ok" if gpu else "warn")
        nv = next((l for l in pci if "[10de:" in l and re.search(r"VGA|3D", l)), None)
        add("NVIDIA", nv.split(": ", 1)[-1] if nv else "none found (BIOS GPU mode?)", "OK" if nv else "—", "ok" if nv else "warn")
        wifi = [l for l in pci if "Network controller" in l]
        intel = any("[8086:" in l for l in wifi); rtw = any(re.search(RTW89_RE, l, re.I) for l in wifi)
        note = "  → itlwm" if intel else "  → AirPort_RTW89 (preview driver)" if rtw else "" if not wifi else "  → no macOS driver"
        add("Wi-Fi", ("; ".join(l.split(": ", 1)[-1] for l in wifi) or ("lspci missing" if not pci else "none found")) + note,
            "OK" if intel or rtw else "No macOS", "ok" if intel or rtw else "warn")
        efi, note = guess_efi()
        if not self.efi_var.get():
            self.efi_var.set(efi)
        efi = self.efi_var.get().strip() or efi
        if efi and root_only(efi):
            v = self.snap.get(efi)
            oc = ci(v, "OC") if v else None
            if oc and ci(oc, "OpenCore.efi"):
                note = "OpenCore found"; shown = f"{efi}  (OpenCore found; root-only, read with your password)"
            elif v:
                note = "no OC"; shown = f"{efi}  (no EFI/OC/OpenCore.efi there)"
            else:
                shown = f"{efi}  (root-only: asking for your password to read it)"; self.read_efi(efi, then=self.refresh_system)
        else:
            shown = f"{efi or '—'}  ({note})"
        add("OpenCore EFI", shown, "OK" if note == "OpenCore found" else "Check", "ok" if note == "OpenCore found" else "warn")
        sb = run(["mokutil", "--sb-state"]) if have("mokutil") else ""
        if sb:
            on = "enabled" in sb.lower()
            add("Secure Boot", sb.strip(), "Turn off" if on else "OK", "bad" if on else "ok")
        if self.cores and not self.cores_var.get():
            self.cores_var.set(self.cores)
        self.btn_deps.state(["!disabled"] if self.missing and self.pm else ["disabled"])
        self.mark("system", not self.missing)

    def install_deps(self):
        if self.missing:
            self.run_steps("Installing tools", [as_root(["bash", self.deps, "--install"] + self.missing)], done=self.refresh_system)

    # ================================================================= 2 ACPI
    def _page_acpi(self, f):
        self.header(f, "ACPI tables", "Reads this laptop's DSDT, SSDTs and MADT from /sys/firmware/acpi/tables, "
                    "generates SSDT-EC, SSDT-USBX, SSDT-CPUR and SSDT-ALS0, and compiles them with iasl. "
                    "Everything added only appears under macOS. Nothing on the system is changed.")
        top = self.card(f)
        row = ttk.Frame(top, style="Panel.TFrame"); row.pack(fill="x")
        self.btn_acpi = ttk.Button(row, text="Dump & compile SSDTs", style="Accent.TButton", command=self.build_acpi)
        self.btn_acpi.pack(side="left")
        ttk.Button(row, text="Open output folder", command=lambda: self.open_path(os.path.join(self.ockit, "acpi", "out"))).pack(side="left", padx=8)
        ttk.Button(row, text="Next: OpenCore →", command=lambda: self.show("opencore")).pack(side="right")
        self.acpi_files = ttk.Label(top, text="", style="Mute.TLabel"); self.acpi_files.pack(anchor="w", pady=(10, 0))
        rep = self.card(f, fill="both", expand=True, pady=(10, 0))
        ttk.Label(rep, text="What was found (report.txt)", style="H2.TLabel").pack(anchor="w", pady=(0, 6))
        self.acpi_report = tk.Text(rep, height=8, wrap="word", font=self.f["mono"], relief="flat",
                                   bg=self.c["textbg"], fg=self.c["fg"], padx=8, pady=6)
        self.acpi_report.pack(fill="both", expand=True)

    def refresh_acpi(self):
        out = os.path.join(self.ockit, "acpi", "out")
        amls = sorted(os.path.basename(p) for p in glob.glob(os.path.join(out, "*.aml")))
        self.acpi_files.configure(text=("Compiled: " + "   ".join("✓ " + a for a in amls)) if amls else "Not built yet.",
                                  foreground=self.c["ok"] if amls else self.c["mute"])
        self.acpi_report.delete("1.0", "end")
        rp = os.path.join(out, "report.txt")
        self.acpi_report.insert("1.0", open(rp).read() if os.path.exists(rp) else "—")
        self.btn_acpi.state(["!disabled"] if have("iasl") else ["disabled"])
        if not have("iasl"):
            self.acpi_files.configure(text="iasl is missing — install it on the System check page first.", foreground=self.c["bad"])
        self.mark("acpi", bool(amls))
        return amls

    def build_acpi(self):
        self.run_steps("Building SSDTs", [as_root(["bash", os.path.join(self.ockit, "acpi", "build-acpi.sh")])], done=self.refresh_acpi)

    # ================================================================= 3 OpenCore
    def _page_opencore(self, f):
        self.header(f, "OpenCore", "Copies the kexts (plus the Realtek Wi-Fi kexts if you have that card) and your SSDTs into "
                    "the EFI, then updates config.plist: kext order, ACPI entries, AMD patches with your core count, nullarc "
                    "boot settings, the Partition Manager entry in the picker, and what macOS Tahoe needs to boot from this EFI. A full backup of the EFI is saved to your home folder first. The USB stick is built from this EFI.")
        card = self.card(f)
        g = ttk.Frame(card, style="Panel.TFrame"); g.pack(fill="x"); g.columnconfigure(1, weight=1)
        ttk.Label(g, text="EFI folder", style="Panel.TLabel").grid(row=0, column=0, sticky="w", pady=4)
        ttk.Entry(g, textvariable=self.efi_var).grid(row=0, column=1, sticky="ew", padx=8)
        ttk.Button(g, text="Browse…", command=self.pick_efi).grid(row=0, column=2)
        ttk.Label(g, text="The folder that contains OC/ — e.g. /efi/EFI or /boot/EFI", style="Mute.TLabel").grid(row=1, column=1, sticky="w", padx=8)
        ttk.Label(g, text="CPU cores", style="Panel.TLabel").grid(row=2, column=0, sticky="w", pady=(10, 4))
        ttk.Spinbox(g, from_=1, to=64, textvariable=self.cores_var, width=6).grid(row=2, column=1, sticky="w", padx=8, pady=(10, 4))
        ttk.Label(g, text="Intel Wi-Fi kexts", style="Panel.TLabel").grid(row=3, column=0, sticky="w", pady=4)
        ttk.Combobox(g, textvariable=self.wifi_var, values=("auto", "yes", "no"), width=8, state="readonly").grid(row=3, column=1, sticky="w", padx=8)
        ttk.Label(g, text="Realtek Wi-Fi", style="Panel.TLabel").grid(row=4, column=0, sticky="w", pady=4)
        rw = ttk.Frame(g, style="Panel.TFrame"); rw.grid(row=4, column=1, columnspan=2, sticky="w", padx=8)
        ttk.Combobox(rw, textvariable=self.rtw_var, values=("auto", "yes", "no"), width=8, state="readonly").pack(side="left")
        ttk.Label(rw, text="RTL8852BE: AirPort_RTW89 0.7.1 (preview; keep a USB EFI at hand)", style="Mute.TLabel").pack(side="left", padx=8)
        ttk.Checkbutton(g, text="Apply nullarc boot settings", variable=self.nullarc_var,
                        style="Panel.TCheckbutton").grid(row=5, column=1, sticky="w", padx=8, pady=(8, 0))
        ttk.Label(g, text="boot-args, SIP 7F0A0000, SecureBootModel Disabled", style="Mute.TLabel").grid(row=6, column=1, sticky="w", padx=30)
        ttk.Checkbutton(g, text="Partition Manager in the OpenCore picker", variable=self.partmgr_var,
                        style="Panel.TCheckbutton").grid(row=7, column=1, sticky="w", padx=8, pady=(8, 0))
        ttk.Label(g, text=f"PartMgr.efi {partmgr_version(self.ockit)}: GParted-style, before any OS starts; resizes FAT32, ext4 and NTFS, moves partitions, drag to resize, light/dark theme",
                  style="Mute.TLabel", wraplength=int(540*self.k), justify="left").grid(row=8, column=1, columnspan=2, sticky="w", padx=30)
        ttk.Checkbutton(g, text="Make macOS Tahoe boot from this EFI after installing", variable=self.tahoe_var,
                        style="Panel.TCheckbutton").grid(row=9, column=1, sticky="w", padx=8, pady=(8, 0))
        ttk.Label(g, text="a Mac model Tahoe accepts (new serials only if needed), the memory settings this laptop needs, "
                          "CPU, HPET, APFS and NVRAM fixes", style="Mute.TLabel", wraplength=int(540*self.k),
                  justify="left").grid(row=10, column=1, columnspan=2, sticky="w", padx=30)
        row = ttk.Frame(card, style="Panel.TFrame"); row.pack(fill="x", pady=(14, 0))
        ttk.Button(row, text="Preview changes", command=lambda: self.install(dry=True)).pack(side="left")
        self.btn_install = ttk.Button(row, text="Install into EFI", style="Accent.TButton", command=lambda: self.install(dry=False))
        self.btn_install.pack(side="left", padx=8)
        ttk.Button(row, text="Restore boot option", command=self.boot_entry).pack(side="left")
        ttk.Button(row, text="Next: installer USB →", command=lambda: self.show("version")).pack(side="right")
        res = self.card(f, fill="both", expand=True, pady=(10, 0))
        ttk.Label(res, text="Changes", style="H2.TLabel").pack(anchor="w", pady=(0, 6))
        self.changes = tk.Text(res, height=8, wrap="word", font=self.f["mono"], relief="flat", bg=self.c["textbg"], fg=self.c["fg"], padx=8, pady=6)
        csb = ttk.Scrollbar(res, command=self.changes.yview); self.changes.configure(yscrollcommand=csb.set)
        csb.pack(side="right", fill="y"); self.changes.pack(fill="both", expand=True)
        self.changes.insert("1.0", "Run “Preview changes” to see exactly what will be changed.")
        for tag, col in (("ok", self.c["ok"]), ("warn", self.c["warn"]), ("bad", self.c["bad"])):
            self.changes.tag_configure(tag, foreground=col)

    def boot_entry(self):
        """The firmware's "OpenCore" boot option: re-created if it's missing (e.g. a USB OpenCore with LauncherOption
        Full rewrote it to the stick, and the firmware dropped it once the stick was removed)."""
        efi = self.efi_var.get().strip()
        if not efi:
            return
        self.run_steps("OpenCore boot option", [as_root(["bash", os.path.join(self.ockit, "boot-entry.sh"), efi])])

    def pick_efi(self):
        d = filedialog.askdirectory(title="Choose the EFI folder (contains OC/)", initialdir=self.efi_var.get() or "/")
        if d:
            self.efi_var.set(d)

    def install_cmd(self, dry):
        cmd = ["bash", os.path.join(self.ockit, "install-into-efi.sh"), self.efi_var.get().strip()]
        if self.cores_var.get():
            cmd += ["--cores", str(self.cores_var.get())]
        cmd += ["--intel-wifi", self.wifi_var.get(), "--realtek-wifi", self.rtw_var.get()]
        if not self.nullarc_var.get():
            cmd.append("--no-nullarc")
        if not self.partmgr_var.get():
            cmd.append("--no-partmgr")
        if self.tahoe_var.get():
            cmd.append("--tahoe-fixes")
        if dry:
            cmd.append("--dry-run")
        return as_root(cmd)

    def install(self, dry):
        if not self.efi_var.get().strip():
            messagebox.showwarning(APP, "Choose the EFI folder first."); return
        if not self.refresh_acpi():
            messagebox.showwarning(APP, "Build the SSDTs on the ACPI tables page first."); self.show("acpi"); return
        if not dry:
            _, home = user_info()
            if not messagebox.askyesno(APP, f"Install into {self.efi_var.get()}?\n\nA full backup is written to "
                                       f"{home}/EFI-backup-<date>.tar.gz first, and you can put it back with Restore EFI backup.",
                                       icon="warning"):
                return
        self.changes.delete("1.0", "end")
        self.run_steps("Previewing" if dry else "Installing into the EFI", [self.install_cmd(dry)], done=lambda: self.show_changes(dry))

    def show_changes(self, dry):
        self.changes.delete("1.0", "end")
        for l in [l for l in self.capture if l.strip() and not l.startswith("== EFI")]:
            tag = "ok" if l.startswith(("✓", "  +")) else "bad" if l.startswith("✗") else \
                  "warn" if ("Differs" in l or "lacks" in l or "disabled" in l or l.startswith("  ")) else ""
            self.changes.insert("end", l + "\n", tag)
        if not dry and self.last_rc == 0:
            self.mark("opencore", True); self.refresh_backups(); self.efi_result = []
            self.forget_efi_copy(self.efi_var.get().strip())

    # ================================================================= 4 version
    def _page_version(self, f):
        self.header(f, "macOS version", "The stick carries Apple's full installer for the version you pick. 26.6.2 is the version "
                    "nullarc is tested on. (Apple's recovery on the stick only boots the installer; on its own it would install the newest Tahoe.)")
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
        self.nav_buttons(card, back="opencore", nxt="stickefi")

    def load_versions(self):
        self.run_steps("Reading Apple's catalog", [["python3", os.path.join(self.tkit, "fetch_tahoe.py"), "--list"]], done=self.show_versions)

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

    # ================================================================= 5 stick EFI
    def _page_stickefi(self, f):
        self.header(f, "Stick EFI", "The stick boots a copy of this EFI's OC folder (with verbose boot, and PhxBringup off while "
                    "installing), so it must already boot macOS on this laptop. Normally that's the EFI step 3 prepared. "
                    "If EFI/BOOT holds systemd-boot, GRUB, rEFInd or Limine, OpenCore's own loader is downloaded for the stick.")
        card = self.card(f)
        row = ttk.Frame(card, style="Panel.TFrame"); row.pack(fill="x")
        ttk.Label(row, text="EFI folder", style="Panel.TLabel").pack(side="left")
        e = ttk.Entry(row, textvariable=self.efi_var); e.pack(side="left", fill="x", expand=True, padx=8)
        e.bind("<FocusOut>", lambda ev: self.refresh_stick_efi())
        ttk.Button(row, text="Browse…", command=lambda: (self.pick_efi(), self.refresh_stick_efi())).pack(side="left")
        quick = ttk.Frame(card, style="Panel.TFrame"); quick.pack(fill="x", pady=(8, 0))
        ttk.Label(quick, text="Mounted ESPs:", style="Mute.TLabel").pack(side="left")
        self.esp_box = ttk.Frame(quick, style="Panel.TFrame"); self.esp_box.pack(side="left", padx=6)
        res = self.card(f, fill="both", expand=True, pady=(10, 0))
        ttk.Label(res, text="Ready to boot macOS on this laptop?", style="H2.TLabel").pack(anchor="w", pady=(0, 6))
        self.efi_tree = self.tree(res, [("state", "", 70, False), ("msg", "Check", 600, True)], 8)
        self.efi_tree.pack(fill="both", expand=True)
        self.efi_msg = self.wrap_label(res, style="Panel.TLabel"); self.efi_msg.pack(anchor="w", fill="x", pady=(8, 0))
        row = self.nav_buttons(res, back="version", nxt="usb")
        ttk.Button(row, text="Check again", command=lambda: self.refresh_stick_efi(force=True)).pack(side="left")
        self.btn_rootcheck = ttk.Button(row, text="Read EFI again", command=lambda: self.read_efi(self.efi_var.get().strip(),
                                                                                              then=self.refresh_stick_efi, force=True))
        self.btn_rootcheck.pack(side="left", padx=8)
        ttk.Button(row, text="Go to OpenCore", command=lambda: self.show("opencore")).pack(side="left")

    def refresh_stick_efi(self, force=False):
        for w in self.esp_box.winfo_children():
            w.destroy()
        for m in find_esps():
            ttk.Button(self.esp_box, text=m + "/EFI", command=lambda m=m: (self.efi_var.set(ci(m, "EFI") or m + "/EFI"),
                                                                       self.refresh_stick_efi(True))).pack(side="left", padx=2)
        efi = self.efi_var.get().strip()
        if not efi:
            self.show_efi_result([("bad", "Choose the EFI folder (the one that contains OC/)")]); return
        view = efi
        if root_only(efi):
            if efi not in self.snap:
                self.show_efi_result([("warn", f"{efi} is readable by root only: asking for your password to read it "
                                       "(nothing is changed)")])
                self.read_efi(efi, then=self.refresh_stick_efi)
                return
            view = self.snap[efi]
        try:
            mod = load_check_efi(os.path.join(self.tkit, "check_efi.py"))
            res = mod.check(view, self.cores_var.get() or None)
        except Exception as e:
            res = [("warn", f"could not run check_efi.py: {e}")]
        if view != efi:
            res.insert(0, ("ok", f"{efi} is root-only: read with your password (a private copy was checked)"))
        ld = loader_of(view)
        if ld and ld != "OpenCore":
            res.append(("ok", "EFI/BOOT/BOOTx64.efi is " + ("missing" if ld == "none" else ld) +
                        ": the stick gets OpenCore's own loader from the matching OpenCore release"))
        self.show_efi_result(res)

    def read_efi(self, efi, then=None, force=False):
        """A root-only EFI: read-efi.sh (through pkexec) copies what the checks need into a folder this user owns.
        Asked once per folder unless force; actions (install, build) still use the real EFI."""
        if not efi or self.busy or (efi in self.asked_read and not force):
            return
        self.asked_read.add(efi)
        user, _ = user_info()
        d = tempfile.mkdtemp(prefix="osxloq-efi-")
        if os.geteuid() == 0:
            os.chown(d, pwd.getpwnam(user).pw_uid, pwd.getpwnam(user).pw_gid)
        def done():
            if self.last_rc == 0:
                old = self.snap.get(efi)
                self.snap[efi] = d
                if old and old != d:
                    shutil.rmtree(old, ignore_errors=True)
            else:
                shutil.rmtree(d, ignore_errors=True)
            self.efi_result = []
            if then:
                then()
        self.run_steps("Reading the EFI (root-only)", [as_root(["bash", os.path.join(self.tkit, "read-efi.sh"), efi, d, user])], done=done)

    def forget_efi_copy(self, efi):
        """After the EFI changed (install, restore): read it again next time."""
        d = self.snap.pop(efi, None); self.asked_read.discard(efi)
        if d:
            shutil.rmtree(d, ignore_errors=True)

    def show_efi_result(self, res):
        self.efi_result = res
        t = self.efi_tree; t.delete(*t.get_children())
        for lvl, msg in res:
            t.insert("", "end", values={"ok": ("✓", msg), "warn": ("!", msg), "bad": ("✗", msg)}[lvl], tags=(lvl,))
        bad = [m for l, m in res if l == "bad"]; root_only = any("readable by root only" in m for _, m in res)
        if bad:
            txt = "✗ The stick would not start the installer on this laptop. Run step 3 (OpenCore) on this EFI, then check again."
        elif root_only:
            txt = "! Waiting for your password to read the EFI (it is also checked when the stick is built)."
        else:
            txt = "✓ Ready: the stick can be built from this EFI." + (" Warnings concern the drivers after the install." if any(l == "warn" for l, _ in res) else "")
        self.efi_msg.configure(text=txt, foreground=self.c["bad"] if bad else self.c["warn"] if root_only else self.c["ok"])
        self.btn_rootcheck.state(["!disabled"] if self.efi_var.get().strip() in self.snap else ["disabled"])
        self.mark("stickefi", not bad and bool(res))

    # ================================================================= 6 USB
    def _page_usb(self, f):
        self.header(f, "USB stick", "Pick the stick to turn into the installer. It must be 32 GB or bigger. "
                    "EVERYTHING ON IT WILL BE ERASED. Internal and system disks can't be picked.")
        card = self.card(f, fill="both", expand=True)
        self.usb_tree = self.tree(card, [("dev", "Device", 110, False), ("model", "Model", 230, True), ("size", "Size", 90, False),
                                         ("tran", "Bus", 60, False), ("note", "", 190, False)], 7)
        self.usb_tree.pack(fill="both", expand=True)
        self.usb_tree.bind("<<TreeviewSelect>>", self.pick_disk)
        self.usb_msg = ttk.Label(card, text="", style="Mute.TLabel"); self.usb_msg.pack(anchor="w", pady=(8, 0))
        row = self.nav_buttons(card, back="stickefi", nxt="build")
        ttk.Button(row, text="Refresh", command=self.refresh_disks).pack(side="left")
        ttk.Button(row, text="Fix stick's OpenCore", command=self.fix_stick).pack(side="left", padx=8)
        self.wrap_label(card, "Fix stick's OpenCore: for a stick that's already built but whose OpenCore shows no macOS "
                        "entry, or that removes your OpenCore boot option when it boots. It makes the recovery visible "
                        "(HideAuxiliary, ScanPolicy), adds an HFS+ driver if the stick has none and stops the stick from "
                        "rewriting the boot option (LauncherOption). Nothing is erased; the installer on the stick stays.").pack(anchor="w", fill="x", pady=(6, 0))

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
            self.usb_tree.selection_remove(sel[0]); self.usb_msg.configure(text=f"{d['path']} can't be used: {d['reason']}."); return
        self.dev_var.set(sel[0])
        self.usb_msg.configure(text=f"Selected {d['path']}{' — ' + d['model'] if d['model'] != '—' else ''}, {d['size']/1e9:.1f} GB.")
        self.mark("usb", True)

    def fix_stick(self):
        d = self.disks.get(self.usb_tree.selection()[0]) if self.usb_tree.selection() else None
        if not d:
            messagebox.showinfo(APP, "Select the stick first (the one built earlier)."); return
        if not messagebox.askyesno(APP, f"Fix the OpenCore on {d['path']} ({d['model']})?\n\nOnly its OPENCORE partition's "
                                   "config.plist (backed up first) and OC/Drivers change; nothing is erased."):
            return
        self.run_steps("Fixing the stick's OpenCore", [as_root(["bash", os.path.join(self.tkit, "fix-stick.sh"), d["path"]])])

    # ================================================================= 7 build
    def _page_build(self, f):
        self.header(f, "Build", "Erases the stick, writes OpenCore + Apple's recovery to a 2 GB FAT32 partition and Apple's full "
                    "installer to the rest. Expect about 20 GB of downloads; an interrupted download resumes when you build again.")
        card = self.card(f)
        self.summary = tk.Label(card, text="", bg=self.c["panel"], fg=self.c["fg"], anchor="w", justify="left", font=self.f["base"])
        self.summary.pack(fill="x")
        pr = ttk.Frame(card, style="Panel.TFrame"); pr.pack(fill="x", pady=(12, 0))
        ttk.Label(pr, text="osxLOQ post-install", style="Panel.TLabel").pack(side="left")
        ttk.Entry(pr, textvariable=self.pi_var).pack(side="left", fill="x", expand=True, padx=8)
        ttk.Button(pr, text="Choose…", command=self.choose_postinstall).pack(side="left")
        ttk.Button(pr, text="Get from GitHub", command=self.get_postinstall).pack(side="left", padx=(6, 0))
        self.wrap_label(card, "Optional. Puts the osxLOQ Post-Install app on the stick: run in recovery after the install, it stages "
                        "the 780M + RTX 4060 drivers for the first boot and sets up the Realtek Wi-Fi.").pack(anchor="w", fill="x", pady=(4, 0))
        self.pi_var.trace_add("write", lambda *a: self.refresh_summary())
        row = ttk.Frame(card, style="Panel.TFrame"); row.pack(fill="x", pady=(12, 0))
        self.btn_build = ttk.Button(row, text="Erase stick and build", style="Danger.TButton", command=self.build)
        self.btn_build.pack(side="left")
        ttk.Button(row, text="Install steps", command=self.show_steps).pack(side="left", padx=8)
        self.force_row = ttk.Frame(card, style="Panel.TFrame")
        self.force_box = ttk.Checkbutton(self.force_row, text="Build even though the Stick EFI check failed (the stick may not "
                                         "start the installer)", variable=self.force_var, style="Panel.TCheckbutton",
                                         command=self.refresh_summary)
        self.force_box.pack(side="left")
        self.needed = tk.Label(row, text="", bg=self.c["panel"], fg=self.c["warn"], font=self.f["base"]); self.needed.pack(side="left", padx=8)
        pc = self.card(f, pady=(10, 0))
        self.stage = ttk.Label(pc, text="Not started", style="H2.TLabel"); self.stage.pack(anchor="w")
        self.bar = ttk.Progressbar(pc, style="Big.Horizontal.TProgressbar", mode="determinate", maximum=100); self.bar.pack(fill="x", pady=(8, 4))
        self.detail = ttk.Label(pc, text="", style="Mute.TLabel"); self.detail.pack(anchor="w")
        self.stages = ttk.Frame(pc, style="Panel.TFrame"); self.stages.pack(fill="x", pady=(8, 0))
        self.stage_lbls = {}
        for key, txt in (("check", "Check"), ("part", "Partition"), ("efi", "OpenCore"), ("rec", "Recovery"),
                         ("pkg", "Installer"), ("osx", "osxLOQ app"), ("done", "Done")):
            l = tk.Label(self.stages, text="○ " + txt, bg=self.c["panel"], fg=self.c["mute"], font=self.f["base"])
            l.pack(side="left", padx=(0, 16)); self.stage_lbls[key] = l

    def refresh_summary(self):
        if not self.efi_result and self.efi_var.get().strip():
            self.refresh_stick_efi()
        d = self.disks.get(self.dev_var.get())
        efi_bad = any(l == "bad" for l, _ in self.efi_result)
        lines = [f"macOS:          Tahoe {self.ver_var.get()}",
                 f"Stick EFI:     {self.efi_var.get().strip() or '— not set'}" + ("   ✗ not ready" if efi_bad else ""),
                 "USB stick:      " + (f"{d['path']}{' — ' + d['model'] if d['model'] != '—' else ''}, {d['size']/1e9:.1f} GB" if d else "— not selected"),
                 "Post-install:  " + (os.path.basename(self.pi_var.get().strip()) if self.pi_var.get().strip() else "— none (the stick works without it)")]
        self.summary.configure(text="\n".join(lines))
        problems = []
        if self.missing:
            problems.append("tools missing")
        if not self.efi_var.get().strip():
            problems.append("EFI folder")
        if efi_bad and not self.force_var.get():
            problems.append("EFI not ready (step 5)")
        if not d:
            problems.append("USB stick")
        pi = self.pi_var.get().strip()
        if pi and not os.path.isfile(pi):
            problems.append("post-install file not found")
        if efi_bad:
            self.force_row.pack(fill="x", pady=(8, 0))
        else:
            self.force_row.pack_forget(); self.force_var.set(False)
        self.btn_build.state(["disabled"] if problems or self.busy else ["!disabled"])
        self.needed.configure(text=("Still needed: " + ", ".join(problems)) if problems and not self.busy else "")

    def build(self):
        d = self.disks.get(self.dev_var.get())
        if not d or not self.confirm_erase(d):
            return
        cmd = ["bash", os.path.join(self.tkit, "make-tahoe-usb.sh"), d["path"], self.efi_var.get().strip(), self.ver_var.get().strip() or "26.6.2"]
        if self.pi_var.get().strip():
            cmd += ["--postinstall", os.path.abspath(self.pi_var.get().strip())]
        if self.force_var.get():
            cmd.append("--ignore-efi-check")
        if have("systemd-inhibit") and subprocess.run(["systemd-inhibit", "--list"], capture_output=True, env=child_env()).returncode == 0:
            cmd = ["systemd-inhibit", "--what=sleep:idle", "--who=osxLOQ Setup", "--why=Writing the macOS installer USB"] + cmd
        self.building = True; self.set_stage("check")
        self.bar.configure(mode="indeterminate"); self.bar.start(12)
        self.run_steps("Building the USB stick", [as_root(cmd)], done=self.build_done, stdin="ERASE\n")

    def confirm_erase(self, d):
        w = tk.Toplevel(self); w.title("Erase the USB stick?"); w.transient(self); w.resizable(False, False)
        w.configure(bg=self.c["panel"])
        fr = ttk.Frame(w, style="Panel.TFrame", padding=20); fr.pack(fill="both", expand=True)
        ttk.Label(fr, text="Everything on this stick will be erased", style="H2.TLabel").pack(anchor="w")
        ttk.Label(fr, text="   ".join(x for x in (d['path'], d['model'] if d['model'] != "—" else "", f"{d['size']/1e9:.1f} GB") if x),
                  style="Panel.TLabel", font=self.f["big"]).pack(anchor="w", pady=(10, 4))
        if d["mounts"]:
            ttk.Label(fr, text="Mounted now: " + ", ".join(d["mounts"]), style="Mute.TLabel").pack(anchor="w")
        ttk.Label(fr, text="Type ERASE to confirm:", style="Panel.TLabel").pack(anchor="w", pady=(14, 4))
        v = tk.StringVar(); e = ttk.Entry(fr, textvariable=v, width=20); e.pack(anchor="w"); e.focus_set()
        res = {"ok": False}
        row = ttk.Frame(fr, style="Panel.TFrame"); row.pack(fill="x", pady=(16, 0))
        go = ttk.Button(row, text="Erase and build", style="Danger.TButton", state="disabled", command=lambda: (res.update(ok=True), w.destroy()))
        go.pack(side="right")
        ttk.Button(row, text="Cancel", command=w.destroy).pack(side="right", padx=8)
        v.trace_add("write", lambda *a: go.state(["!disabled"] if v.get() == "ERASE" else ["disabled"]))
        w.bind("<Escape>", lambda e: w.destroy())
        w.update_idletasks()
        x = self.winfo_rootx() + (self.winfo_width() - w.winfo_reqwidth()) // 2
        y = self.winfo_rooty() + (self.winfo_height() - w.winfo_reqheight()) // 3
        w.geometry(f"+{max(x, 0)}+{max(y, 0)}")
        self.confirm_win = w; self._erase_var = v; self._erase_go = go   # (used by tests)
        w.wait_visibility(); w.grab_set(); self.wait_window(w)
        return res["ok"]

    def set_stage(self, key):
        order = list(self.stage_lbls); idx = order.index(key)
        for i, k in enumerate(order):
            txt = self.stage_lbls[k].cget("text")[2:]
            if i < idx or key == "done":
                self.stage_lbls[k].configure(text="✓ " + txt, fg=self.c["ok"])
            elif i == idx:
                self.stage_lbls[k].configure(text="● " + txt, fg=self.c["sel"])
            else:
                self.stage_lbls[k].configure(text="○ " + txt, fg=self.c["mute"])

    def on_line(self, line):
        """Map make-tahoe-usb.sh's output to stages and the progress bar; True when the line was a progress line."""
        if line.startswith("STICKJSON "):           # stick-update.sh --json: read by show_stick_result, not shown
            return True
        if not getattr(self, "building", False):
            return False
        s = line.strip()
        stages = {"== looking up": ("check", "Checking Apple's catalog"), "== is ": ("check", "Checking the EFI"),
                  "== partitioning": ("part", "Partitioning and formatting the stick"),
                  "== copying your OpenCore": ("efi", "Copying OpenCore"), "== EFI/BOOT": ("efi", "Copying OpenCore"),
                  "== downloading Apple's Tahoe recovery": ("rec", "Downloading Apple's recovery image (~1 GB)"),
                  "== osxLOQ post-install app": ("osx", "Copying the osxLOQ Post-Install app to the stick")}
        for prefix, (key, text) in stages.items():
            if s.startswith(prefix):
                self.set_stage(key); self.stage.configure(text=text)
                if key == "rec":
                    self.bar.stop(); self.bar.configure(mode="determinate", value=0)
        if s.startswith("== downloading the full"):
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
        self.building = False; self.bar.stop()
        if self.last_rc == 0:
            self.set_stage("done"); self.bar.configure(mode="determinate", value=100)
            self.stage.configure(text="✓ The USB stick is ready"); self.detail.configure(text="Boot the laptop from it and follow the install steps.")
            self.mark("build", True); self.show_steps()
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
        _, home = user_info()
        def done():
            path = next((l.strip() for l in reversed(self.capture) if l.strip().endswith(".tar.gz")), "")
            if self.last_rc == 0 and os.path.isfile(path):
                self.pi_var.set(path)
        self.run_steps("Downloading the osxLOQ post-install bundle",
                       [["bash", os.path.join(self.tkit, "get-postinstall.sh"), os.path.join(home, "Downloads")]], done=done)

    def show_steps(self):
        p = os.path.join(self.tkit, "INSTALL-FROM-RECOVERY.txt")
        w = tk.Toplevel(self); w.title("Installing macOS from the stick"); w.geometry(f"{int(780*self.k)}x{int(580*self.k)}")
        t = tk.Text(w, wrap="word", font=self.f["mono"], padx=14, pady=12, relief="flat", bg=self.c["panel"], fg=self.c["fg"],
                    selectbackground=self.c["textsel"])
        sb = ttk.Scrollbar(w, command=t.yview); t.configure(yscrollcommand=sb.set)
        sb.pack(side="right", fill="y"); t.pack(fill="both", expand=True)
        t.insert("1.0", open(p).read() if os.path.exists(p) else "INSTALL-FROM-RECOVERY.txt not found")
        t.configure(state="disabled")
        self.steps_win = w

    # ================================================================= update a built stick
    def _page_stickupd(self, f):
        self.header(f, "Update built stick", "Compares a stick you built earlier with this version's files (kexts, Realtek Wi-Fi kexts, "
                    "Partition Manager, the osxLOQ post-install folder) and brings what is older up to date. Nothing is erased: "
                    "the installer and Apple's recovery stay, and what gets replaced is saved on the stick first.")
        card = self.card(f)
        self.upd_tree = self.tree(card, [("dev", "Device", 110, False), ("model", "Model", 230, True), ("size", "Size", 90, False),
                                         ("tran", "Bus", 60, False), ("note", "", 190, False)], 4)
        self.upd_tree.pack(fill="x")
        self.upd_tree.bind("<<TreeviewSelect>>", self.pick_upd_disk)
        pr = ttk.Frame(card, style="Panel.TFrame"); pr.pack(fill="x", pady=(10, 0))
        ttk.Label(pr, text="osxLOQ post-install", style="Panel.TLabel").pack(side="left")
        ttk.Entry(pr, textvariable=self.pi_var).pack(side="left", fill="x", expand=True, padx=8)
        ttk.Button(pr, text="Choose…", command=self.choose_postinstall).pack(side="left")
        ttk.Button(pr, text="Get from GitHub", command=self.get_postinstall).pack(side="left", padx=(6, 0))
        row = ttk.Frame(card, style="Panel.TFrame"); row.pack(fill="x", pady=(10, 0))
        ttk.Button(row, text="Refresh", command=self.refresh_upd_disks).pack(side="left")
        self.btn_upd_check = ttk.Button(row, text="Check stick", command=self.check_stick); self.btn_upd_check.pack(side="left", padx=8)
        self.btn_upd_go = ttk.Button(row, text="Update stick", style="Accent.TButton", command=self.update_stick)
        self.btn_upd_go.pack(side="left"); self.btn_upd_go.state(["disabled"])
        self.upd_msg = ttk.Label(row, text="", style="Mute.TLabel"); self.upd_msg.pack(side="left", padx=12)
        res = self.card(f, fill="both", expand=True, pady=(10, 0))
        self.upd_res = self.tree(res, [("st", "", 40, False), ("group", "Part", 100, False), ("name", "Item", 170, False),
                                       ("stick", "On the stick", 170, False), ("build", "This build", 150, False),
                                       ("note", "", 330, True)], 10)
        self.upd_res.pack(fill="both", expand=True)
        self.upd_items = []; self.upd_dev = ""

    def refresh_upd_disks(self):
        t = self.upd_tree; t.delete(*t.get_children())
        self.disks = {d["path"]: d for d in list_disks()}
        for d in self.disks.values():
            t.insert("", "end", iid=d["path"], values=(d["path"], d["model"], f"{d['size']/1e9:.1f} GB", d["tran"],
                                                       d["reason"] or ("mounted: " + ", ".join(d["mounts"]) if d["mounts"] else "ready")),
                     tags=("dim" if d["reason"] else "ok",))
        if self.upd_dev in self.disks and not self.disks[self.upd_dev]["reason"]:
            t.selection_set(self.upd_dev)
        else:
            self.upd_dev = ""
        self.upd_msg.configure(text="Select the stick, then press Check stick." if not self.upd_dev else "")

    def pick_upd_disk(self, _=None):
        sel = self.upd_tree.selection()
        if not sel:
            return
        d = self.disks.get(sel[0])
        if d and d["reason"]:
            self.upd_tree.selection_remove(sel[0]); self.upd_msg.configure(text=f"{d['path']} can't be used: {d['reason']}."); return
        self.upd_dev = sel[0]; self.upd_items = []
        self.upd_res.delete(*self.upd_res.get_children()); self.btn_upd_go.state(["disabled"])
        self.upd_msg.configure(text=f"Selected {sel[0]}. Press Check stick.")

    def stick_cmd(self, mode, root):
        cmd = ["bash", os.path.join(self.tkit, "stick-update.sh"), mode, self.upd_dev, "--kit", self.ockit, "--json"]
        pi = self.pi_var.get().strip()
        if pi and os.path.isfile(pi):
            cmd += ["--postinstall", pi]
        return as_root(cmd) if root else cmd

    def check_stick(self, root=None):
        if not self.upd_dev:
            messagebox.showinfo(APP, "Select the stick first (the one built earlier)."); return
        d = self.disks.get(self.upd_dev) or {}
        if root is None:
            root = not d.get("mounts")           # partitions the desktop already mounted can be read without a password
        def done():
            if self.last_rc != 0 and not root and any("run with sudo" in l or "not mounted" in l for l in self.capture):
                self.after(50, lambda: self.check_stick(True)); return
            self.show_stick_result()
        self.run_steps("Checking the stick", [self.stick_cmd("check", root)], done=done)

    def show_stick_result(self, updated=False):
        line = next((l for l in reversed(self.capture) if l.startswith("STICKJSON ")), "")
        try:
            items = json.loads(line[len("STICKJSON "):])
        except ValueError:
            items = []
        self.upd_items = items
        t = self.upd_res; t.delete(*t.get_children())
        look = {"ok": ("✓", "ok"), "newer": ("✓", "ok"), "old": ("!", "warn"), "missing": ("!", "warn"), "bad": ("✗", "bad"), "skip": ("·", "dim")}
        for i in items:
            mark, tag = look.get(i["status"], ("?", ""))
            build = i["build"] if i["status"] in ("old", "missing") else ""
            t.insert("", "end", values=(mark, i["group"], i["name"], i["stick"], ("→ " + build) if build else "", i["note"]), tags=(tag,))
        todo = [i for i in items if i["status"] in ("old", "missing") or (i["status"] == "bad" and i["kind"])]
        if not items:
            last = next((l.strip() for l in reversed(self.capture) if l.strip().startswith("✗")), "")
            self.upd_msg.configure(text=last or "Could not check the stick: see Output.", foreground=self.c["bad"])
        elif todo:
            self.upd_msg.configure(text=f"{len(todo)} item(s) can be updated.", foreground=self.c["warn"])
        else:
            self.upd_msg.configure(text="✓ The stick is up to date.", foreground=self.c["ok"])
        self.btn_upd_go.state(["!disabled"] if todo else ["disabled"])

    def update_stick(self):
        todo = [i for i in self.upd_items if i["status"] in ("old", "missing") or (i["status"] == "bad" and i["kind"])]
        if not self.upd_dev or not todo:
            return
        d = self.disks.get(self.upd_dev, {})
        names = "\n".join("   " + i["name"] + (f": {i['stick']} → {i['build']}" if i["build"] else "") for i in todo[:14])
        if not messagebox.askyesno(APP, f"Update {self.upd_dev} ({d.get('model', '')})?\n\n{names}\n\nWhat gets replaced is saved on the stick "
                                   "first (EFI/osxloq-update-backup-*.tar.gz). Nothing is erased; the installer stays."):
            return
        def done():
            self.show_stick_result(updated=True)
        self.run_steps("Updating the stick", [self.stick_cmd("update", True)], done=done)

    # ================================================================= restore
    def _page_restore(self, f):
        self.header(f, "Restore EFI backup", "Every OpenCore install saves the whole EFI folder first. Choose one to put it back "
                    "exactly as it was (the current OC folder is replaced).")
        card = self.card(f, fill="both", expand=True)
        self.bk = ttk.Treeview(card, columns=("file", "size", "date"), show="headings", height=8, selectmode="browse")
        for col, w, t in (("file", 420, "Backup"), ("size", 90, "Size"), ("date", 170, "Saved")):
            self.bk.heading(col, text=t, anchor="w"); self.bk.column(col, width=int(w*self.k), anchor="w")
        self.bk.pack(fill="both", expand=True)
        row = ttk.Frame(card, style="Panel.TFrame"); row.pack(fill="x", pady=(12, 0))
        ttk.Button(row, text="Restore selected", style="Danger.TButton", command=self.restore).pack(side="left")
        ttk.Button(row, text="Refresh", command=self.refresh_backups).pack(side="left", padx=8)

    def refresh_backups(self):
        _, home = user_info()
        self.bk.delete(*self.bk.get_children())
        for p in sorted(glob.glob(os.path.join(home, "EFI-backup-*.tar.gz")), reverse=True):
            st = os.stat(p)
            self.bk.insert("", "end", iid=p, values=(os.path.basename(p), f"{st.st_size/1e6:.1f} MB",
                                                     time.strftime("%Y-%m-%d %H:%M", time.localtime(st.st_mtime))))

    def restore(self):
        sel = self.bk.selection(); efi = self.efi_var.get().strip()
        if not sel:
            messagebox.showinfo(APP, "Select a backup first."); return
        if not efi:
            messagebox.showwarning(APP, "Set the EFI folder on the OpenCore page first."); return
        if not messagebox.askyesno(APP, f"Replace {efi}/OC with the contents of\n{os.path.basename(sel[0])}?", icon="warning"):
            return
        script = ('set -e; efi="$1"; bk="$2"; parent=$(dirname "$efi"); name=$(basename "$efi"); '
                  'top=$(tar -tzf "$bk" | head -1 | cut -d/ -f1); '
                  '[ "$top" = "$name" ] || { echo "✗ backup holds $top/, expected $name/"; exit 1; }; '
                  'rm -rf "$efi/OC"; tar -xzf "$bk" -C "$parent"; echo "✓ restored $efi from $(basename "$bk")"')
        self.run_steps("Restoring", [as_root(["bash", "-c", script, "restore", efi, sel[0]])],
                       done=lambda: (setattr(self, "efi_result", []), self.forget_efi_copy(efi)))

    # ================================================================= updates
    def _page_updates(self, f):
        self.header(f, "Updates", "New versions of osxLOQ Setup, from GitHub. The download is checked against the SHA-256 "
                    "the release publishes, installed for your user, and the app restarts.")
        card = self.card(f)
        row = ttk.Frame(card, style="Panel.TFrame"); row.pack(fill="x")
        ttk.Label(row, text="osxLOQ Setup", style="H2.TLabel").pack(side="left")
        self.app_lab = ttk.Label(row, text=f"v{VERSION}", style="Mute.TLabel"); self.app_lab.pack(side="left", padx=12)
        self.btn_appupd = ttk.Button(row, text="Update…", style="Accent.TButton", command=self.update_app)
        self.btn_appupd.pack(side="right"); self.btn_appupd.state(["disabled"])
        ttk.Button(row, text="Check now", command=lambda: self.check_app(quiet=False)).pack(side="right", padx=8)
        ttk.Checkbutton(card, text="Check for a new version when the app starts", variable=self.autocheck_var,
                        command=self.save_autocheck).pack(anchor="w", pady=(8, 0))

        card = self.card(f, fill="both", expand=True, pady=(10, 0))
        row = ttk.Frame(card, style="Panel.TFrame"); row.pack(fill="x")
        self.notes_title = ttk.Label(row, text="What's new", style="H2.TLabel"); self.notes_title.pack(side="left")
        ttk.Button(row, text="Release page", command=self.open_release).pack(side="right")
        self.notes = tk.Text(card, height=8, wrap="word", font=self.f["small"], bg=self.c["logbg"], fg=self.c["logfg"],
                             relief="flat", padx=10, pady=8)
        self.notes.pack(fill="both", expand=True, pady=(8, 0))
        self.notes.insert("1.0", "Checking…"); self.notes.configure(state="disabled")
        self.wrap_label(card, "Kexts, the graphics driver (nullarc and NullMoth), the Realtek Wi-Fi driver and the "
                              "Partition Manager are kept up to date on GitHub: a weekly workflow brings in their new "
                              "releases, runs osxLOQ's tests and publishes a new osxLOQ Setup with them. Updating the app "
                              "is how they reach you; the OpenCore step then puts the new kexts in your EFI, and the "
                              "post-install bundle for the stick comes with the same release.").pack(anchor="w", fill="x", pady=(8, 0))

    def show_updates(self):
        if self.app_info is None and "app" not in self.bg_busy:
            self.check_app(quiet=True, announce=False)

    def bg(self, key, fn, done):
        """Run fn() in a thread (network); done(result or the exception) runs in the window's thread."""
        if key in self.bg_busy:
            return
        self.bg_busy.add(key)
        def work():
            try:
                res = fn()
            except Exception as e:             # UpdateError, or anything unexpected: shown, never raised in a thread
                res = e
            self.q.put(("call", (lambda r: (self.bg_busy.discard(key), done(r)), res)))
        threading.Thread(target=work, daemon=True).start()

    def say(self, text):
        self.q.put(("line", text))

    def save_autocheck(self):
        self.settings["check_on_start"] = bool(self.autocheck_var.get())
        self.write_settings()

    def write_settings(self):
        u = desktop_account()
        try:
            updates.save_settings(config_home(), self.settings, owner=(u.pw_uid, u.pw_gid))
        except OSError as e:
            self.say(f"! could not save settings: {e}")

    # ----- the app
    def check_app(self, quiet=False, announce=True):
        if not quiet:
            self.status.configure(text="Checking for a new osxLOQ Setup…", foreground=self.c["sel"])
        self.bg("app", lambda: updates.check_app(VERSION), lambda r: self.app_checked(r, quiet, announce))

    def app_checked(self, r, quiet, announce):
        if isinstance(r, Exception):
            self.app_lab.configure(text=f"v{VERSION} · couldn't check")      # the page says why; startup stays silent
            self.notes_title.configure(text="Update check")
            self.notes.configure(state="normal"); self.notes.delete("1.0", "end"); self.notes.insert("1.0", str(r))
            self.notes.configure(state="disabled")
            if not quiet:
                self.say(f"✗ update check: {r}"); self.status.configure(text="Update check failed", foreground=self.c["bad"])
            return                              # the check at startup stays silent when offline
        self.app_info = r
        if not r.get("latest"):
            self.app_lab.configure(text=f"v{VERSION} · no releases published yet")
        elif r["newer"]:
            self.app_lab.configure(text=f"v{VERSION} · v{r['latest']} is available")
            self.ver_label.configure(text=f"v{VERSION}  ·  v{r['latest']} available\n" + self.ver_label.cget("text").split("\n", 1)[1],
                                     fg=self.c["sel"])
        else:
            self.app_lab.configure(text=f"v{VERSION} · the latest")
        self.btn_appupd.state(["!disabled"] if r.get("newer") else ["disabled"])
        rel = r.get("latest")
        self.notes_title.configure(text=f"What's new in v{rel}" if rel else "What's new")
        self.notes.configure(state="normal"); self.notes.delete("1.0", "end")
        self.notes.insert("1.0", (r.get("notes") or "No release notes.") if rel else "No osxLOQ Setup release has been published yet.")
        self.notes.configure(state="disabled")
        if not quiet:
            self.status.configure(text="Update check done", foreground=self.c["ok"])
            self.say(f"! osxLOQ Setup v{r['latest']} is available (you have v{VERSION})" if r.get("newer")
                     else f"✓ osxLOQ Setup v{VERSION} is the latest" if r.get("latest") else "! no osxLOQ Setup release published yet")
        if r.get("newer") and announce and (not quiet or self.settings.get("skip_version") != r["latest"]):
            self.offer_update(r)

    def offer_update(self, r):
        d = tk.Toplevel(self); d.title(APP); d.transient(self); d.configure(bg=self.c["bg"])
        fr = ttk.Frame(d, padding=18); fr.pack(fill="both", expand=True)
        ttk.Label(fr, text=f"osxLOQ Setup v{r['latest']} is available", style="H2.TLabel").pack(anchor="w")
        ttk.Label(fr, text=f"You have v{VERSION}. The update is downloaded from GitHub, checked against its published "
                           "SHA-256 and installed for your user; the app then restarts.", style="Mute.TLabel",
                  wraplength=int(460*self.k), justify="left").pack(anchor="w", pady=(4, 8))
        notes = re.sub(r"\n{3,}", "\n\n", r.get("notes") or "").strip()
        if notes:
            t = tk.Text(fr, height=9, width=64, wrap="word", font=self.f["small"], bg=self.c["logbg"], fg=self.c["logfg"],
                        relief="flat", padx=8, pady=6)
            t.insert("1.0", notes); t.configure(state="disabled"); t.pack(fill="both", expand=True)
        row = ttk.Frame(fr); row.pack(fill="x", pady=(12, 0))
        def act(what):
            d.destroy()
            if what == "update":
                self.update_app()
            elif what == "skip":
                self.settings["skip_version"] = r["latest"]; self.write_settings()
        ttk.Button(row, text="Update now", style="Accent.TButton", command=lambda: act("update")).pack(side="right")
        ttk.Button(row, text="Later", command=lambda: act("later")).pack(side="right", padx=8)
        ttk.Button(row, text="Skip this version", command=lambda: act("skip")).pack(side="left")
        d.bind("<Escape>", lambda e: act("later"))
        self.offer_dialog = d

    def update_app(self):
        r = self.app_info
        if not r or not r.get("newer") or self.busy:
            return
        work = tempfile.mkdtemp(prefix="osxloq-update-")
        self.status.configure(text=f"Downloading osxLOQ Setup v{r['latest']}…", foreground=self.c["sel"])
        self.say(f"$ download osxLOQ Setup v{r['latest']} ({r['asset']['name'] if r.get('asset') else '?'})")
        self.bg("appdl", lambda: updates.fetch_app(r, work), lambda res: self.app_fetched(res, r, work))

    def app_fetched(self, res, r, work):
        if isinstance(res, Exception):
            shutil.rmtree(work, ignore_errors=True)
            self.say(f"✗ {res}"); self.status.configure(text="Update failed", foreground=self.c["bad"]); return
        self.say(f"✓ v{r['latest']} downloaded; SHA-256 matches the release")
        cmd = ["bash", os.path.join(res, "install.sh")]
        acct = desktop_account(); user, home = acct.pw_name, acct.pw_dir
        if os.geteuid() == 0 and acct.pw_uid != 0:      # started with sudo: install for the user, as the user
            os.chown(work, acct.pw_uid, acct.pw_gid)
            for root, ds, fs in os.walk(work):
                for x in ds + fs:
                    os.lchown(os.path.join(root, x), acct.pw_uid, acct.pw_gid)
            cmd = ["runuser", "-u", user, "--", "env", f"HOME={home}"] + cmd
        def done():
            shutil.rmtree(work, ignore_errors=True)
            if self.last_rc != 0:
                return
            new = os.path.join(home, ".local", "bin", "osxloq-setup")
            if os.path.isfile(new) and messagebox.askyesno(APP, f"osxLOQ Setup v{r['latest']} is installed. Restart it now?"):
                self.cleanup(); self.destroy()
                os.execv(new, [new])
        self.run_steps(f"Installing v{r['latest']}", [cmd], done=done)

    def open_release(self):
        url = (self.app_info or {}).get("url") or "https://github.com/Howarddj/osxLOQ/releases"
        acct = desktop_account()
        cmd = ["xdg-open", url]
        if os.geteuid() == 0 and acct.pw_uid != 0:
            cmd = ["runuser", "-u", acct.pw_name, "--"] + cmd
        try:
            subprocess.Popen(cmd, env=child_env(), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except OSError:
            self.say(f"! open {url} in your browser")

    # ================================================================= running commands
    def run_steps(self, title, cmds, done=None, stdin=None):
        if self.busy:
            return
        self.busy = True; self.last_rc = None; self.capture = []
        self.status.configure(text=title + "…", foreground=self.c["sel"])
        self.prog.pack(side="left", padx=10); self.prog.start(12)
        if hasattr(self, "btn_build"):
            self.btn_build.state(["disabled"])
        threading.Thread(target=self._worker, args=(title, cmds, done, stdin), daemon=True).start()

    def _worker(self, title, cmds, done, stdin):
        rc = 0
        for cmd in cmds:
            shown = cmd[cmd.index("bash") + 1:] if "bash" in cmd else cmd
            self.q.put(("cmd", "$ " + " ".join(c if " " not in c else repr(c) for c in shown) + "\n"))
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
                    parts = re.split(rb"(\r|\n)", buf); buf = parts.pop()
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
                if kind == "call":            # a function run by self.bg() finished: its callback runs here
                    cb, res = val
                    cb(res)
                    continue
                if kind == "done":
                    title, rc, done = val
                    self.busy = False; self.last_rc = rc
                    self.prog.stop(); self.prog.pack_forget()
                    self.status.configure(text=f"{title}: {'done' if rc == 0 else f'failed (exit {rc})'}",
                                          foreground=self.c["ok"] if rc == 0 else self.c["bad"])
                    if done:
                        done()
                    self.refresh_summary()
                    continue
                if kind == "progress":
                    if val.strip():
                        self.on_line(val); self.status.configure(text=val.strip()[:90])
                    continue
                if kind == "line":
                    if re.search(r"Type ERASE to continue:", val):
                        val = re.sub(r".*Type ERASE to continue:\s*", "✓ erase confirmed in the app", val)
                    if "Next: sudo ./install-into-efi.sh" in val:
                        val = "✓ Done. Next: open “OpenCore”."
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
        self.status.configure(text="Output copied", foreground=self.c["mute"])

    def open_path(self, p):
        os.makedirs(p, exist_ok=True)
        if have("xdg-open"):
            subprocess.Popen(["xdg-open", p], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=child_env())

    def cleanup(self):
        for d in self.snap.values():
            shutil.rmtree(d, ignore_errors=True)

    def on_close(self):
        if self.busy and not messagebox.askyesno(APP, "A step is still running (the stick may be half-written). Quit anyway?\n\n"
                                                 "A stick can be built again; downloads resume where they stopped."):
            return
        self.cleanup(); self.destroy()


def main():
    if "--version" in sys.argv:
        print(VERSION); return
    if "--appearance" in sys.argv:     # what systheme reads from the desktop
        a = systheme.read_appearance(); c = systheme.palette(a)
        print(f"{'dark' if a['dark'] else 'light'}, accent {c['sel']}, font {a['font']}, mono {a['mono']} ({', '.join(a['source'])})"); return
    if "--check-python" in sys.argv:   # what the kits' scripts will see: the system python3 reading a plist
        r = subprocess.run(["python3", "-c", "import plistlib, pyexpat; print('python3 OK, expat', pyexpat.EXPAT_VERSION)"],
                           capture_output=True, text=True, env=child_env())
        print((r.stdout + r.stderr).strip()); sys.exit(r.returncode)
    if "--check-updates" in sys.argv:  # the app's update check, without the window
        try:
            a = updates.check_app(VERSION)
        except updates.UpdateError as e:
            print(f"✗ {e}"); sys.exit(1)
        print(f"! osxLOQ Setup v{a['latest']} is available (you have v{VERSION}): {a.get('url')}" if a["newer"]
              else f"✓ osxLOQ Setup v{VERSION} is the latest" if a["latest"] else "! no osxLOQ Setup release published yet")
        sys.exit(0)
    if "--check-efi" in sys.argv:      # the Stick EFI check, without the window
        i = sys.argv.index("--check-efi")
        efi = sys.argv[i + 1] if len(sys.argv) > i + 1 else guess_efi()[0]
        mod = load_check_efi(os.path.join(kit_dir(), "tahoe", "check_efi.py"))
        view = efi
        if efi and root_only(efi) and os.geteuid() != 0:   # read it through pkexec, as the window does
            view = tempfile.mkdtemp(prefix="osxloq-efi-")
            r = subprocess.run(as_root(["bash", os.path.join(kit_dir(), "tahoe", "read-efi.sh"), efi, view, user_info()[0]]),
                               env=child_env())
            if r.returncode != 0:
                shutil.rmtree(view, ignore_errors=True); print(f"✗ could not read {efi} (root-only)"); sys.exit(1)
        res = mod.check(view)
        if view != efi:
            shutil.rmtree(view, ignore_errors=True); res.insert(0, ("ok", f"{efi} is root-only: read with your password"))
        for lvl, msg in res:
            print({"ok": "✓", "warn": "!", "bad": "✗"}[lvl], msg)
        sys.exit(1 if any(l == "bad" for l, _ in res) else 0)
    App().mainloop()


if __name__ == "__main__":
    main()
