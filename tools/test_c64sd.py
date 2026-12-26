"""Prueba SERVIDOR.PRG + c64sd.py sin placa: 6502 simulado (py65), SD por SPI y
UART con sus tiempos. Tarjetas creadas con pyfatfs.
    python -m pip install py65 pyfatfs "setuptools<81"
    bash tools/build_servidor.sh; python tools/test_c64sd.py [16|32|put16|put32]
Las pruebas put revisan las tarjetas con fsck.fat, por WSL.
"""
import io, os, random, subprocess, sys, tempfile, time, hashlib
from py65.devices.mpu6502 import MPU
sys.path.insert(0, os.path.dirname(__file__))
import c64sd
from c64sd import crc16, Link, Fat, Shell, Error

PRG = open(c64sd.PRG, "rb").read()
BYTE = 85                       # ciclos por byte del UART (PAL, el peor caso)


class Card:
    def __init__(self, img, sdhc=True):
        self.f, self.sdhc = open(img, "r+b"), sdhc
        self.wr, self.writes, self.flip = None, 0, 0
        self.q, self.cmd, self.idle, self.acmd = [], [], True, 0
        self.reads, self.pend = 0, False

    def xfer(self, b):
        if self.wr is not None:         # token, 512 datos, CRC
            if self.wr or b == 0xFE: self.wr.append(b)
            if len(self.wr) == 515:
                d = bytearray(self.wr[1:513]); self.writes += 1
                if self.flip == self.writes: d[7] ^= 1      # la tarjeta guarda mal
                self.f.seek(self.wa * 512 if self.sdhc else self.wa); self.f.write(d); self.f.flush()
                self.wr, self.q = None, [0xE5] + [0] * 300
            return 0xFF
        if self.cmd or (b & 0xC0) == 0x40:
            self.cmd.append(b)
            if len(self.cmd) == 6:
                self.run(self.cmd[0] & 63, int.from_bytes(bytes(self.cmd[1:5]), "big"))
                self.cmd = []
            return 0xFF
        r = self.q.pop(0) if self.q else 0xFF
        if self.pend and not self.q: self.pend, self.wr = False, []
        return r

    def run(self, c, a):
        if c == 0: self.q = [0xFF, 1]; self.idle = True
        elif c == 8: self.q = [0xFF, 1, 0, 0, 1, 0xAA] if self.sdhc else [0xFF, 5]
        elif c == 55: self.q = [0xFF, 1]
        elif c == 41: self.idle = False; self.q = [0xFF, 0]
        elif c == 58: self.q = [0xFF, 0, 0xC0, 0, 0, 0]
        elif c == 17:
            assert not self.idle
            self.f.seek(a * 512 if self.sdhc else a)
            d = self.f.read(512)
            self.reads += 1
            if len(d) < 512: self.q = [0xFF, 0x40]
            else: self.q = [0xFF, 0] + [0xFF] * 20 + [0xFE] + list(d) + list(crc16(d).to_bytes(2, "big"))
        elif c == 24: self.q, self.wr, self.wa = [0xFF, 0], None, a; self.pend = True
        else: raise AssertionError("orden SD no permitida: CMD%d" % c)   # p.ej. escribir


class C64:
    """La maquina, con la interfaz de un puerto serie."""
    def __init__(self, card):
        self.card, self.now, self.bad = card, 0, 0
        self.mem = m = bytearray(65536)
        m[0x801:0x801 + len(PRG) - 2] = PRG[2:]
        m[0xE000:0xFFFA] = b"\x60" * (0xFFFA - 0xE000)
        self.rxq, self.rxb, self.rxf, self.overrun = [], 0, 0, 0
        self.txq, self.txend, self.spi, self.fast, self.spiend = [], 0, 0, 0, 0
        self.noise = 0; self.rnd = random.Random(1)
        self.cpu = MPU(memory=self, pc=0x80D)
        self.run(400000)

    def __len__(self): return 65536

    def __getitem__(self, a):
        if isinstance(a, slice) or a >> 8 != 0xDE: return self.mem[a]
        a &= 255
        if a == 0: return self.spi
        if a == 2: return 0x60 if self.now >= self.spiend else 0
        if a == 9: return self.rxf | (self.now < self.txend)
        if a == 0x0A: return 0x64
        if a == 0x0E: self.rxf = 0; return self.rxb
        return 0

    def __setitem__(self, a, v):
        if a >> 8 != 0xDE: self.mem[a] = v; return
        a &= 255
        if a == 1: self.spi = self.card.xfer(v); self.spiend = self.now + (3 if self.fast else 33)
        elif a == 3: self.fast = v & 1
        elif a == 9:
            assert self.now >= self.txend, "byte pisado al enviar"
            self.txend = self.now + BYTE + 1
            if self.noise and self.rnd.random() < self.noise:
                if self.rnd.random() < .5: return       # byte perdido
                v ^= 1 << self.rnd.randrange(8)
            self.txq.append(v)

    def step(self):
        c = self.cpu.processorCycles
        self.cpu.step()
        self.now += self.cpu.processorCycles - c
        if self.now - self.bad >= 504: self.bad += 504; self.now += 43    # bad line
        while self.rxq and self.rxq[0][0] <= self.now:
            if self.rxf: self.overrun += 1
            self.rxb, self.rxf = self.rxq.pop(0)[1], 0x80

    def run(self, cycles):
        end = self.now + cycles
        while self.now < end: self.step()

    def read(self, n):
        end = self.now + 1000000
        while len(self.txq) < n and self.now < end: self.step()
        r, self.txq = bytes(self.txq[:n]), self.txq[n:]
        return r

    def write(self, b):
        t = max(self.now + 2000, self.rxq[-1][0] if self.rxq else 0)
        for x in b:
            t += BYTE
            if self.noise and self.rnd.random() < self.noise: x ^= 4
            self.rxq.append((t, x))

    def reset_input_buffer(self): self.txq = []


class ImgDev:
    def __init__(self, f, cut=None): self.f, self.cut, self.n = open(f, "r+b"), cut, 0
    def write(self, lba, d, progress=None):
        for i in range(0, len(d), 512):
            if self.n == self.cut: raise Error("corte")
            self.n += 1; self.f.seek(lba * 512 + i); self.f.write(d[i:i + 512]); self.f.flush()
    def read(self, lba, n=1): self.f.seek(lba * 512); return self.f.read(n * 512)


def make(path, ftype, mb, mbr):
    from pyfatfs.PyFat import PyFat
    from pyfatfs.PyFatFS import PyFatFS
    with open(path, "wb") as f: f.truncate(mb << 20)
    pf = PyFat(); pf.mkfs(path, ftype, size=mb << 20, label="C64"); pf.close()
    rnd, files = random.Random(mb), {}
    fs = PyFatFS(path)
    fs.makedirs("/JUEGOS/DISCOS"); fs.makedir("/Carpeta con nombre largo")
    def put(p, d): files[p] = d; fs.writebytes(p, d)
    put("/VACIO.PRG", b""); put("/UNO.PRG", b"\1"); put("/JUSTO.BIN", rnd.randbytes(512))
    put("/JUEGOS/PACMAN.CRT", rnd.randbytes(5000)); put("/JUEGOS/DISCOS/SONIC.D64", rnd.randbytes(20011))
    put("/Carpeta con nombre largo/Un nombre bien largo, con espacios.txt", b"hola\n" * 300)
    for i in range(150): put("/JUEGOS/DISCOS/F%03d.PRG" % i, b"%d" % i)
    a, b = b"", b""
    for i in range(6):                          # fragmentados
        x, y = rnd.randbytes(9000), rnd.randbytes(9000); a += x; b += y
        fs.appendbytes("/FRAGA.BIN", x) if i else fs.writebytes("/FRAGA.BIN", x)
        fs.appendbytes("/FRAGB.BIN", y) if i else fs.writebytes("/FRAGB.BIN", y)
    files["/FRAGA.BIN"], files["/FRAGB.BIN"] = a, b
    fs.remove("/UNO.PRG"); del files["/UNO.PRG"]
    fs.close()
    if mbr:
        d = open(path, "rb").read(); s = bytearray(512); s[0x1C2] = 0x0C
        s[0x1C6:0x1CA] = (63).to_bytes(4, "little"); s[510:] = b"\x55\xAA"
        open(path, "wb").write(bytes(s) + bytes(62 * 512) + d)
    return files


def tree(fat, d=None, pre=""):
    for e in fat.listdir(d or fat.rootdir):
        if e.is_dir: yield from tree(fat, e, pre + "/" + e.name)
        else: yield pre + "/" + e.name, e


def check(ok, what):
    print(("  OK   " if ok else "  MAL  ") + what)
    if not ok: check.bad += 1
check.bad = 0


def wsl(*a, inp=None):
    for _ in range(3):                  # WSL a veces tarda en arrancar
        r = subprocess.run(["wsl.exe", "-e", *a], capture_output=True)
        if b"W\0s\0l\0/" not in r.stdout + r.stderr: break
    return r.returncode, r.stdout.decode("utf8", "replace") + r.stderr.decode("utf8", "replace")


def lin(p): return "/mnt/" + p[0].lower() + p[2:].replace("\\", "/")


def fsck(*imgs):
    """Lineas de problemas que ve fsck.fat (Linux) en cada imagen."""
    out = {}
    for img in imgs:
        p = "/mnt/" + img[0].lower() + img[2:].replace("\\", "/")
        rc, t = wsl("/usr/sbin/fsck.fat", "-n", "-v", p)
        assert "clusters" in t, t
        out[img] = (rc, t)
    return out


def serious_in(t):
    return [l for l in t.splitlines() if any(w in l.lower() for w in (
        "shared", "bad ", "beyond", "contains a free", "size is", "invalid", "differ", "truncat"))]


def shape(fat):
    """Cadenas de todo el arbol: nada compartido ni fuera de lugar."""
    seen = set()
    def go(e):
        c = e.clus if e.clus else None
        while c is not None:
            assert 2 <= c < fat.nclus and c not in seen, "cluster compartido"
            seen.add(c); c = fat.next(c)
        if e.is_dir:
            for x in fat.listdir(e): go(x)
    go(fat.rootdir)


NAMES = ["SONICO.D64", "sonic2.d64", "Un nombre largo de verdad (v1.2).crt", "Un nombre largo de otra cosa.crt",
         "trece-letras!", "ExactoTreceLe.prg"[:13], "niño ñandú.prg", "a.b.c.d64", ".oculto", "JUEGO +1.PRG", "x" * 200 + ".prg"]


def put_tests(kind):
    import shutil
    tmp = tempfile.mkdtemp(prefix="c64put_"); img = os.path.join(tmp, "t.img"); rnd = random.Random(5)
    if kind == "put16": files = make(img, 16, 32, False)
    else:
        with open(img, "wb") as f: f.truncate(40 << 20)
        rc, t = wsl("/usr/sbin/mkfs.fat", "-F", "32", "-s", "1", "/mnt/" + img[0].lower() + img[2:].replace("\\", "/"))
        assert rc == 0, t
        from pyfatfs.PyFatFS import PyFatFS
        fs = PyFatFS(img); fs.makedirs("/JUEGOS/DISCOS"); fs.makedir("/Carpeta con nombre largo")
        files = {"/JUEGOS/A.PRG": rnd.randbytes(3000), "/B.PRG": rnd.randbytes(700)}
        for p, d in files.items(): fs.writebytes(p, d)
        fs.close()
    wsl("/usr/sbin/fsck.fat", "-a", lin(img)); check(fsck(img)[img][0] == 0, "tarjeta de partida limpia")
    dev = ImgDev(img); fat = Fat(dev); sh = Shell(fat, io.StringIO())
    def put(where, name, d):
        fat.write_file(sh.walk(where)[-1], name, d); files[(where if where != "/" else "") + "/" + name] = d
    for w in ("/", "/JUEGOS/DISCOS", "/Carpeta con nombre largo"):
        for n in NAMES: put(w, n, rnd.randbytes(rnd.choice([0, 1, 511, 512, 513, 2048, 5000, 70000])))
    for i in range(120): put("/JUEGOS", "Archivo numero %d.prg" % i, b"%d" % i)
    got = dict(tree(Fat(ImgDev(img))))
    check(set(got) == set(files), "%d archivos subidos, arbol correcto" % (len(files)))
    f2 = Fat(ImgDev(img)); shape(f2)
    check(all(b"".join(f2.read_file(e)) == files[p] for p, e in got.items()), "contenidos iguales, tambien los de antes")
    rc, t = fsck(img)[img]
    check(rc == 0, "fsck.fat: ningun problema")
    if rc: print(t)
    for n in ("SONICO.D64", "sonico.d64", "UNNOMB~1.CRT"):
        try: fat.write_file(fat.rootdir, n, b"x"); check(False, "no reemplaza " + n)
        except Error: check(True, "no reemplaza " + n)
    before = hashlib.md5(open(img, "rb").read()).digest()
    try: fat.write_file(fat.rootdir, "GRANDE.BIN", bytes(45 << 20)); check(False, "sin espacio")
    except Error as e: check(before == hashlib.md5(open(img, "rb").read()).digest(), "sin espacio: avisa y no toca nada")
    # corte en cada escritura posible, agrandando la carpeta
    dev.f.close(); cutimg = os.path.join(tmp, "cut.img"); new = rnd.randbytes(5000); bad = k = undone = undobad = 0; samples = []
    where = "/JUEGOS/DISCOS"
    for name in ("Archivo que se corta a la mitad.prg", "OTRO CORTE.D64"):
        k = 0; img_f = open(img, "rb"); fat = Fat(ImgDev(img)); dirclus = []
        for pth in ("/", "/JUEGOS", "/JUEGOS/DISCOS"):
            c = Shell(fat, None).walk(pth)[-1].clus or None
            while c is not None: dirclus.append(c); c = fat.next(c)
        fat.dev.f.close()
        while True:
            shutil.copyfile(img, cutimg); d = ImgDev(cutimg, k); f = Fat(d); f.undo_dir = os.path.join(tmp, "u%s%d" % (name[0], k)); s = Shell(f, io.StringIO()); full = False
            try: f.write_file(s.walk(where)[-1], name, new); full = True
            except Error as e: assert "corte" in str(e), e
            d.f.close(); f = Fat(ImgDev(cutimg)); g = dict(tree(f)); shape(f)
            extra = set(g) - set(files)
            ok = set(files) <= set(g) and len(extra) <= 1 and all(b"".join(f.read_file(g[x])) == new for x in extra)
            ok = ok and all(b"".join(f.read_file(g[p])) == files[p] for p in list(files)[:12])
            bad += not ok
            f.dev.f.close()
            d2 = ImgDev(cutimg); f = Fat(d2); f.undo_dir = os.path.join(tmp, "u%s%d" % (name[0], k))
            if os.path.isdir(f.undo_dir):               # deshacer desde cualquier corte
                f.undo(); undone += 1
                for a, b in ((0, fat.data), *[(fat.data + (c - 2) * fat.spc, fat.spc) for c in dirclus]):
                    d2.f.seek(a * 512); img_f.seek(a * 512); undobad += d2.f.read(b * 512) != img_f.read(b * 512)
            d2.f.close()
            if k % 5 == 0: rc, t = fsck(cutimg)[cutimg]; samples.append(t)
            k += 1
            if full: break
        # llena la carpeta para que el segundo caso la agrande
        if name.startswith("Arch"):
            dev = ImgDev(img); fat = Fat(dev); sh = Shell(fat, io.StringIO())
            while True:
                dd = sh.walk(where)[-1]; fat.refresh(); n0 = sum(len(b) for _, b in fat._dir_sectors(dd))
                used = sum(b[o] not in (0,) for _, b in fat._dir_sectors(dd) for o in range(0, 512, 32))
                if used >= n0 // 32 - 1: break
                put(where, "R%05d.PRG" % len(files), b"r")
            dev.f.close()
    check(bad == 0, "corte en cada escritura: nada danado (%d puntos)" % k)
    serious = [l for t in samples for l in serious_in(t)
               if l.strip() != "FATs differ but appear to be intact."]     # corte entre las dos copias
    check(undone and not undobad, "deshacer desde cada corte: tabla y carpetas identicas a antes (%d veces)" % undone)
    check(not serious, "fsck.fat en cortes de muestra: solo espacio perdido" + "".join("\n    " + x for x in serious[:5]))
    # por el 6502
    card = Card(img); m = C64(card); link = Link(m); c64sd.time.sleep = lambda s: m.run(int(s * 985248))
    link.start(); fat = Fat(link); sh = Shell(fat, io.StringIO()); pc = os.path.join(tmp, "Mi juego nuevo.prg")
    data = rnd.randbytes(12000); open(pc, "wb").write(data); t = m.now; sh.run(["put", pc, "juegos/discos"])
    check(True, "subido por el 6502, %.1f KB/s con carpetas y FAT" % (len(data) / 1024 / ((m.now - t) / 985248)))
    n = card.writes
    for bad_dest in ("juegoz", "/juegos/nada/", "/nada/x.prg", "/juegos/discos/mi juego nuevo.prg"):
        try: sh.run(["put", pc, bad_dest]); check(False, "destino malo: " + bad_dest)
        except Error as e: check(card.writes == n, "destino malo, no escribe: " + str(e))
    sh.run(["put", pc, "/juegos/otro.prg"]); check(sh.walk("/juegos/otro.prg")[-1].size == len(data), "subir con otro nombre")
    free = fat._alloc(64); assert free[-1] - free[0] == 63; t = m.now       # solo escribir datos, sin huella
    link.write(fat.data + (free[0] - 2) * fat.spc, rnd.randbytes(32 * 512)); s = (m.now - t) / 985248
    check(True, "escritura verificada, %.1f KB/s" % (16 / s))
    fat.undo_dir = os.path.join(tmp, "u"); h = hashlib.md5(open(img, "rb").read(fat.data * 512)).digest()
    fat.write_file(sh.walk("/juegos")[-1], "PARA DESHACER.BIN", data[:6000]); sh.run(["undo"])
    check(h == hashlib.md5(open(img, "rb").read(fat.data * 512)).digest(), "deshacer por el 6502")
    try: sh.run(["undo"]); check(False, "sin mas que deshacer")
    except Error as e: check("nada" in str(e), "sin mas que deshacer")
    fat.write_file(sh.walk("/juegos")[-1], "UNO MAS.BIN", b"1"); fat.undo_dir = None
    fat.write_file(sh.walk("/juegos")[-1], "OTRO MAS.BIN", b"1"); fat.undo_dir = os.path.join(tmp, "u")
    try: fat.undo(); check(False, "no deshace si hubo cambios despues")
    except Error as e: check("segur" in str(e), "no deshace si hubo cambios despues")
    def screen(row): return "".join(chr(b & 63 | (0 if b & 32 else 64)) for b in m.mem[0x400 + row * 40:0x428 + row * 40])
    rec = int(screen(18).split()[1])
    sh.run(["put", pc, "/juegos/pantalla.prg"])
    check("ARCHIVO RECIBIDO" in screen(8) and "PANTALLA.PRG" in screen(10) and "12 DE     12 KB" in screen(14), "pantalla: " + " / ".join(screen(r).strip() for r in (8, 10, 14, 18)))
    check(all(b == 0xA0 for b in m.mem[0x400 + 485:0x400 + 515]), "pantalla: barra completa")
    sh.run(["get", "/juegos/pantalla.prg", os.path.join(tmp, "baja")])
    check("ARCHIVO ENVIADO" in screen(8) and screen(18).split() == ["RECIBIDOS:", str(rec + 1), "ENVIADOS:", "1"], "pantalla: contadores")
    check(link.retries == 0, "sin repeticiones hasta aqui")
    m.noise = .0003; card.flip = card.writes + 5; n = link.retries
    fat.write_file(sh.walk("/juegos")[-1], "RUIDO.BIN", data[:6000]); m.noise = 0
    check(link.retries > n, "ruido y una escritura mal guardada: %d repeticiones" % (link.retries - n))
    f = Fat(ImgDev(img)); s = Shell(f, io.StringIO()); shape(f)
    check(b"".join(f.read_file(s.walk("/juegos/discos/mi juego nuevo.prg")[-1])) == data and
          b"".join(f.read_file(s.walk("/juegos/ruido.bin")[-1])) == data[:6000], "los dos iguales en la tarjeta")
    check(m.overrun == 0, "ningun byte perdido al recibir")
    rc, t = fsck(img)[img]; check(rc in (0, 1) and not serious_in(t), "fsck.fat al final" + ("" if rc == 0 else t))
    print("FALLOS: %d" % check.bad); return check.bad


def main():
    if sys.argv[1:] and sys.argv[1].startswith("put"): return put_tests(sys.argv[1])
    tmp = tempfile.mkdtemp(prefix="c64sd_")
    for ftype, mb, mbr, sdhc in ((16, 32, False, False), (32, 64, True, True)):
        if sys.argv[1:] and str(ftype) not in sys.argv[1:]: continue
        img = os.path.join(tmp, "fat%d.img" % ftype)
        files = make(img, ftype, mb, mbr)
        print("FAT%d %d MB%s" % (ftype, mb, " con MBR" if mbr else ""))
        fat = Fat(ImgDev(img)); got = dict(tree(fat))
        check(fat.is32 == (ftype == 32), "tipo de FAT reconocido")
        check(set(got) == set(files), "arbol completo, %d archivos" % len(files))
        check(all(b"".join(fat.read_file(e)) == files[p] for p, e in got.items()), "contenidos iguales")
        card = Card(img, sdhc); m = C64(card); c64sd.time.sleep = lambda s: m.run(int(s * 985248)); link = Link(m)
        check(link.start() == c64sd.SERVER, "servidor responde")
        t = m.now; sh = Shell(Fat(link), io.StringIO())
        big = sh.walk("/fraga.bin")[-1]; r = card.reads; t = m.now
        d = b"".join(sh.fat.read_file(big)); s = (m.now - t) / 985248
        check(d == files["/FRAGA.BIN"] and link.retries == 0, "archivo por el 6502, %.1f KB/s" % (len(d) / 1024 / s))
        sh.run(["cd", "juegos/discos"]); check(sh.cwd() == "/JUEGOS/DISCOS", "cd")
        out = os.path.join(tmp, "s%d.d64" % ftype); sh.run(["get", "sonic.d64", out])
        check(open(out, "rb").read() == files["/JUEGOS/DISCOS/SONIC.D64"], "get")
        try: sh.run(["get", "sonic.d64", out]); check(False, "no reemplaza")
        except Error: check(True, "no reemplaza un archivo del PC")
        m.noise = .0005; n = link.retries
        e = sh.walk("/juegos/pacman.crt")[-1]
        check(b"".join(sh.fat.read_file(e)) + b"".join(sh.fat.read_file(big)) ==
              files["/JUEGOS/PACMAN.CRT"] + files["/FRAGA.BIN"] and link.retries > n,
              "con ruido en el cable, %d repeticiones" % (link.retries - n))
        m.noise = 0
        try: link.read(mb * 2048 + 200); check(False, "sector inexistente")
        except Error as x: check("tarjeta" in str(x), "sector inexistente: " + str(x))
        m.mem[0x4000:0x5000] = bytes(4096)
        check(link.update(PRG) == c64sd.SERVER, "actualizar el servidor por el cable")
        check(m.overrun == 0, "ningun byte perdido al recibir")
        check(link.read(0) == ImgDev(img).read(0), "sigue leyendo despues")
    print("FALLOS: %d" % check.bad)
    return check.bad


if __name__ == "__main__":
    sys.exit(main() > 0)
