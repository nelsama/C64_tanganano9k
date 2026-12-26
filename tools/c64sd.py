#!/usr/bin/env python3
"""c64sd.py : navega la microSD del C64 (Tang Nano 9K) desde el PC, por el
cable USB. En el C64 tiene que estar corriendo SERVIDOR.PRG.

    python tools/c64sd.py [COM3]            consola
    python tools/c64sd.py COM3 ls JUEGOS    una sola orden

El C64 solo entrega sectores (servidor/servidor.c); las carpetas FAT16/FAT32
y los nombres largos se interpretan aqui. Solo lectura.
"""
import inspect
import os
import shlex
import struct
import sys
import time

SECT = 512


class Error(Exception):
    pass


def crc16(data, crc=0):
    for b in data:
        crc ^= b << 8
        for _ in range(8):
            crc = (crc << 1 ^ 0x1021 if crc & 0x8000 else crc << 1) & 0xFFFF
    return crc


try:                                    # la misma CRC, en C
    from binascii import crc_hqx

    def crc16(data, crc=0):             # noqa: F811
        return crc_hqx(data, crc)
except ImportError:
    pass


# ------------------------------------------------------------------ enlace
class Link:
    """Sectores de la SD a traves del servidor del C64."""
    TRIES = 4
    BATCH = 32                          # sectores por pedido

    def __init__(self, port):
        self.port = port                # read(n), write(b), reset_input_buffer()
        self.retries = 0

    def _get(self, n):
        d = self.port.read(n)
        if len(d) < n:
            raise Error("el C64 no responde (esta abierto SERVIDOR.PRG?)")
        return d

    def _status(self):
        h = self._get(2)
        if h[0] != 0x5A:
            raise Error("respuesta danada")
        return h[1]

    def _quiet(self):
        """Espera a que el C64 termine lo que este enviando."""
        end = time.monotonic() + 3
        while self.port.read(SECT) and time.monotonic() < end:
            pass
        self.port.reset_input_buffer()

    def _request(self, cmd, n=0, arg=0):
        body = struct.pack("<cBI", cmd, n, arg)
        self.port.write(b"\xA5" + body + struct.pack(">H", crc16(body)))

    def _retry(self, fn, done=()):
        """Repite fn; se rinde tras TRIES fallos seguidos sin que done crezca."""
        fails, had = 0, len(done)
        while True:
            try:
                return fn()
            except Error:
                self.retries += 1
                fails = 1 if len(done) > had else fails + 1
                had = len(done)
                self._quiet()
                if fails >= self.TRIES:
                    raise

    def start(self):
        def once():
            self._request(b"I")
            st = self._status()
            d = self._get(4)
            if d[:2] != b"SV":
                raise Error("respuesta danada")
            return st, d[2]
        self.port.reset_input_buffer()
        st, ver = self._retry(once)
        if st:
            raise Error("el C64 no detecta la tarjeta SD")
        return ver

    def read(self, lba, n=1):
        out = bytearray()

        def once():
            k = min(n - len(out) // SECT, self.BATCH)
            self._request(b"R", k, lba + len(out) // SECT)
            for _ in range(k):
                if self._status():
                    raise Error("error al leer la tarjeta SD")
                d = self._get(SECT + 2)
                if crc16(d):
                    raise Error("sector danado en el cable")
                out.extend(d[:SECT])    # lo bueno se conserva al repetir
        while len(out) < n * SECT:
            self._retry(once, out)
        return bytes(out)

    def update(self, prg):
        """Arranca otra version del servidor sin pasar por la SD."""
        if prg[:2] != b"\x01\x08" or len(prg) > 0x3800:
            raise Error("no es un SERVIDOR.PRG")
        img = b"\0" + prg[2:]
        img += bytes(-len(img) % SECT)
        for off in range(0, len(img), SECT):
            blk = img[off:off + SECT]

            def once():
                self._request(b"P", 0, 0x4000 + off)
                if self._status() != 2:
                    raise Error("respuesta danada")
                self.port.write(blk + struct.pack(">H", crc16(blk)))
                if self._status():
                    raise Error("bloque danado en el cable")
            self._retry(once)
        self._request(b"X", len(img) // 256)
        self._status()
        time.sleep(1)
        return self.start()


# --------------------------------------------------------------------- FAT
class Entry:
    def __init__(self, name, short, attr, clus, size, mtime):
        self.name, self.short, self.attr = name, short, attr
        self.clus, self.size, self.mtime = clus, size, mtime
        self.is_dir = bool(attr & 0x10)


class Fat:
    """FAT16 / FAT32, primera particion o tarjeta sin particiones."""

    def __init__(self, dev):
        self.dev = dev                  # read(lba, n)
        self.cache = {}                 # sectores de la FAT
        self.dirs = {}
        part, b = 0, dev.read(0)
        if b[510:] != b"\x55\xAA":
            raise Error("la tarjeta no tiene formato FAT")
        if not self._is_bpb(b):
            part = struct.unpack_from("<I", b, 0x1C6)[0]
            b = dev.read(part)
            if not self._is_bpb(b):
                raise Error("la tarjeta no es FAT16 ni FAT32")
        self.spc = b[13]
        reserved, nfats, rootent, tot = struct.unpack_from("<HBHH", b, 14)
        fatsz = struct.unpack_from("<H", b, 22)[0] or struct.unpack_from("<I", b, 36)[0]
        tot = tot or struct.unpack_from("<I", b, 32)[0]
        self.fat = part + reserved
        self.root = self.fat + nfats * fatsz
        self.root_secs = (rootent + 15) // 16
        self.data = self.root + self.root_secs
        self.nclus = (part + tot - self.data) // self.spc + 2
        self.is32 = rootent == 0
        if not self.is32 and self.nclus - 2 < 4085:
            raise Error("FAT12 no se admite: formatea la tarjeta en FAT16 o FAT32")
        root = struct.unpack_from("<I", b, 44)[0] if self.is32 else 0
        self.rootdir = Entry("", "", 0x10, root, 0, None)

    @staticmethod
    def _is_bpb(b):
        return b[11:13] == b"\0\x02" and b[13] and b[16] in (1, 2)

    def next(self, c):
        per = 128 if self.is32 else 256
        s, i = divmod(c, per)
        if s not in self.cache:
            self.cache[s] = self.dev.read(self.fat + s)
        if self.is32:
            v = struct.unpack_from("<I", self.cache[s], i * 4)[0] & 0x0FFFFFFF
            return v if v < 0x0FFFFFF8 else None
        v = struct.unpack_from("<H", self.cache[s], i * 2)[0]
        return v if v < 0xFFF8 else None

    def chain(self, c):
        """Tramos (primer sector, cantidad) de una cadena de clusters."""
        seen = 0
        while c is not None:
            first, n = c, 0
            while c is not None and c == first + n:
                if not 2 <= c < self.nclus or seen > self.nclus:
                    raise Error("cadena de la FAT danada")
                n += 1
                seen += 1
                c = self.next(c)
            yield self.data + (first - 2) * self.spc, n * self.spc

    def _dir_sectors(self, d):
        if d.clus == 0:
            spans = [(self.root, self.root_secs)]
            if self.is32:               # ".." de una subcarpeta de la raiz
                spans = self.chain(self.rootdir.clus)
        else:
            spans = self.chain(d.clus)
        for lba, n in spans:
            for i in range(n):
                yield self.dev.read(lba + i)

    def listdir(self, d):
        if d.clus in self.dirs:
            return self.dirs[d.clus]
        out, lfn = [], {}
        for sec in self._dir_sectors(d):
            for off in range(0, SECT, 32):
                e = sec[off:off + 32]
                if e[0] == 0:
                    self.dirs[d.clus] = out
                    return out
                if e[0] == 0xE5:
                    lfn = {}
                elif e[11] & 0x3F == 0x0F:
                    if e[0] & 0x40:
                        lfn = {"sum": e[13]}
                    lfn[e[0] & 0x1F] = e[1:11] + e[14:26] + e[28:32]
                elif e[11] & 0x08 or e[0] == 0x2E:
                    lfn = {}
                else:
                    out.append(self._entry(e, lfn))
                    lfn = {}
        self.dirs[d.clus] = out
        return out

    @staticmethod
    def _entry(e, lfn):
        raw = (b"\xE5" if e[0] == 5 else e[:1]) + e[1:11]
        base = raw[:8].decode("cp850").rstrip()
        ext = raw[8:].decode("cp850").rstrip()
        short = base + ("." + ext if ext else "")
        name = (base.lower() if e[12] & 8 else base)
        if ext:
            name += "." + (ext.lower() if e[12] & 16 else ext)
        s = 0
        for b in e[:11]:
            s = ((s >> 1) + ((s & 1) << 7) + b) & 0xFF
        parts = [lfn[i] for i in range(1, 21) if i in lfn]
        if parts and lfn.get("sum") == s and len(parts) == max(k for k in lfn if k != "sum"):
            u = b"".join(parts).decode("utf-16-le", "replace")
            name = u.split("\0")[0].rstrip("\uffff")
        t, dt = struct.unpack_from("<HH", e, 22)
        mt = None
        if dt:
            mt = "%04d-%02d-%02d %02d:%02d" % (1980 + (dt >> 9), dt >> 5 & 15, dt & 31,
                                               t >> 11, t >> 5 & 63)
        clus, size = struct.unpack_from("<HI", e, 26)
        clus |= struct.unpack_from("<H", e, 20)[0] << 16
        return Entry(name, short, e[11], clus, size, mt)

    def child(self, d, name):
        for e in self.listdir(d):
            if name.lower() in (e.name.lower(), e.short.lower()):
                return e
        raise Error("no existe: " + name)

    def read_file(self, e, progress=None):
        left = e.size
        if left and e.clus == 0:
            raise Error("archivo danado: sin datos en la FAT")
        for lba, n in self.chain(e.clus) if left else ():
            while n and left > 0:
                k = min(n, 32, (left + SECT - 1) // SECT)
                d = self.dev.read(lba, k)[:left]
                left -= len(d)
                lba, n = lba + k, n - k
                if progress:
                    progress(e.size - left, e.size)
                yield d
            if left <= 0:
                break
        if left > 0:
            raise Error("el archivo termina antes de lo que dice la carpeta")


# ----------------------------------------------------------------- consola
HELP = """  ls [carpeta]           ver el contenido
  cd carpeta             entrar (cd ..  sube,  cd /  va al inicio)
  get archivo [destino]  copiar al PC
  pwd                    carpeta actual
  exit                   salir"""


def human(n):
    return "%d B" % n if n < 1024 else "%.1f KB" % (n / 1024) if n < 1 << 20 else "%.1f MB" % (n / (1 << 20))


def local_name(name):
    """Nombre de la SD, seguro como archivo de Windows en la carpeta actual."""
    s = "".join("_" if c in '<>:"/\\|?*' or ord(c) < 32 else c for c in name).rstrip(". ")
    if s.split(".")[0].upper() in {"CON", "PRN", "AUX", "NUL"} | {
            p + str(i) for p in ("COM", "LPT") for i in range(1, 10)}:
        s = "_" + s
    return s or "_"


class Shell:
    def __init__(self, fat, out=sys.stdout):
        self.fat, self.out = fat, out
        self.path = [fat.rootdir]

    def say(self, s="", end="\n"):
        print(s, end=end, file=self.out, flush=True)

    def cwd(self):
        return "/" + "/".join(e.name for e in self.path[1:])

    def walk(self, path):
        path = path.replace("\\", "/")
        p = self.path[:1] if path.startswith("/") else self.path[:]
        for part in path.split("/"):
            if part in ("", "."):
                continue
            if part == "..":
                p = p[:-1] or p
                continue
            if not p[-1].is_dir:
                raise Error("no es una carpeta: " + p[-1].name)
            p.append(self.fat.child(p[-1], part))
        return p

    def do_ls(self, path="."):
        e = self.walk(path)[-1]
        items = self.fat.listdir(e) if e.is_dir else [e]
        for x in sorted(items, key=lambda x: (not x.is_dir, x.name.lower())):
            self.say("  %10s  %16s  %s%s" % ("<CARPETA>" if x.is_dir else human(x.size),
                                             x.mtime or "", x.name, "/" if x.is_dir else ""))
        n = sum(x.is_dir for x in items)
        self.say("  %d carpetas, %d archivos" % (n, len(items) - n))

    def do_cd(self, path="/"):
        p = self.walk(path)
        if not p[-1].is_dir:
            raise Error("no es una carpeta: " + path)
        self.path = p

    def do_pwd(self):
        self.say(self.cwd())

    def do_get(self, path, dest=None):
        e = self.walk(path)[-1]
        if e.is_dir:
            raise Error("es una carpeta: por ahora se copia archivo por archivo")
        dest = dest or local_name(e.name)
        if os.path.isdir(dest):
            dest = os.path.join(dest, local_name(e.name))
        if os.path.exists(dest):
            raise Error("ya existe en el PC, no lo reemplazo: " + dest)
        t0 = time.monotonic()

        def show(done, total):
            s = max(time.monotonic() - t0, .001)
            self.say("\r  %3d%%  %s de %s  %.1f KB/s   " % (
                100 * done // total, human(done), human(total), done / 1024 / s), end="")
        tmp = dest + ".parcial"
        try:
            with open(tmp, "wb") as f:
                for d in self.fat.read_file(e, show):
                    f.write(d)
            os.rename(tmp, dest)
        except BaseException:
            if os.path.exists(tmp):
                os.remove(tmp)
            raise
        self.say("\r  listo: %s (%s)%s" % (dest, human(e.size), " " * 30))

    def run(self, args):
        if not args:
            return
        cmd = {"dir": "ls", "bajar": "get"}.get(args[0].lower(), args[0].lower())
        fn = getattr(self, "do_" + cmd, None)
        if not fn:
            self.say(HELP)
            return
        try:
            inspect.signature(fn).bind(*args[1:])
        except TypeError:               # faltan o sobran datos
            self.say(HELP)
            return
        fn(*args[1:])


def split(line):
    lx = shlex.shlex(line, posix=True)  # comillas para nombres con espacios
    lx.whitespace_split, lx.commenters, lx.escape = True, "", ""
    lx.quotes = '"'
    return list(lx)


def main(argv):
    port, args = "COM3", argv
    if argv and (argv[0].upper().startswith("COM") or argv[0].startswith("/dev/")):
        port, args = argv[0], argv[1:]
    try:
        import serial
    except ImportError:
        sys.exit("Falta pyserial:  python -m pip install pyserial")
    try:
        ser = serial.Serial(port, 115200, timeout=1)
    except serial.SerialException as e:
        sys.exit("No puedo abrir %s (lo usa otro programa?): %s" % (port, e))
    try:
        link = Link(ser)
        link.start()
        if args[:1] == ["actualizar"]:
            with open(args[1], "rb") as f:
                print("servidor version", link.update(f.read()))
            return
        sh = Shell(Fat(link))
        if args:
            sh.run(args)
            return
        print("Tarjeta SD del C64. Ordenes:\n" + HELP)
        while True:
            try:
                args = split(input("\nC64:%s> " % sh.cwd()))
                if args and args[0].lower() in ("exit", "quit", "salir"):
                    break
                sh.run(args)
            except (Error, OSError, ValueError) as e:
                print("  " + str(e))
            except KeyboardInterrupt:
                print("\n  cancelado")
                link._quiet()
            except EOFError:
                break
    except Error as e:
        sys.exit(str(e))
    finally:
        ser.close()


if __name__ == "__main__":
    main(sys.argv[1:])
