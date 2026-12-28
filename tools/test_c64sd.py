"""Prueba SERVIDOR.PRG + c64sd.py sin placa: 6502 simulado (py65), SD por SPI y
UART con sus tiempos. Tarjetas creadas con pyfatfs.
    python -m pip install py65 pyfatfs "setuptools<81"
    bash tools/build_servidor.sh; python tools/test_c64sd.py [16|32|put16|put32|sh16|sh32|cut16|cut32|ed16|ed32]
Las pruebas put (PC) y sh (terminal) revisan las tarjetas con fsck.fat, por WSL.
"""
import io, os, random, subprocess, sys, tempfile, time, hashlib
from py65.devices.mpu6502 import MPU
sys.path.insert(0, os.path.dirname(__file__))
import c64sd
from c64sd import crc16, Link, Fat, Shell, Error

PRG = open(c64sd.PRG, "rb").read()
BYTE = 85                       # ciclos por byte del UART (PAL, el peor caso)


class PowerCut(Exception): pass


class Card:
    def __init__(self, img, sdhc=True):
        self.f, self.sdhc = open(img, "r+b"), sdhc
        self.wr, self.writes, self.flip, self.cut = None, 0, 0, None
        self.q, self.cmd, self.idle, self.acmd = [], [], True, 0
        self.reads, self.pend = 0, False

    def xfer(self, b):
        if self.wr is not None:         # token, 512 datos, CRC
            if self.wr or b == 0xFE: self.wr.append(b)
            if len(self.wr) == 515:
                if self.writes == self.cut: raise PowerCut()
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
        self.ps, self.da = bytearray(0x400000), 0          # PSRAM die 1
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
        if a == 0x13: v = self.ps[self.da]; self.da += 1; return v
        return 0

    def __setitem__(self, a, v):
        if a >> 8 != 0xDE: self.mem[a] = v; return
        a &= 255
        if a == 1: self.spi = self.card.xfer(v); self.spiend = self.now + (3 if self.fast else 33)
        elif a == 3: self.fast = v & 1
        elif a == 0x10: self.da = self.da & 0x3FFF00 | v
        elif a == 0x11: self.da = self.da & 0x3F00FF | v << 8
        elif a == 0x12: self.da = self.da & 0xFFFF | (v & 63) << 16
        elif a == 0x13: self.ps[self.da] = v; self.da += 1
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
    print(("  OK   " if ok else "  MAL  ") + what, flush=True)
    if not ok: check.bad += 1
check.bad = 0


def wsl(*a, inp=None):
    for _ in range(3):                  # WSL a veces tarda en arrancar
        r = subprocess.run(["wsl.exe", "-e", *a], capture_output=True)
        if r.stdout and b"W\0s\0l\0/" not in r.stdout + r.stderr: break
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
    sh.confirm = lambda q: True; pc2 = os.path.join(tmp, "v2.prg"); open(pc2, "wb").write(data[:5000]); sh.run(["put", pc2, "/juegos/otro.prg"])
    check(b"".join(fat.read_file(sh.walk("/juegos/otro.prg")[-1])) == data[:5000], "reemplazar por el 6502")
    m.noise = .0003; card.flip = card.writes + 5; n = link.retries
    fat.write_file(sh.walk("/juegos")[-1], "RUIDO.BIN", data[:6000]); m.noise = 0
    check(link.retries > n, "ruido y una escritura mal guardada: %d repeticiones" % (link.retries - n))
    f = Fat(ImgDev(img)); s = Shell(f, io.StringIO()); shape(f)
    check(b"".join(f.read_file(s.walk("/juegos/discos/mi juego nuevo.prg")[-1])) == data and
          b"".join(f.read_file(s.walk("/juegos/ruido.bin")[-1])) == data[:6000], "los dos iguales en la tarjeta")
    check(m.overrun == 0, "ningun byte perdido al recibir")
    rc, t = fsck(img)[img]; check(rc in (0, 1) and not serious_in(t), "fsck.fat al final" + ("" if rc == 0 else t))
    print("FALLOS: %d" % check.bad); return check.bad


def edit_tests(ft):
    """Crear, borrar, renombrar, mover y deshacer desde el PC."""
    import shutil
    tmp = tempfile.mkdtemp(prefix="c64ed_"); img = os.path.join(tmp, "t.img"); rnd = random.Random(3)
    with open(img, "wb") as f: f.truncate(40 << 20)
    rc, x = wsl("/usr/sbin/mkfs.fat", "-F", str(ft), "-s", "1" if ft == 32 else "4", lin(img)); assert rc == 0, x
    files, dirs = {}, set(); undo = os.path.join(tmp, "undo")
    dev = ImgDev(img); fat = Fat(dev); fat.undo_dir = undo; s = Shell(fat, io.StringIO()); s.confirm = lambda q: True
    def state(path=img):
        f = Fat(ImgDev(path)); shape(f); g, ds = {}, set()
        def go(d, p):
            for e in f.listdir(d):
                if e.is_dir: ds.add(p + "/" + e.name); go(e, p + "/" + e.name)
                else: g[p + "/" + e.name] = b"".join(f.read_file(e))
        go(f.rootdir, ""); f.dev.f.close(); return g, ds
    def ok(what): got = state(); check(got == (files, dirs), what + ("" if got == (files, dirs) else " %s %s" % (set(got[0]) ^ set(files), got[1] ^ dirs)))
    def err(cmd, word):
        n = dev.n
        try: s.run(cmd); check(False, "%s: no aviso" % cmd)
        except Error as e: check(word in str(e) and dev.n == n, "%s: %s" % (" ".join(cmd), e))
    def put(p, d): fat.write_file(s.walk(os.path.dirname(p))[-1], os.path.basename(p), d); files[p] = d
    def meta(path=img): return hashlib.md5(open(path, "rb").read(fat.data * 512)).digest()
    s.run(["mkdir", "JUEGOS"]); s.run(["mkdir", "Una carpeta con nombre largo"]); s.run(["mkdir", "juegos/sub"]); dirs |= {"/JUEGOS", "/Una carpeta con nombre largo", "/JUEGOS/sub"}
    ok("crear carpetas, tambien con nombre largo"); err(["mkdir", "juegos"], "existe"); err(["mkdir", "nada/x"], "no existe"); err(["mkdir", "a:b"], "no valido")
    put("/A.PRG", rnd.randbytes(9000)); put("/Un archivo largo.d64", rnd.randbytes(5000)); put("/JUEGOS/B.PRG", b"b"); put("/VACIO.PRG", b"")
    s.run(["mv", "a.prg", "C.PRG"]); files["/C.PRG"] = files.pop("/A.PRG"); ok("renombrar corto a corto")
    s.run(["mv", "c.prg", "Ahora es un nombre largo.prg"]); files["/Ahora es un nombre largo.prg"] = files.pop("/C.PRG"); ok("corto a largo")
    s.run(["mv", "ahora es un nombre largo.prg", "Otro nombre, todavia bastante mas largo que antes.prg"]); files["/Otro nombre, todavia bastante mas largo que antes.prg"] = files.pop("/Ahora es un nombre largo.prg"); ok("largo a mas largo")
    s.run(["mv", "Un archivo largo.d64", "un ARCHIVO largo.d64"]); files["/un ARCHIVO largo.d64"] = files.pop("/Un archivo largo.d64"); ok("solo mayusculas")
    s.run(["mv", "un archivo largo.d64", "juegos/sub"]); files["/JUEGOS/sub/un ARCHIVO largo.d64"] = files.pop("/un ARCHIVO largo.d64"); ok("mover con nombre largo")
    s.run(["mv", "juegos/sub", "Una carpeta con nombre largo/SUB2"]); files["/Una carpeta con nombre largo/SUB2/un ARCHIVO largo.d64"] = files.pop("/JUEGOS/sub/un ARCHIVO largo.d64"); dirs -= {"/JUEGOS/sub"}; dirs |= {"/Una carpeta con nombre largo/SUB2"}; ok("mover una carpeta con otro nombre")
    s.run(["mv", "juegos", "Mis juegos"]); dirs -= {"/JUEGOS"}; dirs |= {"/Mis juegos"}; files["/Mis juegos/B.PRG"] = files.pop("/JUEGOS/B.PRG"); ok("renombrar una carpeta")
    s.run(["mv", "mis juegos", "MIS juegos"]); s.run(["mv", "mis juegos", "Mis juegos"]); ok("carpeta, solo mayusculas")
    err(["mv", "Una carpeta con nombre largo", "Una carpeta con nombre largo/sub2"], "dentro de si misma"); err(["mv", "vacio.prg", "mis juegos/b.prg"], "ya existe"); err(["rm", "Mis juegos"], "no esta vacia"); err(["rm", "nada"], "no existe")
    rc, x = fsck(img)[img]; check(rc == 0, "fsck.fat: ningun problema" + ("" if rc == 0 else x))
    # reemplazar
    loc = os.path.join(tmp, "Otro.bin"); big = "/Otro nombre, todavia bastante mas largo que antes.prg"
    def rep(p, d):
        open(loc, "wb").write(d); h, was = meta(), files[p]; s.run(["put", loc, p.lower()]); files[p] = d; ok("reemplazar %s: de %d a %d bytes" % (p[-12:], len(was), len(d)))
        rc, x = fsck(img)[img]; check(rc == 0, "  fsck.fat" + ("" if rc == 0 else x)); s.run(["undo"]); files[p] = was; ok("  deshecho"); check(meta() == h, "  tabla identica"); s.run(["put", loc, p]); files[p] = d; ok("  otra vez")
    for p, n in ((big, 30000), (big, 700), (big, 0), (big, 9000), ("/VACIO.PRG", 3000), ("/VACIO.PRG", 0), ("/Mis juegos/B.PRG", 600)): rep(p, rnd.randbytes(n))
    s.confirm = lambda q: False; err(["put", loc, big], "no lo reemplazo"); s.confirm = lambda q: True; ok("si dice que no, queda igual")
    err(["put", loc, "/VACIO.PRG/x.prg"], "no es una carpeta"); open(loc, "wb").write(bytes(45 << 20)); err(["put", loc, big], "espacio"); ok("sin espacio: queda el viejo")
    # deshacer
    h = meta(); s.run(["rm", "Otro nombre, todavia bastante mas largo que antes.prg"]); k = "/Otro nombre, todavia bastante mas largo que antes.prg"; d = files.pop(k); ok("borrar")
    rc, x = fsck(img)[img]; check(rc == 0, "fsck.fat despues de borrar"); s.run(["undo"]); files[k] = d; ok("recuperar lo borrado"); check(meta() == h, "tabla identica")
    for c in (["mkdir", "nueva"], ["mv", "vacio.prg", "Un nombre muy pero muy largo.prg"], ["mv", "mis juegos", "Una carpeta con nombre largo"]):
        s.run(c); check(state() != (files, dirs), " ".join(c)); s.run(["undo"]); ok("  deshecho"); check(meta() == h, "  tabla identica")
    fat.group = True; fat.log = None; s.run(["rm", "vacio.prg", "mis juegos/b.prg", "Otro nombre, todavia bastante mas largo que antes.prg"]); fat.group = False
    check(len(state()[0]) == len(files) - 3, "borrar varios"); s.run(["undo"]); ok("recuperarlos juntos"); check(meta() == h, "tabla identica")
    s.run(["rm", k]); files.pop(k); fat.write_file(fat.rootdir, "NUEVO.BIN", b"x" * 9000); files["/NUEVO.BIN"] = b"x" * 9000; s.run(["undo"]); files.pop("/NUEVO.BIN"); ok("deshacer una subida posterior")
    try: s.run(["undo"]); check(state() == (files, dirs), "undo mas atras")
    except Error as e: check(True, "lo borrado antes de una subida ya no se recupera: " + str(e))
    ok("y no se restauro nada danado")
    for i in range(40): put("/Mis juegos/Relleno con nombre largo %02d.prg" % i, b"r")
    ok("carpeta grande"); dev.f.close()
    # cortes
    bad = pts = un = 0; serious = set()
    A = "Mis juegos/Relleno con nombre largo 07.prg"
    new = rnd.randbytes(7000); open(loc, "wb").write(new)
    for c in (["put", loc, "/Mis juegos/B.PRG"], ["put", loc, "/VACIO.PRG"], ["mkdir", "Carpeta nueva con nombre largo"], ["rm", "Una carpeta con nombre largo/sub2/un archivo largo.d64"], ["mv", A, "/"], ["mv", A, "Mis juegos/corto.prg"],
              ["mv", A, "Mis juegos/Relleno con otro nombre bastante mas largo que el anterior 07.prg"], ["mv", "Una carpeta con nombre largo/sub2", "Mis juegos"], ["mkdir", "mis juegos/x1"]):
        k = 0
        while True:
            cut = os.path.join(tmp, "cut.img"); shutil.copyfile(img, cut); d = ImgDev(cut, k); f = Fat(d); f.undo_dir = os.path.join(tmp, "u%d" % pts); q = Shell(f, io.StringIO()); q.confirm = lambda _: True; full = False
            try: q.run(c); full = True
            except Error as e: assert "corte" in str(e), (c, e)
            d.f.close(); g = Fat(ImgDev(cut)); now = {p: b"".join(g.read_file(e)) for p, e in tree(g)}; g.dev.f.close()
            want = sorted(files.values()) if c[0] != "rm" else sorted(v for p, v in files.items() if "sub2" not in p.lower())
            have = list(now.values()); okk = True
            if c[0] == "put": want = sorted(v for p, v in files.items() if p != c[2]); okk = set(now) == set(files) and now[c[2]] in (files[c[2]], new) and (not full or now[c[2]] == new)
            for v in want:
                if v in have: have.remove(v)
                else: okk = False
            bad += not okk; pts += 1
            if not okk: print("   corte malo:", c, k)
            if (k % 3 == 0 or full) and c[0] != "mv": serious |= {(c[0], l) for l in serious_in(fsck(cut)[cut][1]) if "appear to be intact" not in l}
            if full: r, x = fsck(cut)[cut]; bad += r != 0; r and print(c, x)
            if os.path.isdir(f.undo_dir):
                g = Fat(ImgDev(cut)); g.undo_dir = f.undo_dir; g.undo(); g.dev.f.close(); un += 1; okk = state(cut) == (files, dirs) and meta(cut) == meta(); bad += not okk
                if not okk: print("   mal deshecho:", c, k)
            k += 1
            if full: break
    check(not bad, "corte en cada escritura: ningun archivo perdido (%d puntos)" % pts); check(un and not bad, "deshacer desde cada corte: todo como antes (%d veces)" % un)
    check(not serious, "fsck.fat en los cortes" + "".join("\n    %s %s" % x for x in serious))
    print("FALLOS: %d" % check.bad); return check.bad


class Term:
    """Una persona en un terminal."""
    def __init__(self, m): self.m, self.pre = m, "$ "

    def text(self, s, secs=30, end=None):
        m, out = self.m, b""
        m.write(s.encode()); lim = m.now + int(secs * 985248); end = (end or self.pre).encode()
        n = len(m.rxq)
        while m.now < lim:
            m.step()
            if m.txq:
                out += bytes(m.txq); m.txq.clear()
                if not m.rxq and out.endswith(end): break
        else: raise AssertionError("sin respuesta a %r: %r" % (s, out[-200:]))
        return out.decode("utf8", "replace")

    def cmd(self, s, **k):
        """La respuesta, sin el eco ni el prompt."""
        o = self.text(s + "\r", **k)
        assert o.startswith(s + "\r\n"), (s, o)
        return o[len(s) + 2:].rsplit("c64:", 1)[0].strip()

    def rm(self, s):
        self.text("rm " + s + "\r", end="s/n "); return self.text("s")


def clone(m, img):
    c = C64.__new__(C64); c.__dict__.update(m.__dict__)
    c.mem, c.ps, c.rxq, c.txq = bytearray(m.mem), m.ps, [], []
    k = Card(img, m.card.sdhc); k.idle = False; c.card = k
    c.cpu = MPU(memory=c, pc=m.cpu.pc)
    for r in ("a", "x", "y", "sp", "p", "processorCycles"): setattr(c.cpu, r, getattr(m.cpu, r))
    return c


def cut_tests(m, t, img, tmp, files, ft):
    import shutil
    bad = pts = 0; worst = set()
    prep = {"rm": "rm juego.prg", "cp": "cp juego.prg mas", "mv": "mv juego.prg mas", "mkdir": "mkdir nueva", "mvd": "mv mas llena", "ren": "mv juego.prg cambiado.prg"}
    if ft == 32: prep["crece"] = None
    for name, line in prep.items():
        k = 0
        if name == "crece":                             # justo al agrandar la carpeta
            f = Fat(ImgDev(img)); d = [e for e in f.listdir(f.rootdir) if e.name == "MAS"][0]; f.dev.f.close()
            for i in range(13): t.cmd("cp texto.txt mas/z%d.txt" % i); files["/MAS/Z%d.TXT" % i] = files["/TEXTO.TXT"]
            line = "cp texto.txt mas/z99.txt"
        while True:
            cut = os.path.join(tmp, "cut.img"); shutil.copyfile(img, cut); c = clone(m, cut); c.card.cut = k; u = Term(c); full = False
            try:
                if name == "rm": u.rm("juego.prg")
                else: r = u.cmd(line); assert r == "", (line, r)
                full = True
            except PowerCut: pass
            c.card.f.close(); f = Fat(ImgDev(cut)); g = {p: b"".join(f.read_file(e)) for p, e in tree(f)}; f.dev.f.close()
            base = {p: d for p, d in files.items() if not (p == "/JUEGO.PRG" or (name == "mvd" and p.startswith("/MAS/")))}
            ok = all(g.get(p) == d for p, d in base.items())
            if name in ("mv", "ren", "mvd"):            # el movido: en alguno de los dos lugares, entero
                src = {p: d for p, d in files.items() if p not in base}
                for p, d in src.items():
                    q = {"mv": "/MAS/JUEGO.PRG", "ren": "/CAMBIADO.PRG", "mvd": "/LLENA" + p}[name]
                    ok = ok and d in (g.get(p), g.get(q))
            elif name != "rm": ok = ok and g.get("/JUEGO.PRG") == files["/JUEGO.PRG"]
            pts += 1; bad += not ok
            if not ok: print("   corte malo:", name, k)
            if not full and k % 4 == 0 or full: worst |= {(name, l.strip()) for l in serious_in(fsck(cut)[cut][1]) if "appear to be intact" not in l}
            k += 1
            if full: break
    check(not bad, "corte de energia en cada escritura: ningun archivo perdido (%d puntos)" % pts)
    worst = {w for w in worst if w[0] not in ("mv", "mvd")}
    check(not worst, "fsck.fat en los cortes" + "".join("\n     %s: %s" % w for w in sorted(worst)[:8]))
    print("FALLOS: %d" % check.bad); return check.bad


def sh_tests(kind):
    import shutil
    tmp = tempfile.mkdtemp(prefix="c64sh_"); img = os.path.join(tmp, "t.img"); rnd = random.Random(9)
    ft = int(kind[-2:]); cuts = kind[:3] == "cut"
    if ft == 16: files = make(img, 16, 32, False)
    else:
        with open(img, "wb") as f: f.truncate(40 << 20)
        rc, t = wsl("/usr/sbin/mkfs.fat", "-F", "32", "-s", "1", lin(img)); assert rc == 0, t
        files = {}
    wsl("/usr/sbin/fsck.fat", "-a", lin(img))
    dev = ImgDev(img); fat = Fat(dev); s = Shell(fat, io.StringIO())
    def seed(where, name, d):
        fat.write_file(s.walk(where)[-1], name, d); files[(where if where != "/" else "") + "/" + name] = d
    psize = 9000 if ft == 16 else 3000
    big = rnd.randbytes(21000 if ft == 16 else 6000)
    seed("/", "JUEGO.PRG", b"\x01\x08" + big[:psize]); seed("/", "Un juego con nombre largo.prg", big)
    seed("/", "TEXTO.TXT", b"hola\nmundo\r\n"); seed("/", "Ñandú.d64", big[:700])
    dev.f.close()
    m = C64(Card(img)); t = Term(m); m.run(100000)
    def disk():
        f = Fat(ImgDev(img)); g = dict(tree(f)); shape(f); r = {p: b"".join(f.read_file(e)) for p, e in g.items()}; f.dev.f.close(); return r
    def dirs():
        f = Fat(ImgDev(img)); out = set()
        def go(d, p):
            for e in f.listdir(d):
                if e.is_dir: out.add(p + "/" + e.name); go(e, p + "/" + e.name)
        go(f.rootdir, ""); f.dev.f.close(); return out
    def same(what): d = disk(); check(d == files, what + ("" if d == files else " %s" % (set(d) ^ set(files)))); 
    o = t.text("\r"); check("SD del C64" in o and o.endswith("c64:/$ "), "saludo y prompt")
    if cuts:
        t.cmd("mkdir mas"); t.cmd("mkdir mas/sub"); t.cmd("cp juego.prg mas/sub/otro.prg"); files["/MAS/SUB/OTRO.PRG"] = files["/JUEGO.PRG"]; t.cmd("mkdir llena"); same("preparado")
        return cut_tests(m, t, img, tmp, files, ft)
    o = t.cmd("ls"); check("Un juego con nombre largo.prg" in o and "Ñandú.d64" in o, "ls con nombres largos y acentos")
    o = t.cmd("ls -l"); check("%d  " % (psize + 2) in o and "archivos" in o and "TEXTO.TXT" in o, "ls -l")
    check(t.cmd("cat texto.txt") == "hola\r\nmundo", "cat"); check("no existe" in t.cmd("cat nada.txt"), "cat de algo que no existe")
    check(t.cmd("mkdir varios") == "" and "/VARIOS" in dirs(), "mkdir"); check("ya existe" in t.cmd("mkdir VARIOS"), "mkdir repetido")
    check(t.cmd("mkdir varios/sub") == "" and "/VARIOS/SUB" in dirs(), "mkdir dentro de otra")
    check("nombre no valido" in t.cmd("mkdir nombrelargo"), "mkdir con nombre largo: avisa")
    check(t.cmd("cd varios/sub") == "" and t.cmd("pwd") == "/VARIOS/SUB", "cd y pwd"); t.cmd("cd ../.."); check(t.cmd("pwd") == "/", "cd ../..")
    check(t.cmd('cp "un juego con nombre largo.prg" varios') == "", "cp"); files["/VARIOS/Un juego con nombre largo.prg"] = big; same("cp conserva el nombre largo y los datos")
    check(t.cmd("cp juego.prg varios/otro.prg") == "", "cp con otro nombre"); files["/VARIOS/OTRO.PRG"] = files["/JUEGO.PRG"]
    check("ya existe" in t.cmd("cp juego.prg varios/otro.prg"), "cp no reemplaza"); same("copias")
    check(t.cmd("mv varios/otro.prg varios/sub") == "", "mv a otra carpeta"); files["/VARIOS/SUB/OTRO.PRG"] = files.pop("/VARIOS/OTRO.PRG"); same("mv")
    check(t.cmd('mv "Un juego con nombre largo.prg" corto.prg') == "", "mv cambia el nombre"); files["/CORTO.PRG"] = files.pop("/Un juego con nombre largo.prg"); same("nombre nuevo")
    check("ya existe" in t.cmd("mv corto.prg juego.prg"), "mv no reemplaza"); check("dentro de si misma" in t.cmd("mv varios varios/sub"), "mv de una carpeta dentro de si misma")
    t.cmd("mkdir mas"); t.cmd("cd varios"); check(t.cmd("mv ../varios/sub ../mas") == "", "mv de una carpeta")
    files["/MAS/SUB/OTRO.PRG"] = files.pop("/VARIOS/SUB/OTRO.PRG"); same("carpeta movida"); t.cmd("cd /mas/sub"); t.cmd("cd .."); check(t.cmd("pwd") == "/MAS", "su .. es la carpeta nueva"); t.cmd("cd /")
    check("no esta vacia" in t.cmd("rmdir mas"), "rmdir de una carpeta con cosas"); check("es una carpeta" in t.cmd("rm mas"), "rm no borra carpetas")
    t.text("rm corto.prg\r", end="s/n "); t.text("n"); same("rm y responder n: no borra")
    t.rm("corto.prg"); del files["/CORTO.PRG"]; same("rm"); t.rm('"varios/un juego con nombre largo.prg"'); del files["/VARIOS/Un juego con nombre largo.prg"]; same("rm con nombre largo")
    check(t.cmd("rmdir varios") == "" and "/VARIOS" not in dirs(), "rmdir"); check("orden no encontrada" in t.cmd("format"), "orden desconocida")
    # carpeta que crece
    t.cmd("mkdir llena"); t.cmd("cd llena"); n = 20 if ft == 32 else 70
    for i in range(n): t.cmd("cp ../texto.txt a%d.txt" % i); files["/LLENA/A%d.TXT" % i] = files["/TEXTO.TXT"]
    same("carpeta que crece, %d archivos" % n); t.cmd("cd /")
    rc, x = fsck(img)[img]; check(rc == 0, "fsck.fat: ningun problema" + ("" if rc == 0 else x))
    # edicion
    o = t.text("cat te\t", end="TEXTO.TXT "); check(True, "Tab completa"); check("mundo" in t.text("\r"), "y se ejecuta")
    o = t.text("cd ll\t", end="LLENA/"); t.text("\r"); check(t.cmd("pwd") == "/LLENA", "Tab con carpetas"); t.cmd("cd /")
    o = t.text("cat Ñ\t", end='andú.d64 '); t.text("\x03"); check(True, "Tab con acentos")
    o = t.text("\x1b[A", end="cd /"); t.text("\x1b[A", end="pwd"); check("/" in t.text("\r"), "flecha arriba")
    t.text("pwdxx\x7f\x7f", end="\b \b"); check("\r\n/\r\n" in t.text("\r"), "borrar letras")
    o = t.text("pwd\rcat texto.txt\r", end="mundo\r\n\r\nc64:/$ "); check("hola" in o, "pegar dos lineas")
    # la ventana en medio
    c64sd.time.sleep = lambda x: m.run(int(x * 985248)); link = Link(m); check(link.start() == c64sd.SERVER and link.read(0) == ImgDev(img).read(0), "la ventana se conecta despues")
    f = Fat(link); f.write_file(f.rootdir, "DESDEPC.TXT", b"pc\n"); files["/DESDEPC.TXT"] = b"pc\n"
    m.run(100000); m.txq.clear(); check(t.cmd("cat desdepc.txt") == "pc", "y el terminal ve lo que subio"); check(m.overrun == 0, "ningun byte perdido")
    # run
    m.mem[0xA533] = m.mem[0xA660] = 0x60               # BASIC, que aqui no esta: RTS
    x = t.text("run juego.prg\r", end="menu\r\n"); lim = m.now + 3000000
    while m.cpu.pc != 0xA474 and m.now < lim: m.step()
    check(m.cpu.pc == 0xA474 and m.mem[0x801:0x801 + psize] == big[:psize] and m.mem[0xC6] == 4 and m.mem[0x2D] | m.mem[0x2E] << 8 == 0x801 + psize, "run carga el programa y escribe RUN")
    rc, x = fsck(img)[img]; check(rc == 0, "fsck.fat al final" + ("" if rc == 0 else x))
    print("FALLOS: %d" % check.bad); return check.bad


def main():
    if sys.argv[1:] and sys.argv[1][:2] in ("sh", "cu"): return sh_tests(sys.argv[1])
    if sys.argv[1:] and sys.argv[1].startswith("ed"): return edit_tests(int(sys.argv[1][2:]))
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
        open(out, "wb").write(b"viejo"); sh.confirm = lambda q: True; sh.run(["get", "sonic.d64", out]); check(open(out, "rb").read() == files["/JUEGOS/DISCOS/SONIC.D64"], "salvo que se acepte")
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
