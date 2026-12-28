"""Maneja la ventana de c64sd_gui.py con una tarjeta de prueba y compara.
    python tools/test_c64sd_gui.py [captura.png]     (necesita pyfatfs)
"""
import ctypes, os, sys, tempfile, time, tkinter as tk
from unittest import mock
sys.path.insert(0, os.path.dirname(__file__))
import c64sd_gui as G, test_c64sd as T
from c64sd import Fat, Shell

tmp = tempfile.mkdtemp(prefix="c64gui_"); img = os.path.join(tmp, "sd.img"); files = T.make(img, 32, 64, False)
home, pc = os.path.join(tmp, "home"), os.path.join(tmp, "Mis juegos"); os.makedirs(home); os.makedirs(os.path.join(pc, "carpeta"))
big = os.urandom(1500000)
for n, d in (("Pitfall (1984).prg", big[:30000]), ("arkanoid.d64", big[:174848]), ("GRANDE.CRT", big), ("PACMAN.CRT", b"otro")):
    open(os.path.join(pc, n), "wb").write(d)
os.environ["USERPROFILE"] = home
ctypes.windll.shcore.SetProcessDpiAwareness(1)
alerts = []
mock.patch.object(G.App, "alert", lambda s, t: alerts.append(t)).start()
asked, say = [], [True]                                 # lo que pregunta y lo que se contesta
def ask(title, text, **k): asked.append(text); return say[0]
mock.patch.object(G.messagebox, "askyesno", ask).start(); mock.patch.object(G.messagebox, "askyesnocancel", ask).start()
real = G.Image.write
def slow(self, lba, data, progress=None):               # como el C64: de a 16 KB, con avance
    for i in range(0, len(data), 16384):
        real(self, lba + i // 512, data[i:i + 16384]); time.sleep(.03)
        if progress: progress(min(i + 16384, len(data)) // 512)
G.Image.write = slow
root = tk.Tk(); app = G.App(root, img); root.geometry("1100x620+80+80")

def wait(t=20):
    end = time.time() + t; root.update()
    while (app.busy or not app.events.empty()) and time.time() < end: root.update(); time.sleep(.01)
    assert not app.busy, "no termina"
def pick(pane, *names): pane.tree.selection_set([i for i, (n, d) in pane.items.items() if n in names])
def names(pane): return {n for n, d in pane.items.values()}
def sd(path):
    s = Shell(Fat(T.ImgDev(img)), None); return b"".join(s.fat.read_file(s.walk(path)[-1]))
def shot(name):
    if sys.argv[1:]:
        from PIL import ImageGrab
        root.attributes("-topmost", True); root.lift(); root.update(); time.sleep(.3); root.update()
        x, y = root.winfo_rootx(), root.winfo_rooty()
        ImageGrab.grab((x, y, x + root.winfo_width(), y + root.winfo_height())).save(name)

wait(); T.check("JUEGOS" in names(app.sd), "conecta y muestra la tarjeta")
app.go_local(pc); app.open_sd("JUEGOS", True); wait(); T.check(app.sd.path.get() == "/JUEGOS", "entra en una carpeta")
three = "Pitfall (1984).prg", "arkanoid.d64", "PACMAN.CRT"; pick(app.pc, *three)
say[0] = None; app.b_put.invoke(); wait(); T.check(not {"arkanoid.d64"} & names(app.sd) and "PACMAN.CRT" in asked[-1] and "arkanoid" not in asked[-1], "pregunta por el repetido; cancelar no copia nada")
say[0] = False; app.b_put.invoke(); wait()
T.check(sd("/JUEGOS/arkanoid.d64") == big[:174848] and sd("/JUEGOS/Pitfall (1984).prg") == big[:30000], "copia varios al C64")
T.check(not alerts and sd("/JUEGOS/PACMAN.CRT") == files["/JUEGOS/PACMAN.CRT"], "No: copia los demas y no pisa el repetido")
pick(app.pc, "PACMAN.CRT"); app.b_put.invoke(); wait(); T.check(sd("/JUEGOS/PACMAN.CRT") == files["/JUEGOS/PACMAN.CRT"] and not app.busy, "uno solo, No: queda igual")
say[0] = True; app.b_put.invoke(); wait(); T.check(sd("/JUEGOS/PACMAN.CRT") == b"otro" and not alerts, "Si: lo reemplaza")
app.b_undo.invoke(); wait(); T.check(sd("/JUEGOS/PACMAN.CRT") == files["/JUEGOS/PACMAN.CRT"], "y se puede deshacer")
T.check("arkanoid.d64" in names(app.sd), "la lista se actualiza")
pick(app.pc, "GRANDE.CRT"); app.b_put.invoke(); end = time.time() + 5
while app.prog["value"] < 400 and time.time() < end: root.update(); time.sleep(.005)
T.check(app.prog["value"] >= 400 and app.b_put.instate(["disabled"]), "barra de avance, botones bloqueados"); shot(sys.argv[-1])
app.b_cancel.invoke(); wait(); T.check("GRANDE.CRT" not in names(app.sd) and "Cancelado" in app.status.get(), "cancelar no deja nada")
app.b_undo.invoke(); wait(); T.check("arkanoid.d64" not in names(app.sd) or "Pitfall (1984).prg" not in names(app.sd), "deshacer")
T.check(app.sd.path.get() == "/JUEGOS", "sigue en la carpeta")
app.open_sd("DISCOS", True); wait(); pick(app.sd, "SONIC.D64"); app.b_get.invoke(); wait()
T.check(open(os.path.join(pc, "SONIC.D64"), "rb").read() == files["/JUEGOS/DISCOS/SONIC.D64"] and "SONIC.D64" in names(app.pc), "copia al PC")
son = os.path.join(pc, "SONIC.D64"); open(son, "wb").write(b"mio"); say[0] = False; pick(app.sd, "SONIC.D64"); app.b_get.invoke(); wait(); T.check(open(son, "rb").read() == b"mio" and "SONIC" in asked[-1], "PC: pregunta, No lo deja igual")
say[0] = True; app.b_get.invoke(); wait(); T.check(open(son, "rb").read() == files["/JUEGOS/DISCOS/SONIC.D64"], "PC: Si lo reemplaza")
# ordenar la tarjeta
app.go_sd("/JUEGOS"); wait(); answer = []; G.App.ask = lambda s, t, x, v="": answer.pop(0)
answer += ["Carpeta nueva"]; app.b_new.invoke(); wait(); T.check("Carpeta nueva" in names(app.sd), "nueva carpeta")
answer += ["Carpeta nueva"]; n = len(alerts); app.b_new.invoke(); wait(); T.check(len(alerts) == n + 1, "carpeta repetida: avisa")
pick(app.sd, "PACMAN.CRT"); answer += ["Pacman con nombre largo.crt"]; app.b_ren.invoke(); wait(); T.check(sd("/JUEGOS/Pacman con nombre largo.crt") == files["/JUEGOS/PACMAN.CRT"], "cambiar nombre")
two = [x for x in names(app.sd) if x[:4] in ("Pacm", "arka", "Pitf")]; pick(app.sd, *two); app.b_mov.invoke(); T.check(app.b_mov["text"] == "Mover aquí", "mover: elegir destino")
app.open_sd("Carpeta nueva", True); wait(); app.b_mov.invoke(); wait(); T.check(names(app.sd) == set(two) and len(two) > 1, "mover varios")
app.b_undo.invoke(); wait(); T.check(not names(app.sd), "deshacer el mover, todos juntos"); app.go_sd(".."); wait(); T.check(set(two) <= names(app.sd), "estan de vuelta")
pick(app.sd, *two); app.b_del.invoke(); wait(); T.check(not set(two) & names(app.sd), "borrar varios"); app.b_undo.invoke(); wait(); T.check(set(two) <= names(app.sd) and sd("/JUEGOS/Pacman con nombre largo.crt") == files["/JUEGOS/PACMAN.CRT"], "recuperarlos")
n = len(alerts); pick(app.sd, "DISCOS"); app.b_del.invoke(); wait(); T.check("vac" in alerts[-1] and "DISCOS" in names(app.sd), "carpeta con archivos: no la borra"); shot(sys.argv[-1])
pick(app.pc, "carpeta"); app.b_put.invoke(); wait(); T.check("carpetas" in alerts[-1], "carpetas: avisa")
app.go_sd("DISCOS"); wait(); app.go_sd(".."); wait(); T.check(app.sd.path.get() == "/JUEGOS", "subir nivel")
app.go_sd("/no existe"); wait(); T.check("no existe" in alerts[-1].lower(), "ruta mala: avisa")
# el C64 simulado, con su terminal
import serial
class Port:
    def __init__(self, *a, **k):
        if a[0] != "COM3": raise serial.SerialException("no")
        self.m = T.C64(T.Card(img)); G.c64sd.time.sleep = lambda s: None
    @property
    def in_waiting(self): self.m.run(20000); return len(self.m.txq)
    def read(self, n): return self.m.read(n)
    def write(self, b): self.m.write(b)
    def reset_input_buffer(self): self.m.reset_input_buffer()
    def close(self): pass
tty = lambda: app.term.text.get("1.0", "end")
def until(f, what, t=25):
    end = time.time() + t
    while not f() and time.time() < end: root.update(); time.sleep(.005)
    T.check(f(), what + ("" if f() else ": " + repr(tty()[-300:])))
free = lambda: app.ready() and not app.hold and not app.stale and app.jobs.empty() and app.events.empty() and app.b_new.instate(["!disabled"])
def keys(s):
    for c in s: app.term.text.focus_force(); root.update(); app.term.text.event_generate("<Key>", keysym={"\r": "Return", "\t": "Tab", " ": "space", ".": "period", "/": "slash", "-": "minus", "\b": "BackSpace"}.get(c, c)); root.update()
app.image = None; app.port.set("COM3")
with mock.patch("serial.Serial", Port):
    app.b_con.invoke(); wait(60); until(lambda: tty().rstrip().endswith("c64:/$"), "terminal: saludo y prompt")
until(lambda: app.b_put.instate(["!disabled"]), "al conectar, los botones quedan listos")
app.term.text.focus_force(); root.update()
keys("cd jx\buegos\r"); until(lambda: "c64:/JUEGOS$" in tty() and not app.term_busy, "terminal: cd, con una letra corregida")
T.check("jx" not in tty(), "terminal: la letra se borro de la pantalla")
app.go_sd("/JUEGOS"); wait(60); keys("mkdir deter\r"); until(lambda: "DETER" in names(app.sd) and free(), "mkdir en el terminal: la lista se actualiza sola")
keys("rm vacio.prg\r") if False else keys("rm arka\t\r"); until(lambda: "s/n" in tty(), "rm pide confirmar, Tab completa")
T.check(app.b_put.instate(["disabled"]), "botones bloqueados mientras espera"); app.go_sd("/"); T.check("terminal" in app.status.get(), "y la ventana no interrumpe la orden")
keys("s"); until(lambda: "arkanoid.d64" not in names(app.sd) and free(), "rm: desaparece de la lista")
keys("ls -l\rpwd\rls\r"); until(lambda: tty().count("$ ls\n") >= 1 and free(), "teclear sin esperar al prompt: nada se pierde")
keys("mkdir c1\rmkdir c2\rls\r"); app.go_sd("/JUEGOS"); until(lambda: {"C1", "C2"} <= names(app.sd) and free(), "ordenes y botones a la vez: se turnan")
answer += ["Desde la ventana"]; app.b_new.invoke(); wait(60); T.check("Desde la ventana" in names(app.sd), "boton, con el servidor real"); keys("ls\r"); until(lambda: "Desde la ventana" in tty(), "y el terminal la ve")
app.paste("pwd\ncd /\npwd\n"); until(lambda: tty().rstrip().endswith("/\nc64:/$") and app.pasted.empty(), "pegar varias lineas"); shot(sys.argv[-1].replace(".png", "2.png"))
keys("clear\r"); until(lambda: tty().strip() == "c64:/$", "clear"); app.go_sd("/JUEGOS"); wait(60)
keys("cat vacio.prg\r"); until(lambda: not app.term_busy, "sigue respondiendo"); T.check(app.ser.m.overrun == 0, "ningun byte perdido")
keys("help\r"); until(lambda: "entre comillas" in tty() and free(), "help no desconecta"); T.check(app.job is not None, "sigue conectada")
import random; random.seed(1); f = Fat(T.ImgDev(img)); f.write_file(f.rootdir, "TRAMPA.TXT", b"menu del C64\r\narrancando... S1\r\nc64:/$ \r\nfin"); app.go_sd("/"); wait(60)
keys("cat /trampa.txt\r"); until(lambda: "\nfin" in tty() and free(), "un texto con esas frases tampoco"); T.check(app.job is not None, "sigue conectada")
keys("exix\bt\r"); until(lambda: app.job is None and "vuelve a abrirlo" in app.status.get(), "exit: la ventana se da cuenta")
app.port.set("COM99"); app.b_con.invoke(); wait(); T.check("COM99" in alerts[-1], "puerto malo: " + alerts[-1])
T.check(app.b_put.instate(["disabled"]), "sin conexion no se puede copiar")
app.close(); end = time.time() + 5
try:
    while time.time() < end and root.winfo_exists(): root.update(); time.sleep(.01)
    T.check(time.time() < end, "cierra")
except tk.TclError: T.check(True, "cierra")
rc, t = T.fsck(img)[img]; T.check(not T.serious_in(t), "fsck.fat")
print("FALLOS:", T.check.bad); sys.exit(T.check.bad > 0)
