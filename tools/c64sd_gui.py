#!/usr/bin/env python3
"""c64sd_gui.py : ventana para copiar archivos entre el PC y la microSD del
C64 (Tang Nano 9K). En el C64 tiene que estar abierto el servidor.

    python tools/c64sd_gui.py
    python tools/c64sd_gui.py --imagen sd.img    (una imagen en vez del C64)
"""
import os
import queue
import sys
import threading
import time
import tkinter as tk
from tkinter import filedialog, messagebox, ttk

import c64sd
from c64sd import Error, Fat, Link, Shell, human


class Cancelled(Exception):
    pass


class Image:
    """Una imagen de tarjeta en el PC, con la interfaz de Link."""
    version = 2

    def __init__(self, path):
        self.f = open(path, "r+b")

    def read(self, lba, n=1):
        self.f.seek(lba * 512)
        return self.f.read(n * 512)

    def write(self, lba, data, progress=None):
        self.f.seek(lba * 512)
        self.f.write(data)
        self.f.flush()
        if progress:
            progress(len(data) // 512)


class Job(Shell):
    """Las ordenes de la consola, con el avance hacia la ventana."""

    def __init__(self, fat, app):
        super().__init__(fat)
        self.app = app

    def say(self, s="", end="\n"):
        if end == "\n" and not s.startswith("\r"):
            self.app.post("status", s.strip())

    def meter(self):
        t0 = time.monotonic()

        def show(done, total):
            if self.app.cancel.is_set():
                raise Cancelled()
            v = done / max(time.monotonic() - t0, .001)
            self.app.post("progress", done, total, v)
        return show


class Pane(ttk.Frame):
    """Una lista de archivos con su carpeta arriba."""

    def __init__(self, master, title, on_open, on_up):
        super().__init__(master)
        self.on_open = on_open
        self.items = {}
        self.columnconfigure(0, weight=1)
        self.rowconfigure(2, weight=1)
        ttk.Label(self, text=title, style="Title.TLabel").grid(row=0, column=0, sticky="w", pady=(0, 4))
        self.bar = ttk.Frame(self)
        self.bar.grid(row=1, column=0, columnspan=2, sticky="ew", pady=(0, 4))
        self.bar.columnconfigure(1, weight=1)
        self.up = ttk.Button(self.bar, text="↑ Volver", command=on_up)
        self.up.grid(row=0, column=0, padx=(0, 6))
        self.path = tk.StringVar()
        self.entry = ttk.Entry(self.bar, textvariable=self.path)
        self.entry.grid(row=0, column=1, sticky="ew")
        self.tree = ttk.Treeview(self, columns=("size", "date"), selectmode="extended")
        for c, t, w, a in (("#0", "Nombre", 230, "w"), ("size", "Tamaño", 80, "e"), ("date", "Fecha", 150, "w")):
            self.tree.heading(c, text=t, anchor=a)
            self.tree.column(c, width=w, minwidth=60, anchor=a, stretch=c == "#0")
        self.tree.grid(row=2, column=0, sticky="nsew")
        sb = ttk.Scrollbar(self, command=self.tree.yview)
        sb.grid(row=2, column=1, sticky="ns")
        self.tree.configure(yscrollcommand=sb.set)
        self.tree.tag_configure("dir", foreground="#1f5fa8")
        self.tree.bind("<Double-1>", self._dbl)
        self.tree.bind("<Return>", self._ret)
        self.tree.bind("<BackSpace>", lambda e: on_up())

    def show(self, path, items):
        """items: (nombre, es carpeta, tamano, fecha)"""
        self.path.set(path)
        self.tree.delete(*self.tree.get_children())
        self.items = {}
        for n, d, s, m in sorted(items, key=lambda x: (not x[1], x[0].lower())):
            i = self.tree.insert("", "end", text=("▸ " if d else "   ") + n, tags=("dir",) if d else (),
                                 values=("carpeta" if d else human(s), m or ""))
            self.items[i] = (n, d)

    def _dbl(self, ev):
        i = self.tree.identify_row(ev.y)
        if i:
            self.on_open(*self.items[i])

    def _ret(self, _ev):
        sel = self.tree.selection()
        if len(sel) == 1:
            self.on_open(*self.items[sel[0]])

    def selected(self):
        """(archivos, numero de carpetas) elegidos"""
        s = [self.items[i] for i in self.tree.selection()]
        return [n for n, d in s if not d], sum(d for _, d in s)


class App:
    def __init__(self, root, image=None):
        self.root, self.image = root, image
        self.events, self.jobs = queue.Queue(), queue.Queue()
        self.cancel = threading.Event()
        self.busy, self.current = False, ""
        self.ser = self.job = None
        self.local = os.path.abspath(os.path.expanduser("~"))
        root.title("Tarjeta SD del C64")
        root.minsize(980, 500)
        root.protocol("WM_DELETE_WINDOW", self.close)
        ttk.Style().configure("Title.TLabel", font=("Segoe UI", 11, "bold"))

        top = ttk.Frame(root, padding=(10, 10, 10, 4))
        top.pack(fill="x")
        ttk.Label(top, text="Puerto:").pack(side="left")
        self.port = ttk.Combobox(top, width=10, values=self.ports(), postcommand=self.new_ports)
        self.port.pack(side="left", padx=6)
        self.port.set("COM3" if "COM3" in self.port["values"] or not self.port["values"] else self.port["values"][0])
        self.b_con = ttk.Button(top, text="Conectar", command=self.connect)
        self.b_con.pack(side="left")
        self.b_undo = ttk.Button(top, text="Deshacer última subida", command=self.undo)
        self.b_undo.pack(side="right")

        bottom = ttk.Frame(root, padding=(10, 4, 10, 10))
        bottom.pack(fill="x", side="bottom")
        self.status = tk.StringVar(value="Abre SERV.PRG en el C64 y presiona Conectar.")
        ttk.Label(bottom, textvariable=self.status).pack(fill="x")
        self.b_cancel = ttk.Button(bottom, text="Cancelar", command=self.stop)
        self.b_cancel.pack(side="right", padx=(8, 0), pady=(4, 0))
        self.prog = ttk.Progressbar(bottom, maximum=1000)
        self.prog.pack(fill="x", expand=True, pady=(4, 0))

        mid = ttk.Frame(root, padding=(10, 4))
        mid.pack(fill="both", expand=True)
        mid.rowconfigure(0, weight=1)
        mid.columnconfigure(0, weight=1, uniform="p")
        mid.columnconfigure(2, weight=1, uniform="p")
        self.pc = Pane(mid, "PC", self.open_local, self.up_local)
        self.pc.grid(row=0, column=0, sticky="nsew")
        ttk.Button(self.pc.bar, text="Elegir...", command=self.browse).grid(row=0, column=2, padx=(6, 0))
        self.pc.entry.bind("<Return>", lambda e: self.go_local(self.pc.path.get()))
        btn = ttk.Frame(mid, padding=8)
        btn.grid(row=0, column=1)
        self.b_put = ttk.Button(btn, text="Copiar al C64  →", command=self.put, width=18)
        self.b_put.pack(pady=6)
        self.b_get = ttk.Button(btn, text="←  Copiar al PC", command=self.get, width=18)
        self.b_get.pack(pady=6)
        self.sd = Pane(mid, "Tarjeta SD del C64", self.open_sd, lambda: self.go_sd(".."))
        self.sd.grid(row=0, column=2, sticky="nsew")
        self.sd.entry.bind("<Return>", lambda e: self.go_sd(self.sd.path.get()))

        self.go_local(self.local)
        self.enable()
        threading.Thread(target=self.worker, daemon=True).start()
        self.poll()
        if image:
            self.connect()

    # ------------------------------------------------------ hilo de trabajo
    # Todo lo que habla con el C64 corre en un solo hilo, de a una cosa.
    def post(self, *ev):
        self.events.put(ev)

    def worker(self):
        while True:
            fn = self.jobs.get()
            if fn is None:
                self.disconnect()
                self.post("closed")
                return
            try:
                fn()
            except Cancelled:
                try:
                    self.settle()
                    self.show_sd()
                    self.post("status", "Cancelado. No quedó nada a medias.")
                except (Error, OSError) as e:
                    self.post("error", self.explain(e))
            except (Error, OSError, ValueError) as e:
                self.post("error", self.explain(e))
            except Exception as e:              # un error del programa: que se vea
                self.post("error", "Error interno: %r" % e)
            self.post("idle")

    def explain(self, e):
        s = str(e)
        if "no responde" in s or type(e).__name__ == "SerialException":
            self.disconnect()
            self.post("offline")
            return ("El C64 no responde. Abre SERV.PRG en el C64, espera "
                    "\"TARJETA: LISTA\" y presiona Conectar.")
        return s[:1].upper() + s[1:]

    def settle(self):
        """Tras cancelar: deja que el C64 termine y descarta lo pendiente."""
        if isinstance(self.job.fat.dev, Link):
            self.job.fat.dev._quiet()
        self.job.stopped("CANCELADO")

    def disconnect(self):
        self.job = None
        if self.ser:
            self.ser.close()
            self.ser = None

    def start(self, text, fn):
        if self.busy:
            return
        self.cancel.clear()
        self.busy = True
        self.status.set(text)
        self.enable()
        self.jobs.put(fn)

    def poll(self):
        try:
            while True:
                ev = self.events.get_nowait()
                if ev[0] == "closed":
                    self.root.destroy()
                    return
                self.handle(*ev)
        except queue.Empty:
            pass
        self.root.after(50, self.poll)

    def handle(self, kind, *a):
        if kind == "status":
            self.status.set(a[0])
        elif kind == "progress":
            done, total, v = a
            self.prog["value"] = 1000 * done / max(total, 1)
            left = (total - done) / max(v, 1)
            self.status.set("%s   %s de %s   %.1f KB/s   faltan %d:%02d" % (
                self.current, human(done), human(total), v / 1024, left // 60, left % 60))
        elif kind == "file":
            self.current = a[0]
            self.prog["value"] = 0
            self.status.set(a[0] + "...")
        elif kind == "sd":
            self.sd.show(*a)
        elif kind == "local":
            self.go_local(self.local)
        elif kind == "offline":
            self.sd.show("", [])
        elif kind == "error":
            self.status.set(a[0].split("\n")[0])
            self.alert(a[0])
        elif kind == "idle":
            self.busy = False
            self.prog["value"] = 0
            self.enable()

    def alert(self, text):
        messagebox.showwarning("Tarjeta SD del C64", text, parent=self.root)

    def enable(self):
        def st(b, on):
            b.state(["!disabled" if on else "disabled"])
        on = self.job is not None and not self.busy
        for b in (self.b_put, self.b_get, self.b_undo, self.sd.up, self.sd.entry):
            st(b, on)
        st(self.b_con, not self.busy)
        st(self.b_cancel, self.busy)
        self.b_con["text"] = "Reconectar" if self.job else "Conectar"

    def stop(self):
        self.cancel.set()
        self.status.set("Cancelando...")

    def close(self):
        if self.busy and not messagebox.askyesno(
                "Tarjeta SD del C64", "Hay una copia en curso. ¿Cancelarla y salir?", parent=self.root):
            return
        self.cancel.set()                       # termina ordenado y cierra
        self.jobs.put(None)

    # ------------------------------------------------------------ conexion
    @staticmethod
    def ports():
        try:
            from serial.tools import list_ports
            return sorted(p.device for p in list_ports.comports())
        except ImportError:
            return []

    def new_ports(self):
        self.port["values"] = self.ports()

    def connect(self):
        port = self.port.get().strip()

        def work():
            self.disconnect()
            if self.image:
                dev = Image(self.image)
            else:
                try:
                    import serial
                except ImportError:
                    raise Error("Falta pyserial. Instálalo con:\npython -m pip install pyserial")
                try:
                    self.ser = serial.Serial(port, 115200, timeout=1)
                except serial.SerialException:
                    raise Error("no puedo abrir %s. ¿Lo está usando otro programa?" % port)
                dev = Link(self.ser)
                dev.start()
                if dev.version < c64sd.SERVER:
                    self.post("status", "Enviando el servidor nuevo al C64...")
                    dev.upgrade()
            job = Job(Fat(dev), self)
            job.fat.undo_dir = os.path.join(os.path.expanduser("~"), ".c64sd")
            self.job = job
            self.show_sd()
            self.post("status", "Conectado.")
        self.start("Conectando...", work)

    # ------------------------------------------------------------- tarjeta
    def show_sd(self):
        items = self.job.fat.listdir(self.job.path[-1])
        self.post("sd", self.job.cwd(), [(e.name, e.is_dir, e.size, e.mtime) for e in items])

    def go_sd(self, path):
        def work():
            self.job.do_cd(path)
            self.show_sd()
            self.post("status", self.job.cwd())
        if self.job:
            self.start("Leyendo la carpeta...", work)

    def open_sd(self, name, is_dir):
        if is_dir:
            self.go_sd(name)

    def batch(self, names, one, verb):
        """Copia varios; uno que falle no detiene al resto."""
        bad, ok = [], 0
        for n in names:
            if self.cancel.is_set():
                raise Cancelled()
            self.post("file", n)
            try:
                one(n)
                ok += 1
            except (Error, OSError) as e:
                if "no responde" in str(e) or type(e).__name__ == "SerialException":
                    raise
                bad.append(str(e))
                self.job.stopped("NO SE COPIO")
        self.post("status", "%d de %d archivos %s." % (ok, len(names), verb))
        if bad:
            self.post("error", "%d de %d archivos %s. No se copiaron:\n\n%s" % (
                ok, len(names), verb, "\n".join(bad[:15])))

    def chosen(self, pane):
        names, dirs = pane.selected()
        if dirs:
            self.alert("Por ahora se copian archivos, no carpetas completas.")
        elif not names:
            self.status.set("Elige uno o más archivos de la lista.")
        else:
            return names
        return None

    def put(self):
        names, folder = self.chosen(self.pc), self.local

        def work():
            try:
                self.batch(names, lambda n: self.job.do_put(os.path.join(folder, n)), "copiados al C64")
            finally:
                if self.job and not self.cancel.is_set():
                    self.show_sd()
        if names:
            self.start("Preparando...", work)

    def get(self):
        names, folder = self.chosen(self.sd), self.local

        def work():
            try:
                self.batch(names, lambda n: self.job.do_get(n, os.path.join(folder, c64sd.local_name(n))),
                           "copiados al PC")
            finally:
                self.post("local")
        if names:
            self.start("Preparando...", work)

    def undo(self):
        if not messagebox.askyesno(
                "Deshacer", "La tarjeta vuelve a como estaba antes del último archivo subido.\n"
                "Ese archivo desaparece de la SD. ¿Seguir?", parent=self.root):
            return

        def work():
            where = self.job.cwd()
            self.job.do_undo()
            self.job.do_cd(where)
            self.show_sd()
        self.start("Deshaciendo...", work)

    # ------------------------------------------------------------------ PC
    def go_local(self, path):
        path = os.path.abspath(os.path.expanduser(path.strip() or self.local))
        items = []
        try:
            with os.scandir(path) as it:
                for e in it:
                    try:
                        st, d = e.stat(), e.is_dir()
                        if getattr(st, "st_file_attributes", 0) & 6:    # oculto, sistema
                            continue
                        items.append((e.name, d, st.st_size, time.strftime(
                            "%Y-%m-%d %H:%M", time.localtime(st.st_mtime))))
                    except OSError:
                        continue
        except OSError as e:
            self.pc.path.set(self.local)
            self.alert("No puedo abrir la carpeta:\n%s" % (e.strerror or e))
            return
        self.local = path
        self.pc.show(path, items)

    def open_local(self, name, is_dir):
        if is_dir:
            self.go_local(os.path.join(self.local, name))

    def up_local(self):
        self.go_local(os.path.dirname(self.local))

    def browse(self):
        p = filedialog.askdirectory(initialdir=self.local, parent=self.root)
        if p:
            self.go_local(p)


def main(argv):
    if sys.platform == "win32":                 # letras nitidas
        import ctypes
        try:
            ctypes.windll.shcore.SetProcessDpiAwareness(1)
        except (AttributeError, OSError):
            pass
    root = tk.Tk()
    App(root, argv[1] if argv[:1] == ["--imagen"] and len(argv) > 1 else None)
    root.mainloop()


if __name__ == "__main__":
    main(sys.argv[1:])
