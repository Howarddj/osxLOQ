#!/usr/bin/env python3
"""OpenCore Setup for the Ryzen 7 7840HS / Radeon 780M (macOS Tahoe + nullarc) — Arch Linux GUI.

A front end for the opencore-7840hs-kit scripts (bundled inside this executable):
  1. System    — checks packages, CPU, GPU, Wi-Fi and finds the EFI partition
  2. ACPI      — dumps this laptop's ACPI tables, generates and compiles the SSDTs
  3. Install   — previews, then copies kexts + SSDTs into the EFI and updates config.plist
  4. Restore   — puts a previous EFI backup back
Steps that need root run through pkexec (the normal polkit password prompt).
"""
import glob, os, pwd, queue, re, shutil, subprocess, sys, threading, time
import tkinter as tk
from tkinter import ttk, filedialog, messagebox

APP = "OpenCore Setup — Ryzen 7840HS"
VERSION = "1.1.0"
KIT_NAME = f"kit-{VERSION}"
PKGS = {  # command -> Arch package
    "python3": "python", "iasl": "acpica", "lspci": "pciutils", "pkexec": "polkit",
    "tar": "tar", "findmnt": "util-linux", "curl": "curl", "unzip": "unzip",
}

# ---------------------------------------------------------------------------------- helpers

def bundled(*p):
    base = getattr(sys, "_MEIPASS", os.path.dirname(os.path.abspath(__file__)))
    return os.path.join(base, *p)


def user_info():
    uid = int(os.environ.get("PKEXEC_UID", os.getuid()))
    pw = pwd.getpwuid(uid)
    return pw.pw_name, pw.pw_dir


def kit_dir():
    """Copy the bundled kit to a persistent folder, refreshing every file that differs from the bundled copy.
    Files the kit makes itself (acpi/out, acpi/dump, wifi/cache, wifi/kexts) are not in the bundle and are kept."""
    _, home = user_info()
    dest = os.path.join(os.environ.get("XDG_DATA_HOME", os.path.join(home, ".local", "share")),
                        "opencore-7840hs", KIT_NAME)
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
# libssl, libz…); every program started from here would load those instead of Arch's. The system python3 then
# cannot import pyexpat for plistlib ("undefined symbol: XML_GetCurrentByteIndex64"), which breaks update_config.py.
_LIB_VARS = ("LD_LIBRARY_PATH", "LD_PRELOAD", "PYTHONHOME", "PYTHONPATH", "TCL_LIBRARY", "TK_LIBRARY")


def child_env():
    e = dict(os.environ)
    for k in _LIB_VARS:
        e.pop(k, None); e.pop(k + "_ORIG", None)
    return e


# PCI IDs (vendor 10ec) AirPort_RTW89 0.7.1 drives: the kit's update_config.py RTW89_IDS
RTW89_RE = r"\[10ec:(b851|8852|a85a|b852|b85b|b520|c852|8922|892b|892d|882d|895d)\]"


def have(cmd):
    return shutil.which(cmd) is not None


def run(cmd, timeout=10):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=child_env()).stdout
    except Exception:
        return ""


def as_root(cmd):
    """Prefix a command so it runs as root: directly if we already are, else via pkexec."""
    user, _ = user_info()
    envs = ["env", f"SUDO_USER={user}"]
    for k in ("ACPI_TABLES",):  # test hooks only
        if os.environ.get(k):
            envs.append(f"{k}={os.environ[k]}")
    if os.geteuid() == 0:
        return envs + cmd
    return ["pkexec"] + envs + cmd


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
    order = []
    bc = run(["bootctl", "--print-esp-path"]).strip() if have("bootctl") else ""
    for m in [bc, "/efi", "/boot", "/boot/efi"] + mounts:
        if m and m in mounts and m not in order:
            order.append(m)
    return order


def ci(folder, name):
    try:
        for e in os.listdir(folder):
            if e.lower() == name.lower():
                return os.path.join(folder, e)
    except OSError:
        pass
    return None


def guess_efi():
    """Return (efi_path, note). Works without root when the ESP is world-readable."""
    for esp in find_esps():
        e = ci(esp, "EFI")
        if e is None:
            try:
                os.listdir(esp)
            except PermissionError:
                return os.path.join(esp, "EFI"), f"{esp} is root-only; OC/ will be checked during install"
            continue
        oc = ci(e, "OC")
        if oc and ci(oc, "OpenCore.efi"):
            return e, "OpenCore found"
    return "", "no EFI/OC found on a mounted ESP — choose the folder"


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
        self.geometry(f"{int(980*self.k)}x{int(700*self.k)}")
        self.minsize(int(820*self.k), int(600*self.k))
        self.q = queue.Queue()
        self.busy = False
        self.kit = kit_dir()
        self.model, self.cores = cpu_info()
        self._style()
        self._build()
        self.after(80, self._pump)
        self.after(150, self.refresh_system)

    # ----- look & feel
    def _scale(self):
        dpi = None
        xr = run(["xrdb", "-query"]) if have("xrdb") else ""
        m = re.search(r"Xft\.dpi:\s*(\d+)", xr)
        if m:
            dpi = int(m.group(1))
        if os.environ.get("GDK_SCALE", "").isdigit():
            dpi = max(dpi or 96, 96 * int(os.environ["GDK_SCALE"]))
        self.k = max(1.0, (dpi or 96) / 96)
        self.tk.call("tk", "scaling", 1.333 * self.k)

    def _style(self):
        s = ttk.Style(self)
        s.theme_use("clam")
        self.c = dict(bg="#f6f7f9", panel="#ffffff", side="#20242b", sidefg="#c9ced6", sel="#2f6fed",
                      fg="#1d2128", mute="#5d6673", ok="#1f8a4c", warn="#b26a00", bad="#c0392b", line="#dfe3e8")
        c = self.c
        base = ("Inter", 10) if "Inter" in self.tk.call("font", "families") else ("TkDefaultFont", 10)
        self.f = dict(base=base, h1=(base[0], 15, "bold"), h2=(base[0], 11, "bold"), mono=("TkFixedFont", 9),
                      side=(base[0], 11))
        self.configure(bg=c["bg"])
        s.configure(".", background=c["bg"], foreground=c["fg"], font=base)
        s.configure("Panel.TFrame", background=c["panel"])
        s.configure("Panel.TLabel", background=c["panel"])
        s.configure("Mute.TLabel", background=c["panel"], foreground=c["mute"])
        s.configure("H1.TLabel", background=c["bg"], font=self.f["h1"])
        s.configure("Sub.TLabel", background=c["bg"], foreground=c["mute"])
        s.configure("H2.TLabel", background=c["panel"], font=self.f["h2"])
        s.configure("TButton", padding=(12, 6))
        s.configure("Accent.TButton", background=c["sel"], foreground="white", bordercolor=c["sel"])
        s.map("Accent.TButton", background=[("disabled", "#9db7ee"), ("active", "#245ad0")])
        s.configure("Danger.TButton", foreground=c["bad"])
        s.configure("TCheckbutton", background=c["panel"])
        s.configure("Panel.TCheckbutton", background=c["panel"])
        s.configure("Treeview", rowheight=int(26*self.k), fieldbackground=c["panel"], background=c["panel"])
        s.configure("Treeview.Heading", font=(base[0], 10, "bold"))
        s.configure("Horizontal.TProgressbar", background=c["sel"])

    # ----- layout
    def _build(self):
        c = self.c
        side = tk.Frame(self, bg=c["side"], width=int(210*self.k))
        side.pack(side="left", fill="y"); side.pack_propagate(False)
        tk.Label(side, text="OpenCore Setup", bg=c["side"], fg="white", font=self.f["h2"],
                 anchor="w").pack(fill="x", padx=18, pady=(20, 2))
        tk.Label(side, text="Ryzen 7 7840HS\nRadeon 780M\nmacOS Tahoe + nullarc", bg=c["side"], fg=c["sidefg"],
                 justify="left", anchor="w", font=(self.f["base"][0], 9)).pack(fill="x", padx=18, pady=(0, 18))
        self.nav = {}
        self.state_mark = {}
        for key, label in (("system", "1  System check"), ("acpi", "2  ACPI tables"),
                           ("install", "3  Install to EFI"), ("restore", "    Restore backup")):
            b = tk.Label(side, text=label, bg=c["side"], fg=c["sidefg"], anchor="w", font=self.f["side"],
                         padx=18, pady=9, cursor="hand2")
            b.pack(fill="x")
            b.bind("<Button-1>", lambda e, k=key: self.show(k))
            self.nav[key] = b
        tk.Label(side, text=f"v{VERSION}\nkit: {self.kit.replace(user_info()[1], '~')}", bg=c["side"], fg="#7c8592", justify="left",
                 wraplength=int(180*self.k), anchor="w", font=(self.f["base"][0], 8)).pack(side="bottom", fill="x", padx=18, pady=14)

        main = ttk.Frame(self, padding=(22, 18, 22, 10))
        main.pack(side="left", fill="both", expand=True)
        self.pages_host = ttk.Frame(main)
        self.pages_host.pack(fill="both", expand=True)

        # log panel
        logbar = ttk.Frame(main)
        logbar.pack(fill="x", pady=(10, 2))
        ttk.Label(logbar, text="Output", font=self.f["h2"]).pack(side="left")
        self.status = ttk.Label(logbar, text="Ready", foreground=c["mute"])
        self.status.pack(side="left", padx=12)
        ttk.Button(logbar, text="Copy", command=self.copy_log).pack(side="right")
        ttk.Button(logbar, text="Clear", command=lambda: self.log.delete("1.0", "end")).pack(side="right", padx=6)
        self.prog = ttk.Progressbar(logbar, mode="indeterminate", length=int(140*self.k))
        lf = tk.Frame(main, bg=c["line"], bd=0)
        lf.pack(fill="both", expand=False)
        self.log = tk.Text(lf, height=11, wrap="word", font=self.f["mono"], bg="#14171c", fg="#d7dde5",
                           insertbackground="white", relief="flat", padx=10, pady=8)
        sb = ttk.Scrollbar(lf, command=self.log.yview)
        self.log.configure(yscrollcommand=sb.set)
        sb.pack(side="right", fill="y"); self.log.pack(fill="both", expand=True)
        for tag, col in (("ok", "#5fd38d"), ("warn", "#f0b84a"), ("bad", "#ff6b6b"), ("cmd", "#8ab4ff")):
            self.log.tag_configure(tag, foreground=col)

        self.pages = {k: self._page(k) for k in ("system", "acpi", "install", "restore")}
        self.show("system")

    def _page(self, key):
        f = ttk.Frame(self.pages_host)
        getattr(self, f"_page_{key}")(f)
        return f

    def header(self, parent, title, sub):
        ttk.Label(parent, text=title, style="H1.TLabel").pack(anchor="w")
        ttk.Label(parent, text=sub, style="Sub.TLabel", wraplength=int(700*self.k), justify="left").pack(anchor="w", pady=(2, 12))

    def card(self, parent, **pack):
        outer = tk.Frame(parent, bg=self.c["line"])
        outer.pack(fill=pack.pop("fill", "x"), expand=pack.pop("expand", False), **pack)
        inner = ttk.Frame(outer, style="Panel.TFrame", padding=14)
        inner.pack(fill="both", expand=True, padx=1, pady=1)
        return inner

    def show(self, key):
        for k, p in self.pages.items():
            p.pack_forget()
        self.pages[key].pack(fill="both", expand=True)
        for k, b in self.nav.items():
            b.configure(bg=self.c["sel"] if k == key else self.c["side"], fg="white" if k == key else self.c["sidefg"])
        if key == "acpi":
            self.refresh_acpi()
        if key == "restore":
            self.refresh_backups()

    # ----- page: system
    def _page_system(self, f):
        self.header(f, "System check", "What this laptop has, and what the kit needs. Nothing is changed here.")
        card = self.card(f, fill="both", expand=True)
        cols = ("item", "value", "state")
        self.sys_tree = ttk.Treeview(card, columns=cols, show="headings", height=9)
        for col, w, t in (("item", 120, "Check"), ("value", 420, "Found"), ("state", 90, "Status")):
            self.sys_tree.heading(col, text=t, anchor="w")
            self.sys_tree.column(col, width=int(w*self.k), minwidth=int(min(w, 90)*self.k), anchor="w",
                                 stretch=(col == "value"))
        for tag, col in (("ok", self.c["ok"]), ("warn", self.c["warn"]), ("bad", self.c["bad"])):
            self.sys_tree.tag_configure(tag, foreground=col)
        self.sys_tree.pack(fill="both", expand=True)
        row = ttk.Frame(card, style="Panel.TFrame")
        row.pack(fill="x", pady=(12, 0))
        self.btn_deps = ttk.Button(row, text="Install missing packages", style="Accent.TButton", command=self.install_deps)
        self.btn_deps.pack(side="left")
        ttk.Button(row, text="Re-check", command=self.refresh_system).pack(side="left", padx=8)
        ttk.Button(row, text="Next: ACPI →", command=lambda: self.show("acpi")).pack(side="right")

    def refresh_system(self):
        t = self.sys_tree
        t.delete(*t.get_children())
        missing = sorted({p for cmd, p in PKGS.items() if not have(cmd)})
        self.missing = missing
        t.insert("", "end", values=("Arch Linux", "pacman found" if have("pacman") else "pacman not found — package install disabled",
                                     "OK" if have("pacman") else "Warning"), tags=("ok" if have("pacman") else "warn",))
        t.insert("", "end", values=("Packages", "all present" if not missing else "missing: " + " ".join(missing),
                                     "OK" if not missing else "Missing"), tags=("ok" if not missing else "bad",))
        good_cpu = "7840HS" in self.model or "7840" in self.model
        t.insert("", "end", values=("CPU", f"{self.model} — {self.cores or '?'} physical cores",
                                     "OK" if good_cpu else "Check"), tags=("ok" if good_cpu else "warn",))
        pci = pci_lines()
        gpu = next((l for l in pci if re.search(r"\[1002:(15bf|1900|15c8|164e)\]", l)), None)
        t.insert("", "end", values=("GPU", (gpu.split(": ", 1)[-1] if gpu else ("lspci missing" if not pci else "no Radeon 780M/760M/740M found")),
                                     "OK" if gpu else "Check"), tags=("ok" if gpu else "warn",))
        wifi = [l for l in pci if "Network controller" in l]
        intel = any("[8086:" in l for l in wifi)
        rtw = any(re.search(RTW89_RE, l, re.I) for l in wifi)
        wtxt = "; ".join(l.split(": ", 1)[-1] for l in wifi) or ("lspci missing" if not pci else "none found")
        note = ("  → itlwm" if intel else "  → AirPort_RTW89 (preview driver)" if rtw
                else "" if not wifi else "  → no macOS driver; use USB/Intel card")
        t.insert("", "end", values=("Wi-Fi", wtxt + note, "OK" if intel or rtw else "No macOS"),
                 tags=("ok" if intel or rtw else "warn",))
        efi, note = guess_efi()
        if not self.efi_var.get():
            self.efi_var.set(efi)
        t.insert("", "end", values=("OpenCore EFI", f"{efi or '—'}  ({note})", "OK" if note == "OpenCore found" else "Check"),
                 tags=("ok" if note == "OpenCore found" else "warn",))
        sb = run(["mokutil", "--sb-state"]) if have("mokutil") else ""
        if sb:
            on = "enabled" in sb.lower()
            t.insert("", "end", values=("Secure Boot", sb.strip(), "Turn off" if on else "OK"), tags=("bad" if on else "ok",))
        if self.cores and not self.cores_var.get():
            self.cores_var.set(self.cores)
        self.btn_deps.state(["!disabled"] if missing and have("pacman") else ["disabled"])
        self.mark("system", not missing)

    def install_deps(self):
        if not self.missing:
            return
        self.run_steps("Installing packages", [as_root(["pacman", "-S", "--needed", "--noconfirm"] + self.missing)],
                       done=self.refresh_system)

    # ----- page: ACPI
    def _page_acpi(self, f):
        self.header(f, "ACPI tables", "Reads this laptop's DSDT, SSDTs and MADT from /sys/firmware/acpi/tables, "
                    "generates SSDT-EC, SSDT-USBX, SSDT-CPUR and SSDT-ALS0, and compiles them with iasl. "
                    "Everything added only appears under macOS. Nothing on the system is changed.")
        top = self.card(f)
        row = ttk.Frame(top, style="Panel.TFrame"); row.pack(fill="x")
        self.btn_acpi = ttk.Button(row, text="Dump & compile SSDTs", style="Accent.TButton", command=self.build_acpi)
        self.btn_acpi.pack(side="left")
        ttk.Button(row, text="Open output folder", command=lambda: self.open_path(os.path.join(self.kit, "acpi", "out"))).pack(side="left", padx=8)
        ttk.Button(row, text="Next: Install →", command=lambda: self.show("install")).pack(side="right")
        self.acpi_files = ttk.Label(top, text="", style="Mute.TLabel")
        self.acpi_files.pack(anchor="w", pady=(10, 0))
        rep = self.card(f, fill="both", expand=True, pady=(10, 0))
        ttk.Label(rep, text="What was found (report.txt)", style="H2.TLabel").pack(anchor="w", pady=(0, 6))
        self.acpi_report = tk.Text(rep, height=8, wrap="word", font=self.f["mono"], relief="flat",
                                   bg="#f3f5f8", padx=8, pady=6)
        self.acpi_report.pack(fill="both", expand=True)

    def refresh_acpi(self):
        out = os.path.join(self.kit, "acpi", "out")
        amls = sorted(os.path.basename(p) for p in glob.glob(os.path.join(out, "*.aml")))
        self.acpi_files.configure(text=("Compiled: " + "   ".join("✓ " + a for a in amls)) if amls else
                                  "Not built yet.", foreground=self.c["ok"] if amls else self.c["mute"])
        self.acpi_report.delete("1.0", "end")
        rp = os.path.join(out, "report.txt")
        self.acpi_report.insert("1.0", open(rp).read() if os.path.exists(rp) else "—")
        self.btn_acpi.state(["!disabled"] if have("iasl") else ["disabled"])
        if not have("iasl"):
            self.acpi_files.configure(text="iasl (acpica) is missing — install it on the System page first.",
                                      foreground=self.c["bad"])
        self.mark("acpi", bool(amls))
        return amls

    def build_acpi(self):
        self.run_steps("Building SSDTs", [as_root(["bash", os.path.join(self.kit, "acpi", "build-acpi.sh")])],
                       done=self.refresh_acpi)

    # ----- page: install
    def _page_install(self, f):
        self.efi_var = tk.StringVar()
        self.cores_var = tk.IntVar(value=0)
        self.wifi_var = tk.StringVar(value="auto")
        self.rtw_var = tk.StringVar(value="auto")
        self.nullarc_var = tk.BooleanVar(value=True)
        self.header(f, "Install to EFI", "Copies 17 kexts (plus the Realtek Wi-Fi kexts if you have that card) and your SSDTs into the EFI, then updates config.plist "
                    "(kext order, ACPI entries, AMD patches, nullarc boot settings). A full backup of the EFI "
                    "is saved to your home folder first.")
        card = self.card(f)
        g = ttk.Frame(card, style="Panel.TFrame"); g.pack(fill="x")
        g.columnconfigure(1, weight=1)
        ttk.Label(g, text="EFI folder", style="Panel.TLabel").grid(row=0, column=0, sticky="w", pady=4)
        ttk.Entry(g, textvariable=self.efi_var).grid(row=0, column=1, sticky="ew", padx=8)
        ttk.Button(g, text="Browse…", command=self.pick_efi).grid(row=0, column=2)
        ttk.Label(g, text="The folder that contains OC/ — e.g. /efi/EFI or /boot/EFI", style="Mute.TLabel").grid(row=1, column=1, sticky="w", padx=8)
        ttk.Label(g, text="CPU cores", style="Panel.TLabel").grid(row=2, column=0, sticky="w", pady=(10, 4))
        ttk.Spinbox(g, from_=1, to=64, textvariable=self.cores_var, width=6).grid(row=2, column=1, sticky="w", padx=8, pady=(10, 4))
        ttk.Label(g, text="Intel Wi-Fi kexts", style="Panel.TLabel").grid(row=3, column=0, sticky="w", pady=4)
        ttk.Combobox(g, textvariable=self.wifi_var, values=("auto", "yes", "no"), width=8, state="readonly").grid(row=3, column=1, sticky="w", padx=8)
        ttk.Label(g, text="Realtek Wi-Fi", style="Panel.TLabel").grid(row=4, column=0, sticky="w", pady=4)
        rw = ttk.Frame(g, style="Panel.TFrame"); rw.grid(row=4, column=1, sticky="w", padx=8)
        ttk.Combobox(rw, textvariable=self.rtw_var, values=("auto", "yes", "no"), width=8, state="readonly").pack(side="left")
        ttk.Label(rw, text="RTL8852BE: AirPort_RTW89 0.7.1 (preview; keep a USB EFI at hand)",
                  style="Mute.TLabel").pack(side="left", padx=8)
        ttk.Checkbutton(g, text="Apply nullarc boot settings", variable=self.nullarc_var,
                        style="Panel.TCheckbutton").grid(row=5, column=1, sticky="w", padx=8, pady=(8, 0))
        ttk.Label(g, text="boot-args, SIP 7F080000, SecureBootModel Disabled", style="Mute.TLabel").grid(row=6, column=1, sticky="w", padx=30)
        row = ttk.Frame(card, style="Panel.TFrame"); row.pack(fill="x", pady=(14, 0))
        ttk.Button(row, text="Preview changes", command=lambda: self.install(dry=True)).pack(side="left")
        self.btn_install = ttk.Button(row, text="Install into EFI", style="Accent.TButton", command=lambda: self.install(dry=False))
        self.btn_install.pack(side="left", padx=8)
        res = self.card(f, fill="both", expand=True, pady=(10, 0))
        ttk.Label(res, text="Changes", style="H2.TLabel").pack(anchor="w", pady=(0, 6))
        self.changes = tk.Text(res, height=8, wrap="word", font=self.f["mono"], relief="flat", bg="#f3f5f8", padx=8, pady=6)
        csb = ttk.Scrollbar(res, command=self.changes.yview)
        self.changes.configure(yscrollcommand=csb.set)
        csb.pack(side="right", fill="y"); self.changes.pack(fill="both", expand=True)
        self.changes.insert("1.0", "Run “Preview changes” to see exactly what will be changed.")
        for tag, col in (("ok", self.c["ok"]), ("warn", self.c["warn"]), ("bad", self.c["bad"])):
            self.changes.tag_configure(tag, foreground=col)

    def pick_efi(self):
        d = filedialog.askdirectory(title="Choose the EFI folder (contains OC/)", initialdir=self.efi_var.get() or "/")
        if d:
            self.efi_var.set(d)

    def install_cmd(self, dry):
        efi = self.efi_var.get().strip()
        cmd = ["bash", os.path.join(self.kit, "install-into-efi.sh"), efi]
        if self.cores_var.get():
            cmd += ["--cores", str(self.cores_var.get())]
        cmd += ["--intel-wifi", self.wifi_var.get(), "--realtek-wifi", self.rtw_var.get()]
        if not self.nullarc_var.get():
            cmd.append("--no-nullarc")
        if dry:
            cmd.append("--dry-run")
        return as_root(cmd)

    def install(self, dry):
        if not self.efi_var.get().strip():
            messagebox.showwarning(APP, "Choose the EFI folder first."); return
        if not self.refresh_acpi():
            messagebox.showwarning(APP, "Build the SSDTs on the ACPI page first."); self.show("acpi"); return
        if not dry:
            _, home = user_info()
            if not messagebox.askyesno(APP, f"Install into {self.efi_var.get()}?\n\n"
                                       f"A full backup is written to {home}/EFI-backup-<date>.tar.gz first, "
                                       "and you can put it back on the Restore page.", icon="warning"):
                return
        self.changes.delete("1.0", "end")
        self.capture = []
        self.run_steps("Previewing" if dry else "Installing", [self.install_cmd(dry)],
                       done=lambda: self.show_changes(dry))

    def show_changes(self, dry):
        self.changes.delete("1.0", "end")
        lines = [l for l in self.capture if l.strip() and not l.startswith("== EFI")]
        for l in lines:
            tag = "ok" if l.startswith(("✓", "  +")) else "warn" if ("Differs" in l or "lacks" in l or "disabled" in l or l.startswith("  ")) else "bad" if l.startswith("✗") else ""
            self.changes.insert("end", l + "\n", tag)
        if not dry and self.last_rc == 0:
            self.mark("install", True)
            self.refresh_backups()

    # ----- page: restore
    def _page_restore(self, f):
        self.header(f, "Restore backup", "Every install saves the whole EFI folder first. Choose one to put it back exactly as it was "
                    "(the current OC folder is replaced).")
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
        sel = self.bk.selection()
        efi = self.efi_var.get().strip()
        if not sel:
            messagebox.showinfo(APP, "Select a backup first."); return
        if not efi:
            messagebox.showwarning(APP, "Set the EFI folder on the Install page first."); return
        if not messagebox.askyesno(APP, f"Replace {efi}/OC with the contents of\n{os.path.basename(sel[0])}?", icon="warning"):
            return
        script = ('set -e; efi="$1"; bk="$2"; parent=$(dirname "$efi"); name=$(basename "$efi"); '
                  'top=$(tar -tzf "$bk" | head -1 | cut -d/ -f1); '
                  '[ "$top" = "$name" ] || { echo "✗ backup holds $top/, expected $name/"; exit 1; }; '
                  'rm -rf "$efi/OC"; tar -xzf "$bk" -C "$parent"; echo "✓ restored $efi from $(basename "$bk")"')
        self.run_steps("Restoring", [as_root(["bash", "-c", script, "restore", efi, sel[0]])],
                       labels=[f"restore {os.path.basename(sel[0])} → {efi}"])

    # ----- running commands
    def mark(self, key, ok):
        base = self.nav[key].cget("text").lstrip("✓ ").strip()
        num = {"system": "1", "acpi": "2", "install": "3"}.get(key)
        if num:
            label = base.split("  ", 1)[-1]
            self.nav[key].configure(text=f"{'✓' if ok else num}  {label}")

    def run_steps(self, title, cmds, done=None, labels=None):
        if self.busy:
            return
        self.busy = True
        self.last_rc = None
        self.status.configure(text=title + "…", foreground=self.c["sel"])
        self.prog.pack(side="left", padx=10)
        self.prog.start(12)
        self.capture = []
        threading.Thread(target=self._worker, args=(title, cmds, done, labels), daemon=True).start()

    def _worker(self, title, cmds, done, labels):
        rc = 0
        for i, cmd in enumerate(cmds):
            shown = labels[i] if labels else " ".join(c if " " not in c else repr(c) for c in cmd)
            self.q.put(("cmd", "$ " + shown + "\n"))
            try:
                p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                                     text=True, bufsize=1, env=child_env())
                for line in p.stdout:
                    line = re.sub(r"\x1b\[[0-9;]*m", "", line)
                    self.q.put(("line", line))
                rc = p.wait()
            except FileNotFoundError as e:
                self.q.put(("bad", f"✗ {e}\n")); rc = 127
            if rc == 126 or rc == 127 and cmd[0] == "pkexec":
                self.q.put(("bad", "✗ authorisation cancelled or pkexec unavailable\n"))
            if rc != 0:
                break
        self.q.put(("done", (title, rc, done)))

    def _pump(self):
        try:
            while True:
                kind, val = self.q.get_nowait()
                if kind == "done":
                    title, rc, done = val
                    self.busy = False
                    self.last_rc = rc
                    self.prog.stop(); self.prog.pack_forget()
                    self.status.configure(text=f"{title}: {'done' if rc == 0 else f'failed (exit {rc})'}",
                                          foreground=self.c["ok"] if rc == 0 else self.c["bad"])
                    if done:
                        done()
                    continue
                if kind == "line":
                    if "Next: sudo ./install-into-efi.sh" in val:
                        val = "✓ Done. Next: open “Install to EFI”.\n"
                    self.capture.append(val.rstrip("\n"))
                    tag = "ok" if val.lstrip().startswith("✓") else "bad" if val.lstrip().startswith("✗") else \
                          "warn" if val.lstrip().startswith("!") else ""
                    self.log.insert("end", val, tag)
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


def main():
    if "--version" in sys.argv:
        print(VERSION); return
    if "--check-python" in sys.argv:   # what the kit's update_config.py will see: the system python3 reading a plist
        r = subprocess.run(["python3", "-c", "import plistlib, pyexpat; print('python3 OK, expat', pyexpat.EXPAT_VERSION)"],
                           capture_output=True, text=True, env=child_env())
        print((r.stdout + r.stderr).strip()); sys.exit(r.returncode)
    App().mainloop()


if __name__ == "__main__":
    main()
