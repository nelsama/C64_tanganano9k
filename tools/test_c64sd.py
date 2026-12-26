"""Prueba SERVIDOR.PRG + c64sd.py sin placa: 6502 simulado (py65), SD por SPI y
UART con sus tiempos. Tarjetas creadas con pyfatfs.
    python -m pip install py65 pyfatfs "setuptools<81"
    bash tools/build_servidor.sh; python tools/test_c64sd.py [16|32]
"""
import io, os, random, sys, tempfile, time, hashlib
from py65.devices.mpu6502 import MPU
sys.path.insert(0, os.path.dirname(__file__))
import c64sd
from c64sd import crc16, Link, Fat, Shell, Error

PRG = open(os.path.join(os.path.dirname(__file__), "../build/servidor/SERVIDOR.PRG"), "rb").read()
BYTE = 85                       # ciclos por byte del UART (PAL, el peor caso)


class Card:
    def __init__(self, img, sdhc=True):
        self.f, self.sdhc = open(img, "rb"), sdhc
        self.q, self.cmd, self.idle, self.acmd = [], [], True, 0
        self.reads = 0

    def xfer(self, b):
        if self.cmd or (b & 0xC0) == 0x40:
            self.cmd.append(b)
            if len(self.cmd) == 6:
                self.run(self.cmd[0] & 63, int.from_bytes(bytes(self.cmd[1:5]), "big"))
                self.cmd = []
            return 0xFF
        return self.q.pop(0) if self.q else 0xFF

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
    def __init__(self, f): self.f = open(f, "rb")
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


def main():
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
        check(link.start() == 1, "servidor responde")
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
        check(link.update(PRG) == 1, "actualizar el servidor por el cable")
        check(m.overrun == 0, "ningun byte perdido al recibir")
        check(link.read(0) == ImgDev(img).read(0), "sigue leyendo despues")
    print("FALLOS: %d" % check.bad)
    return check.bad


if __name__ == "__main__":
    sys.exit(main() > 0)
