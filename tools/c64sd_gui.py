#!/usr/bin/env python3
"""c64sd_gui.py : ventana para copiar archivos entre el PC y la microSD del
C64 (Tang Nano 9K), ordenar la tarjeta y usar el terminal del C64. En el C64
tiene que estar abierto el servidor.

    python tools/c64sd_gui.py
    python tools/c64sd_gui.py --imagen sd.img    (una imagen en vez del C64)
"""
import codecs
import os
import queue
import re
import sys
import threading
import time
import tkinter as tk
from tkinter import filedialog, messagebox, simpledialog, ttk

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
        self.app, self.over = app, set()

    def replace(self, name, where):
        """Lo que el usuario ya acepto reemplazar (App.overwrite)."""
        return name.lower() in self.over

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


class Terminal(ttk.Frame):
    """Lo justo de un terminal: texto, retroceso y borrar la pantalla."""
    KEYS = {"Return": b"\r", "KP_Enter": b"\r", "BackSpace": b"\x7f", "Tab": b"\t",
            "Up": b"\x1b[A", "Down": b"\x1b[B", "Escape": b""}

    def __init__(self, master, send, paste):
        super().__init__(master)
        self.send, self.paste = send, paste
        self.columnconfigure(0, weight=1)
        self.rowconfigure(1, weight=1)
        ttk.Label(self, text="Terminal del C64", style="Title.TLabel").grid(row=0, column=0, sticky="w", pady=(0, 4))
        self.text = tk.Text(self, height=9, font=("Consolas", 10), bg="#1b1b2f", fg="#d8d8f0",
                            insertbackground="#ffffff", insertwidth=8, wrap="char", undo=False,
                            padx=6, pady=4, selectbackground="#5060a0")
        self.text.grid(row=1, column=0, sticky="nsew")
        sb = ttk.Scrollbar(self, command=self.text.yview)
        sb.grid(row=1, column=1, sticky="ns")
        self.text.configure(yscrollcommand=sb.set)
        self.text.bind("<Key>", self.key)
        for ev in ("<<Paste>>", "<Shift-Insert>", "<Button-2>"):
            self.text.bind(ev, self.on_paste)
        self.text.bind("<<Cut>>", lambda e: "break")
        self.dec = codecs.getincrementaldecoder("utf-8")("replace")
        self.esc = ""

    def key(self, ev):
        ctrl = ev.state & 4
        if ctrl and ev.keysym.lower() == "c":
            if self.text.tag_ranges("sel"):     # con texto elegido, copia
                return None
            self.send(b"\x03")
        elif ctrl and ev.keysym.lower() in ("v", "a", "insert"):
            return None
        elif ev.keysym in self.KEYS:
            self.send(self.KEYS[ev.keysym])
        elif ev.keysym in ("Prior", "Next", "Home", "End", "Left", "Right"):
            return None if ev.keysym in ("Prior", "Next") else "break"
        elif ev.char and ev.char.isprintable():
            self.send(ev.char.encode("utf-8"))
        self.text.tag_remove("sel", "1.0", "end")
        return "break"

    def on_paste(self, _ev):
        try:
            self.paste(self.clipboard_get())
        except tk.TclError:
            pass
        return "break"

    def write(self, data):
        t = self.text
        s, plain = self.dec.decode(data) if isinstance(data, bytes) else data, ""

        def out():
            nonlocal plain
            if plain:
                t.delete("insert", "insert+%dc" % min(len(plain), len(t.get("insert", "insert lineend"))))
                t.insert("insert", plain)
                plain = ""
        t.mark_set("insert", "cur" if "cur" in t.mark_names() else "end-1c")
        for c in s:
            if self.esc:
                self.esc += c
                if c.isalpha():
                    if self.esc == "\x1b[J" or self.esc == "\x1b[2J":
                        t.delete("1.0", "end")
                    self.esc = ""
            elif c == "\x1b":
                out()
                self.esc = c
            elif c == "\r":
                out()
                t.mark_set("insert", "insert linestart")
            elif c == "\n":
                out()
                t.mark_set("insert", "end-1c")
                t.insert("insert", "\n")
            elif c == "\b":
                out()
                if t.index("insert") != t.index("insert linestart"):
                    t.mark_set("insert", "insert-1c")
            elif c >= " " or c == "\t":
                plain += c
        out()
        t.mark_set("cur", "insert")
        t.mark_gravity("cur", "right")
        if int(t.index("end").split(".")[0]) > 3000:
            t.delete("1.0", "1000.0")
        t.see("insert")


PROMPT = re.compile(r"c64:[^\r\n]*?\$ ")
READS = ("", "ls", "cd", "pwd", "cat", "help", "clear")     # no cambian la tarjeta


class App:
    def __init__(self, root, image=None):
        self.root, self.image = root, image
        self.events, self.jobs = queue.Queue(), queue.Queue()
        self.cancel = threading.Event()
        self.busy, self.current = False, ""
        self.typed, self.pasted = queue.Queue(), queue.Queue()
        self.term_busy, self.acc = False, ""    # una orden del terminal en marcha
        self.hold = b""                         # teclas que esperan al prompt
        self.stale = False                      # el terminal cambio la tarjeta
        self.cut = None                         # lo que se va a mover
        self.ser = self.job = None
        self.local = os.path.abspath(os.path.expanduser("~"))
        root.title("Tarjeta SD del C64")
        root.minsize(980, 640)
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
        self.b_undo = ttk.Button(top, text="Deshacer último cambio", command=self.undo)
        self.b_undo.pack(side="right")

        bottom = ttk.Frame(root, padding=(10, 4, 10, 10))
        bottom.pack(fill="x", side="bottom")
        self.status = tk.StringVar(value="Abre SERV.PRG en el C64 y presiona Conectar.")
        ttk.Label(bottom, textvariable=self.status).pack(fill="x")
        self.b_cancel = ttk.Button(bottom, text="Cancelar", command=self.stop)
        self.b_cancel.pack(side="right", padx=(8, 0), pady=(4, 0))
        self.prog = ttk.Progressbar(bottom, maximum=1000)
        self.prog.pack(fill="x", expand=True, pady=(4, 0))

        split = ttk.PanedWindow(root, orient="vertical")
        split.pack(fill="both", expand=True)
        mid = ttk.Frame(split, padding=(10, 4))
        split.add(mid, weight=3)
        low = ttk.Frame(split, padding=(10, 4))
        split.add(low, weight=1)
        self.term = Terminal(low, self.type, self.paste)
        self.term.pack(fill="both", expand=True)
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
        row = ttk.Frame(self.sd)
        row.grid(row=3, column=0, columnspan=2, sticky="ew", pady=(4, 0))
        self.b_new = ttk.Button(row, text="Nueva carpeta", command=self.new_dir)
        self.b_ren = ttk.Button(row, text="Cambiar nombre", command=self.rename)
        self.b_mov = ttk.Button(row, text="Mover...", command=self.move)
        self.b_del = ttk.Button(row, text="Borrar", command=self.delete)
        for b in (self.b_new, self.b_ren, self.b_mov, self.b_del):
            b.pack(side="left", padx=(0, 6))
        self.menu = tk.Menu(root, tearoff=False)
        self.sd.tree.bind("<Button-3>", self.popup)
        self.sd.tree.bind("<F2>", lambda e: self.rename())
        self.sd.tree.bind("<Delete>", lambda e: self.delete())
        self.sd.tree.bind("<Escape>", lambda e: self.move_cancel())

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
            try:
                fn = self.jobs.get(timeout=.03)
            except queue.Empty:
                self.pump()
                continue
            if fn is None:
                self.disconnect()
                self.post("closed")
                return
            try:
                self.quiet_terminal()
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

    # El terminal usa el mismo puerto, en este mismo hilo, entre un trabajo y otro
    def pump(self):
        if not self.ser or not self.job:
            return
        try:
            while not self.typed.empty():
                self.hold += self.typed.get()
            out = b""
            if b"\x03" in self.hold:
                out, self.hold = b"\x03", b""
                while not self.pasted.empty():
                    self.pasted.get()
            elif self.hold and (not self.term_busy or self.acc.endswith("s/n ")):
                n = self.hold.find(b"\r") + 1 or len(self.hold)
                out, self.hold = self.hold[:n], self.hold[n:]
                if self.term_busy:              # la respuesta: una tecla
                    out, self.hold, self.acc = out[:1], out[1:] + self.hold, self.acc + " "
            if not out and not self.term_busy and not self.pasted.empty():
                out = self.pasted.get()         # lo pegado, una linea por vez
            if out:
                if b"\r" in out and not self.term_busy:
                    self.term_busy = True
                    self.post("term_busy")
                self.ser.write(out)
            n = self.ser.in_waiting
            if n:
                self.listen(self.ser.read(n))
        except OSError as e:                    # tambien SerialException
            self.post("error", self.explain(e))

    def listen(self, data):
        self.post("term", data)
        self.acc = (self.acc + data.decode("utf-8", "replace"))[-20000:]
        # exit y run dejan el servidor: por la orden Y su respuesta, que el mismo
        # texto puede salir en la ayuda o en un archivo
        cmd, _, answer = PROMPT.split(self.acc)[-1].partition("\r\n")
        cmd = self.command(cmd)
        if cmd == "exit" and answer.startswith("menu del C64\r\n") or \
                (cmd == "run" or cmd.startswith("./")) and answer.startswith("arrancando... S1"):
            self.disconnect()
            self.post("offline")
            self.post("status", "El C64 salió del servidor. Para seguir, vuelve a abrirlo y presiona Conectar.")
            return
        last = None
        for last in PROMPT.finditer(self.acc):
            pass
        if not last or last.end() != len(self.acc):
            return
        cmds = [s for s in PROMPT.split(self.acc)[1:-1] if "\n" in s]
        self.acc = last.group()
        if cmds and self.term_busy:
            self.term_busy = False
            self.post("term_done", any(self.command(c.split("\r")[0]) not in READS for c in cmds))

    @staticmethod
    def command(line):
        """La orden de una linea del terminal, con las letras borradas fuera."""
        n = 1
        while n:
            line, n = re.subn(r"[^\x08]\x08 \x08", "", line)
        return line.strip().split(" ")[0].lower()

    def quiet_terminal(self):
        """Antes de un trabajo: que termine la orden en marcha y se vea todo."""
        while self.ser and self.job and self.term_busy:
            if self.cancel.is_set():
                raise Cancelled()
            self.pump()
            time.sleep(.01)
        if self.ser and self.job:
            end = time.monotonic() + .5
            while time.monotonic() < end:
                n = self.ser.in_waiting
                if not n:
                    break
                self.listen(self.ser.read(n))
                time.sleep(.01)

    def type(self, data):
        if self.ser and data:
            self.typed.put(data)
        elif data and not self.job:
            self.status.set("El terminal funciona después de Conectar.")

    def paste(self, text):
        if self.ser:
            for part in re.findall(r"[^\n]*\n|[^\n]+", text.replace("\r\n", "\n").replace("\r", "\n")):
                self.pasted.put(part.replace("\n", "\r").encode("utf-8")[:119])

    def explain(self, e):
        s = str(e)
        if "no responde" in s or type(e).__name__ in ("SerialException", "PortNotOpenError"):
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
        self.term_busy, self.acc, self.hold = False, "", b""
        for q in (self.typed, self.pasted):
            while not q.empty():
                q.get()
        if self.ser:
            self.ser.close()
            self.ser = None

    def start(self, text, fn):
        if self.busy:
            return
        if self.term_busy:
            self.status.set("El terminal está ejecutando una orden: espera, o Ctrl-C en el terminal.")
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
        elif kind == "term":
            self.term.write(a[0])
        elif kind == "term_busy":
            self.enable()
        elif kind == "term_done":
            self.enable()
            self.stale = self.stale or a[0]
            self.refresh_sd()
        elif kind == "local":
            self.go_local(self.local)
        elif kind == "offline":
            self.sd.show("", [])
            self.cut = None
            self.enable()
        elif kind == "error":
            self.status.set(a[0].split("\n")[0])
            self.alert(a[0])
        elif kind == "idle":
            self.busy = False
            self.prog["value"] = 0
            self.enable()
            self.refresh_sd()

    def alert(self, text):
        messagebox.showwarning("Tarjeta SD del C64", text, parent=self.root)

    def enable(self):
        def st(b, on):
            b.state(["!disabled" if on else "disabled"])
        on = self.job is not None and not self.busy and not self.term_busy
        for b in (self.b_put, self.b_get, self.b_undo, self.sd.up, self.sd.entry,
                  self.b_new, self.b_ren, self.b_mov, self.b_del):
            st(b, on)
        st(self.b_con, not self.busy)
        st(self.b_cancel, self.busy)
        self.b_mov["text"] = "Mover aquí" if self.cut else "Mover..."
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
            if self.image:
                self.post("term", b"(el terminal funciona con el C64, no con una imagen)\r\n")
            elif dev.version >= 4:
                self.acc = "c64:$ "             # el saludo cuenta como respuesta
                self.typed.put(b"\r")           # saludo y prompt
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

    def overwrite(self, names, there, where, note):
        """Pregunta por los que ya existen. Devuelve (los que se copian, los
        que se reemplazan), o (None, None) si no se copia nada."""
        rep = [n for n in names if n.lower() in there]
        if not rep:
            return names, set()
        text = "Ya %s en %s:\n\n%s%s\n\n%s\n\n" % (
            "existe" if len(rep) == 1 else "existen", where, "\n".join(rep[:12]),
            "\n... y %d más" % (len(rep) - 12) if len(rep) > 12 else "", note)
        rest = [n for n in names if n not in rep]
        if rest:
            yes = messagebox.askyesnocancel(
                "Reemplazar", text + "Sí: reemplazar.\nNo: dejar los que están y copiar solo los demás (%d).\n"
                "Cancelar: no copiar nada." % len(rest), icon="warning", default="no", parent=self.root)
        else:
            yes = messagebox.askyesno("Reemplazar", text + "¿Reemplazar?", icon="warning",
                                      default="no", parent=self.root) or None
        if yes is None:
            self.status.set("No se copió nada.")
            return None, None
        return (names, {n.lower() for n in rep}) if yes else (rest, set())

    def put(self):
        names, folder, over = self.chosen(self.pc), self.local, set()
        if names:
            names, over = self.overwrite(names, {n.lower() for n, d in self.sd.items.values() if not d},
                                         "la tarjeta SD", "Se puede volver atrás con \"Deshacer último cambio\", "
                                         "mientras no copies otra cosa después.")

        def work():
            self.job.over = over
            try:
                self.batch(names, lambda n: self.job.do_put(os.path.join(folder, n)), "copiados al C64")
            finally:
                if self.job and not self.cancel.is_set():
                    self.show_sd()
        if names:
            self.start("Preparando...", work)

    def get(self):
        names, folder, over = self.chosen(self.sd), self.local, set()
        if names:
            names, over = self.overwrite(
                names, {n.lower() for n in names if os.path.isfile(os.path.join(folder, c64sd.local_name(n)))},
                "el PC", "Lo que hay ahora en el PC se pierde: esto no se puede deshacer.")

        def work():
            self.job.over = over
            try:
                self.batch(names, lambda n: self.job.do_get(n, os.path.join(folder, c64sd.local_name(n))),
                           "copiados al PC")
            finally:
                self.post("local")
        if names:
            self.start("Preparando...", work)

    def undo(self):
        if not messagebox.askyesno(
                "Deshacer", "La tarjeta vuelve a como estaba antes del último cambio hecho desde\n"
                "esta ventana: subir, reemplazar, borrar, mover, cambiar nombre o crear carpeta.\n\n¿Seguir?", parent=self.root):
            return

        def work():
            where = self.job.cwd()
            self.job.do_undo()
            self.back_to(where)
            self.show_sd()
            self.post("status", "Deshecho: la tarjeta quedó como antes del último cambio.")
        self.start("Deshaciendo...", work)

    # -------------------------------------------------- ordenar la tarjeta
    def back_to(self, where):
        """A la carpeta where, o a la mas cercana que exista."""
        self.job.path = self.job.path[:1]
        for part in where.strip("/").split("/"):
            try:
                p = self.job.walk(part) if part else self.job.path
            except Error:
                break
            if not p[-1].is_dir:
                break
            self.job.path = p

    def refresh_sd(self):
        """El terminal cambio algo: se lee de nuevo."""
        def work():
            where = self.job.cwd()
            self.job.fat.refresh()
            self.job.fat.expire()
            self.back_to(where)
            self.show_sd()
            self.post("status", self.job.cwd())
        if self.stale and self.ready():
            self.stale = False
            self.start("Actualizando la lista...", work)

    def change(self, text, fn, done):
        """fn() cambia la tarjeta; despues se ve como quedo."""
        def work():
            try:
                self.job.fresh()
                fn()
                self.post("status", done)
            except Error as e:
                if "no responde" not in str(e):
                    self.job.stopped("NO SE PUDO COMPLETAR")
                    self.show_sd()
                raise
            self.show_sd()
        self.start(text, work)

    def ask(self, title, text, value=""):
        return simpledialog.askstring(title, text, initialvalue=value, parent=self.root)

    def picked(self):
        return [self.sd.items[i] for i in self.sd.tree.selection()]

    def ready(self):
        return self.job is not None and not self.busy and not self.term_busy

    def entry(self, name):
        return self.job.fat.child(self.job.path[-1], name)

    def new_dir(self):
        name = self.ready() and self.ask("Nueva carpeta", "Nombre de la carpeta:")
        if name and name.strip():
            name = name.strip()
            self.change("Creando la carpeta...", lambda: self.job.fat.make_dir(self.job.path[-1], name),
                        "Carpeta creada: " + name)

    def rename(self):
        s = self.picked() if self.ready() else []
        if len(s) != 1:
            self.status.set("Elige un solo archivo o carpeta de la tarjeta para cambiarle el nombre.")
            return
        old = s[0][0]
        name = self.ask("Cambiar nombre", "Nombre nuevo:", old)
        if name and name.strip() and name.strip() != old:
            name = name.strip()
            self.change("Cambiando el nombre...", lambda: self.job.fat.move(
                self.job.path[-1], self.entry(old), self.job.path, name), "Ahora se llama " + name)

    def delete(self):
        s = self.picked() if self.ready() else []
        if not s:
            self.status.set("Elige en la tarjeta lo que quieres borrar.")
            return
        names = [n + ("  (carpeta)" if d else "") for n, d in s]
        more = "\n... y %d más" % (len(names) - 12) if len(names) > 12 else ""
        if not messagebox.askyesno("Borrar de la tarjeta SD", "Se va a borrar de la tarjeta:\n\n%s%s\n\n¿Seguir?" % (
                "\n".join(names[:12]), more), icon="warning", default="no", parent=self.root):
            return
        self.several(s, "Borrando", lambda n: self.job.fat.delete(self.job.path[-1], self.entry(n)), "borrados")

    def several(self, items, text, one, done):
        """Varios cambios que se deshacen juntos; uno que falle no para al resto."""
        def fn():
            fat, bad = self.job.fat, []
            fat.log, fat.group = None, True
            try:
                for i, (n, _) in enumerate(items):
                    if self.cancel.is_set():
                        bad.append("Cancelado: el resto no se tocó.")
                        break
                    self.post("status", "%s %d de %d: %s" % (text, i + 1, len(items), n))
                    try:
                        one(n)
                    except Error as e:
                        if "no responde" in str(e):
                            raise
                        bad.append(str(e))
            finally:
                fat.group = False
            if bad:
                raise Error("Algo quedó sin hacer:\n\n" + "\n".join(bad[:15]))
        self.change(text + "...", fn, "%d %s. Se puede deshacer." % (len(items), done))

    def move(self):
        if not self.ready():
            return
        if not self.cut:
            s = self.picked()
            if not s:
                self.status.set("Elige en la tarjeta lo que quieres mover.")
                return
            self.cut = (self.job.cwd(), s)
            self.enable()
            self.status.set("Entra en la carpeta de destino y presiona \"Mover aquí\" (Esc para dejarlo).")
            return
        (where, items), self.cut = self.cut, None
        self.enable()
        if where == self.job.cwd():
            self.status.set("Ya están en esta carpeta.")
            return

        def one(name):
            src = self.job.walk(where)[-1]
            self.job.fat.move(src, self.job.fat.child(src, name), self.job.path)
        self.several(items, "Moviendo", one, "movidos")

    def move_cancel(self):
        if self.cut:
            self.cut = None
            self.enable()
            self.status.set("")

    def popup(self, ev):
        t = self.sd.tree
        i = t.identify_row(ev.y)
        if i and i not in t.selection():
            t.selection_set(i)
        elif not i:
            t.selection_set(())
        n, m = len(t.selection()), self.menu
        m.delete(0, "end")
        on = lambda ok: "normal" if ok and self.ready() else "disabled"
        m.add_command(label="Copiar al PC", command=self.get, state=on(n))
        m.add_separator()
        m.add_command(label="Cambiar nombre   F2", command=self.rename, state=on(n == 1))
        m.add_command(label="Mover aquí" if self.cut else "Mover...", command=self.move, state=on(n or self.cut))
        m.add_command(label="Borrar   Supr", command=self.delete, state=on(n))
        m.add_separator()
        m.add_command(label="Nueva carpeta", command=self.new_dir, state=on(True))
        t.focus_set()
        m.tk_popup(ev.x_root, ev.y_root)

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
