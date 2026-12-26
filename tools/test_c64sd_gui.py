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
mock.patch.object(G.messagebox, "askyesno", lambda *a, **k: True).start()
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
pick(app.pc, "Pitfall (1984).prg", "arkanoid.d64", "PACMAN.CRT"); app.b_put.invoke(); wait()
T.check(sd("/JUEGOS/arkanoid.d64") == big[:174848] and sd("/JUEGOS/Pitfall (1984).prg") == big[:30000], "copia varios al C64")
T.check(len(alerts) == 1 and "PACMAN" in alerts[0] and sd("/JUEGOS/PACMAN.CRT") == files["/JUEGOS/PACMAN.CRT"], "avisa del repetido y no lo pisa")
T.check("arkanoid.d64" in names(app.sd), "la lista se actualiza")
pick(app.pc, "GRANDE.CRT"); app.b_put.invoke(); end = time.time() + 5
while app.prog["value"] < 400 and time.time() < end: root.update(); time.sleep(.005)
T.check(app.prog["value"] >= 400 and app.b_put.instate(["disabled"]), "barra de avance, botones bloqueados"); shot(sys.argv[-1])
app.b_cancel.invoke(); wait(); T.check("GRANDE.CRT" not in names(app.sd) and "Cancelado" in app.status.get(), "cancelar no deja nada")
app.b_undo.invoke(); wait(); T.check("arkanoid.d64" not in names(app.sd) or "Pitfall (1984).prg" not in names(app.sd), "deshacer")
T.check(app.sd.path.get() == "/JUEGOS", "sigue en la carpeta")
app.open_sd("DISCOS", True); wait(); pick(app.sd, "SONIC.D64"); app.b_get.invoke(); wait()
T.check(open(os.path.join(pc, "SONIC.D64"), "rb").read() == files["/JUEGOS/DISCOS/SONIC.D64"] and "SONIC.D64" in names(app.pc), "copia al PC")
n = len(alerts); pick(app.sd, "SONIC.D64"); app.b_get.invoke(); wait(); T.check(len(alerts) == n + 1, "no pisa archivos del PC")
pick(app.pc, "carpeta"); app.b_put.invoke(); wait(); T.check("carpetas" in alerts[-1], "carpetas: avisa")
app.go_sd(".."); wait(); T.check(app.sd.path.get() == "/JUEGOS", "subir nivel")
app.go_sd("/no existe"); wait(); T.check("no existe" in alerts[-1].lower(), "ruta mala: avisa")
app.image = None; app.port.set("COM99"); app.b_con.invoke(); wait(); T.check("COM99" in alerts[-1], "puerto malo: " + alerts[-1])
T.check(app.b_put.instate(["disabled"]), "sin conexion no se puede copiar")
app.close(); end = time.time() + 5
try:
    while time.time() < end and root.winfo_exists(): root.update(); time.sleep(.01)
    T.check(time.time() < end, "cierra")
except tk.TclError: T.check(True, "cierra")
rc, t = T.fsck(img)[img]; T.check(not T.serious_in(t), "fsck.fat")
print("FALLOS:", T.check.bad); sys.exit(T.check.bad > 0)
