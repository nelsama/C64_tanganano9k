#!/usr/bin/env python3
"""c64sd.py : navega la microSD del C64 (Tang Nano 9K) desde el PC, por el
cable USB. En el C64 tiene que estar corriendo SERVIDOR.PRG.

    python tools/c64sd.py [COM3]            consola
    python tools/c64sd.py COM3 ls JUEGOS    una sola orden

El C64 solo entrega sectores (servidor/servidor.c); las carpetas FAT16/FAT32
y los nombres largos se interpretan aqui.
"""
import inspect
import os
import shlex
import struct
import sys
import time
import unicodedata

SECT = 512


SERVER = 3                              # version de servidor/servidor.c
PRG = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../build/servidor/SERVIDOR.PRG")

# avisos para la pantalla del C64 (msg_t en servidor.c)
INFO, BEGIN, RECEIVED, SENT, KEEP = range(5)
YELLOW, GREEN, RED, WHITE = 7, 13, 10, 1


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
class Dirty(Error):
    """La tarjeta no acepto una escritura."""


class Link:
    """Sectores de la SD a traves del servidor del C64."""
    TRIES = 4
    BATCH = 32                          # sectores por pedido

    def __init__(self, port):
        self.port = port                # read(n), write(b), reset_input_buffer()
        self.retries = 0
        self.version = 0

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
        self.version = ver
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

    def write(self, lba, data, progress=None):
        n, done = len(data) // SECT, bytearray()

        def once():
            k = min(n - len(done), self.BATCH)
            self._request(b"W", k, lba + len(done))
            for _ in range(k):
                blk = data[len(done) * SECT:(len(done) + 1) * SECT]
                if self._status() != 2:
                    raise Error("respuesta danada")
                self.port.write(blk + struct.pack(">H", crc16(blk)))
                st = self._status()
                if st:
                    raise Dirty("la tarjeta SD rechaza la escritura") if st == 3 else \
                        Error("sector danado en el cable")
                done.append(0)
                if progress:
                    progress(len(done))
        while len(done) < n:
            self._retry(once, done)

    def status(self, kind, color, action, name="", size=0):
        """Muestra en la pantalla del C64 lo que se esta haciendo."""
        if self.version < 3:
            return

        def codes(s, n):
            s = unicodedata.normalize("NFKD", s).upper()
            s = "".join(c for c in s if not unicodedata.combining(c))
            if len(s) > n:                  # se ven el principio y la extension
                s = s[:n - 7] + "..." + s[-4:]
            return bytes(ord(c) & 0x3F if 32 <= ord(c) < 96 else 0x64 if c == "_" else 0x3F
                         for c in s).ljust(n)
        kb = str((size + 1023) // 1024)
        m = struct.pack("<BBI6s4x", kind, color, (size + SECT - 1) // SECT, codes(kb.rjust(6), 6))
        m = (m + codes(action, 32) + codes(name, 32)).ljust(SECT, b"\0")

        def once():
            self._request(b"S")
            if self._status() != 2:
                raise Error("respuesta danada")
            self.port.write(m + struct.pack(">H", crc16(m)))
            if self._status():
                raise Error("bloque danado en el cable")
        self._retry(once)

    def upgrade(self):
        """Si el servidor de la SD es antiguo, arranca el nuevo por el cable."""
        if self.version < SERVER and os.path.exists(PRG):
            with open(PRG, "rb") as f:
                self.update(f.read())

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
        self.dev = dev                  # read(lba, n), write(lba, datos)
        self.undo_dir = None            # donde anotar lo que se cambia
        self.log = None
        self.notify = getattr(dev, "status", lambda *a: None)
        self.cache = {}                 # sectores de la FAT
        self.dirs = {}
        self.dsec = {}                  # sectores de carpetas
        part, b = 0, dev.read(0)
        if b[510:] != b"\x55\xAA":
            raise Error("la tarjeta no tiene formato FAT")
        if not self._is_bpb(b):
            part = struct.unpack_from("<I", b, 0x1C6)[0]
            b = dev.read(part)
            if not self._is_bpb(b):
                raise Error("la tarjeta no es FAT16 ni FAT32")
        self.boot = (part, b)
        self.spc = b[13]
        reserved, nfats, rootent, tot = struct.unpack_from("<HBHH", b, 14)
        fatsz = struct.unpack_from("<H", b, 22)[0] or struct.unpack_from("<I", b, 36)[0]
        tot = tot or struct.unpack_from("<I", b, 32)[0]
        self.fat, self.fatsz, self.nfats = part + reserved, fatsz, nfats
        self.root = self.fat + nfats * fatsz
        self.root_secs = (rootent + 15) // 16
        self.data = self.root + self.root_secs
        self.nclus = (part + tot - self.data) // self.spc + 2
        self.is32 = rootent == 0
        self.nclus = min(self.nclus, fatsz * (128 if self.is32 else 256))
        fsi = struct.unpack_from("<H", b, 48)[0] if self.is32 else 0
        self.fsinfo = part + fsi if 0 < fsi < reserved else 0
        self.mirror = not self.is32 or not b[40] & 0x80
        self.dirty = set()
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
            self.cache[s] = bytearray(self.dev.read(self.fat + s))
        if self.is32:
            v = struct.unpack_from("<I", self.cache[s], i * 4)[0] & 0x0FFFFFFF
            return v if v < 0x0FFFFFF8 else None
        v = struct.unpack_from("<H", self.cache[s], i * 2)[0]
        return v if v < 0xFFF8 else None

    def _set(self, c, v):
        """Entrada de la FAT, en memoria: _flush la escribe."""
        s, i = divmod(c, 128 if self.is32 else 256)
        self.next(c)                    # la trae
        if self.is32:
            old = struct.unpack_from("<I", self.cache[s], i * 4)[0]
            struct.pack_into("<I", self.cache[s], i * 4, old & 0xF0000000 | v & 0x0FFFFFFF)
        else:
            struct.pack_into("<H", self.cache[s], i * 2, v & 0xFFFF)
        self.dirty.add(s)

    def _flush(self):
        for s in sorted(self.dirty):
            for k in range(self.nfats):
                self._meta(self.fat + k * self.fatsz + s, self.cache[s])
        self.dirty.clear()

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
                if lba + i not in self.dsec:
                    self.dsec[lba + i] = self.dev.read(lba + i)
                yield lba + i, self.dsec[lba + i]

    def listdir(self, d):
        if d.clus in self.dirs:
            return self.dirs[d.clus]
        out, lfn = [], {}
        for _, sec in self._dir_sectors(d):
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
        x = Entry(name, short, e[11], clus, size, mt)
        x.raw = bytes(e[:11])
        return x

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


    # ---------------------------------------------------------- escritura
    # Orden pensado para un corte en cualquier momento: primero los datos (en
    # clusters libres), despues la FAT y al final la carpeta. Lo peor que
    # puede quedar son clusters ocupados sin archivo, nunca otro danado.
    def refresh(self):
        """Olvida lo leido: el C64 pudo usar la tarjeta, o ser otra."""
        self.cache, self.dirs, self.dsec, self.dirty = {}, {}, {}, set()
        if self.dev.read(self.boot[0]) != self.boot[1]:
            raise Error("cambio la tarjeta SD: vuelve a conectar")

    def _meta(self, lba, new):
        """Escribe un sector de la tabla o de una carpeta; antes anota en el
        PC como estaba: numero, contenido viejo, contenido nuevo."""
        new = bytes(new)
        if self.undo_dir:
            old = self.dev.read(lba)
            if self.log is None:
                os.makedirs(self.undo_dir, exist_ok=True)
                self.log = os.path.join(self.undo_dir, "%d.c64undo" % time.time_ns())
                with open(self.log, "wb") as f:
                    f.write(self.boot[1])
            with open(self.log, "ab") as f:
                f.write(struct.pack("<I", lba) + old + new)
                f.flush()
                os.fsync(f.fileno())
        self.dev.write(lba, new)

    def undo(self):
        """Deja la tabla y las carpetas como antes de la ultima subida."""
        logs = [x for x in os.listdir(self.undo_dir) if x.endswith(".c64undo")] \
            if self.undo_dir and os.path.isdir(self.undo_dir) else []
        if not logs:
            raise Error("no hay nada que deshacer")
        path = os.path.join(self.undo_dir, max(logs))
        with open(path, "rb") as f:
            d = f.read()
        self.refresh()
        if d[:SECT] != self.boot[1]:
            raise Error("la ultima subida fue a otra tarjeta")
        size = 4 + 2 * SECT             # un registro a medias no llego a escribirse
        recs = [d[i:i + size] for i in range(SECT, len(d) - size + 1, size)]
        recs = [(struct.unpack_from("<I", r)[0], r[4:4 + SECT], r[4 + SECT:]) for r in recs]
        seen = {}
        for lba, old, new in recs:
            seen.setdefault(lba, []).extend((old, new))
        for lba, ok in seen.items():    # valen los estados intermedios de un corte
            if self.dev.read(lba) not in ok:
                raise Error("la tarjeta cambio despues de esa subida: no es seguro deshacerla")
        for lba, old, _ in reversed(recs):
            self.dev.write(lba, old)
        self.notify(INFO, GREEN, "ULTIMA SUBIDA DESHECHA")
        os.replace(path, path + ".hecho")
        self.refresh()

    def _fsinfo(self):
        if self.fsinfo:
            s = bytearray(self.dev.read(self.fsinfo))
            if s[:4] == b"RRaA" and s[484:488] == b"rrAa" and s[510:] == b"\x55\xAA":
                return s
        return None

    def _alloc(self, need):
        """need clusters libres; aun no los marca."""
        if need == 0:
            return []
        per, start = 128 if self.is32 else 256, 2
        fsi = self._fsinfo()
        if fsi:
            start = struct.unpack_from("<I", fsi, 492)[0]
            if not 2 <= start < self.nclus:
                start = 2
        last, found = (self.nclus - 1) // per, []
        first = start // per
        order = list(range(first, last + 1)) + list(range(first))
        for i, s in enumerate(order):
            if s not in self.cache:     # de a varios sectores seguidos
                run = [s]
                while len(run) < 16 and i + len(run) < len(order) and \
                        order[i + len(run)] == s + len(run) and s + len(run) not in self.cache:
                    run.append(s + len(run))
                d = self.dev.read(self.fat + s, len(run))
                for k, x in enumerate(run):
                    self.cache[x] = bytearray(d[k * SECT:(k + 1) * SECT])
            t = self.cache[s]
            w = SECT // per
            for j in range(per):
                c = s * per + j
                if 2 <= c < self.nclus and \
                        int.from_bytes(t[j * w:j * w + w], "little") & 0x0FFFFFFF == 0:
                    found.append(c)
                    if len(found) == need:
                        return found
        raise Error("no hay espacio en la tarjeta SD")

    @staticmethod
    def _spans(clus):
        out = []
        for c in clus:
            if out and out[-1][0] + out[-1][1] == c:
                out[-1][1] += 1
            else:
                out.append([c, 1])
        return out

    def _names(self, d, name):
        """(nombre corto de 11 bytes, hace falta nombre largo)"""
        if not name or name != name.rstrip(". ") or name != name.lstrip(" ") or \
                any(c in '<>:"/\\|?*' or ord(c) < 32 or ord(c) == 127 for c in name):
            raise Error("nombre no valido: " + name)
        if len(name.encode("utf-16-le")) > 510:
            raise Error("nombre demasiado largo")
        used = set()
        for e in self.listdir(d):
            if name.lower() in (e.name.lower(), e.short.lower()):
                raise Error("ya existe en la SD, no lo reemplazo: " + e.name)
            used.add(e.raw)
        ok = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'()-@^_`{}~"
        base, dot, ext = name.rpartition(".")
        if not dot or not base:
            base, ext = name, ""

        def clean(s):
            s = s.upper().replace(" ", "").replace(".", "")
            return "".join(c if c in ok else "_" for c in s)
        b, x = clean(base), clean(ext)
        plain = b + ("." + x if x else "")
        if name.upper() == plain and len(b) <= 8 and len(x) <= 3:
            raw = (b.ljust(8) + x.ljust(3)).encode("ascii")
            if raw not in used:
                return raw, name != plain
        for i in range(1, 1000000):
            t = "~%d" % i
            raw = ((b or "_")[:8 - len(t)] + t).ljust(8) + x[:3].ljust(3)
            if raw.encode("ascii") not in used:
                return raw.encode("ascii"), True
        raise Error("demasiados nombres parecidos en la carpeta")

    @staticmethod
    def _records(raw, name, long, attr, clus, size, now):
        """Las entradas de carpeta de 32 bytes, en su orden."""
        t = now.tm_hour << 11 | now.tm_min << 5 | now.tm_sec // 2
        dt = max(now.tm_year - 1980, 0) << 9 | now.tm_mon << 5 | now.tm_mday
        e = struct.pack("<11sBBBHHHHHHHI", raw, attr, 0, 0, t, dt, dt, clus >> 16,
                        t, dt, clus & 0xFFFF, size)
        if not long:
            return [e]
        s = 0
        for b in raw:
            s = ((s >> 1) + ((s & 1) << 7) + b) & 0xFF
        u = name.encode("utf-16-le")
        if len(u) % 26:
            u += b"\0\0"
            u += b"\xFF" * (-len(u) % 26)
        out = [e]
        for i in range(len(u) // 26):
            p, seq = u[i * 26:i * 26 + 26], i + 1
            if seq == len(u) // 26:
                seq |= 0x40
            out.insert(0, bytes([seq]) + p[:10] + bytes([0x0F, 0, s]) + p[10:22] + b"\0\0" + p[22:])
        return out

    def _slots(self, d, n):
        """Lugar para n entradas seguidas: [(sector, posicion)], usa el final,
        contenido de los sectores. Agranda la carpeta si hace falta."""
        secs, run, end = {}, [], False
        for lba, sec in self._dir_sectors(d):
            secs[lba] = bytearray(sec)
            for off in range(0, SECT, 32):
                end = end or sec[off] == 0
                if end or sec[off] == 0xE5:
                    run.append((lba, off))
                else:
                    run = []
                # con el final a la vista, tambien el lugar del nuevo final
                if len(run) == n + end:
                    return run, end, secs
        if len(run) >= n:               # justo hasta el final de la carpeta
            return run[:n], False, secs
        if d.clus == 0:
            raise Error("la carpeta principal esta llena")
        if len(secs) * 16 + self.spc * 16 > 65536:
            raise Error("la carpeta esta llena")
        c = d.clus
        while self.next(c) is not None:
            c = self.next(c)
        new = self._alloc((n - len(run) + self.spc * 16) // (self.spc * 16))
        for a, k in self._spans(new):   # vacios antes de unirlos
            self.dev.write(self.data + (a - 2) * self.spc, bytes(k * self.spc * SECT))
            self.dsec = {}
        self._chain(new)
        self._flush()
        self._set(c, new[0])
        self._flush()
        self._count(len(new), new[-1])
        return self._slots(d, n)

    def _chain(self, clus):
        for a, b in zip(clus, clus[1:] + [0x0FFFFFFF]):
            self._set(a, b)

    def _count(self, used, last):
        fsi = self._fsinfo()
        if fsi:
            free = struct.unpack_from("<I", fsi, 488)[0]
            if used <= free < self.nclus:
                struct.pack_into("<I", fsi, 488, free - used)
            struct.pack_into("<I", fsi, 492, last)
            self._meta(self.fsinfo, fsi)

    def write_file(self, d, name, data, progress=None, now=None):
        """Crea el archivo name en la carpeta d. No reemplaza."""
        if not self.mirror:
            raise Error("tarjeta con una sola FAT activa: no escribo en ella")
        if len(data) > 0xFFFFFFFF:
            raise Error("archivo demasiado grande")
        self.refresh()
        self.log = None
        raw, long = self._names(d, name)
        nrec = len(self._records(raw, name, long, 0x20, 0, 0, time.localtime()))
        self.notify(INFO, YELLOW, "BUSCANDO ESPACIO...", name)
        slots, end, secs = self._slots(d, nrec)
        size = self.spc * SECT
        clus, done = self._alloc((len(data) + size - 1) // size), 0
        self.notify(BEGIN, YELLOW, "RECIBIENDO ARCHIVO...", name, len(data))
        for a, k in self._spans(clus):
            blk = data[done:done + k * size]
            blk += bytes(-len(blk) % SECT)
            base = done
            self.dev.write(self.data + (a - 2) * self.spc, blk,
                           progress and (lambda n: progress(min(base + n * SECT, len(data)), len(data))))
            done += k * size
        self.notify(KEEP, YELLOW, "GUARDANDO EN LA CARPETA...", name)
        self._chain(clus)
        self._flush()
        recs = self._records(raw, name, long, 0x20, clus[0] if clus else 0, len(data),
                             now or time.localtime())
        if end:
            recs.append(bytes(32))      # nuevo final de la carpeta
        order = []
        for (lba, off), r in zip(slots, recs):
            secs[lba][off:off + 32] = r
            if lba not in order:
                order.append(lba)
        for lba in reversed(order):     # lo visible, al final
            self._meta(lba, secs[lba])
        if clus:
            self._count(len(clus), clus[-1])
        self.notify(RECEIVED, GREEN, "ARCHIVO RECIBIDO", name)
        self.dirs, self.dsec = {}, {}


# ----------------------------------------------------------------- consola
HELP = """  ls [carpeta]           ver el contenido
  cd carpeta             entrar (cd ..  sube,  cd /  va al inicio)
  get archivo [destino]  copiar al PC
  put archivo [carpeta]  copiar del PC a la SD
  undo                   deshacer la ultima subida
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
        self.fat.notify(INFO, WHITE, "CARPETA ABIERTA:", self.cwd())

    def do_pwd(self):
        self.say(self.cwd())

    def meter(self):
        t0 = time.monotonic()

        def show(done, total):
            s = max(time.monotonic() - t0, .001)
            self.say("\r  %3d%%  %s de %s  %.1f KB/s   " % (
                100 * done // total, human(done), human(total), done / 1024 / s), end="")
        return show

    def do_get(self, path, dest=None):
        e = self.walk(path)[-1]
        if e.is_dir:
            raise Error("es una carpeta: por ahora se copia archivo por archivo")
        dest = dest or local_name(e.name)
        if os.path.isdir(dest):
            dest = os.path.join(dest, local_name(e.name))
        if os.path.exists(dest):
            raise Error("ya existe en el PC, no lo reemplazo: " + dest)
        show = self.meter()
        tmp = dest + ".parcial"
        self.fat.notify(BEGIN, YELLOW, "ENVIANDO ARCHIVO...", e.name, e.size)
        try:
            with open(tmp, "wb") as f:
                for d in self.fat.read_file(e, show):
                    f.write(d)
            os.rename(tmp, dest)
            self.fat.notify(SENT, GREEN, "ARCHIVO ENVIADO", e.name)
        except BaseException:
            if os.path.exists(tmp):
                os.remove(tmp)
            raise
        self.say("\r  listo: %s (%s)%s" % (dest, human(e.size), " " * 30))

    def do_put(self, path, dest="."):
        if os.path.isdir(path):
            raise Error("es una carpeta: por ahora se copia archivo por archivo")
        with open(path, "rb") as f:
            data = f.read()
        self.writable()
        self.fat.refresh()              # las carpetas, como estan ahora
        self.path = self.walk(self.cwd())
        name = os.path.basename(os.path.abspath(path))
        try:
            p = self.walk(dest)
        except Error:                   # carpeta/nombre nuevo
            head, _, name = dest.replace("\\", "/").rpartition("/")
            p = self.walk(head or ("/" if dest[:1] in "/\\" else "."))
            if "." not in name:         # una carpeta mal escrita, no un nombre
                raise
        if not p[-1].is_dir:
            raise Error("ya existe en la SD, no lo reemplazo: " + p[-1].name)
        self.fat.write_file(p[-1], name, data, self.meter())
        self.say("\r  listo: %s/%s (%s)%s" % (
            "/".join(e.name for e in p), name, human(len(data)), " " * 30))

    def do_undo(self):
        self.writable()
        self.path = self.path[:1]
        self.fat.undo()
        self.say("  listo: la tarjeta quedo como antes de la ultima subida")

    def writable(self):
        """Un servidor de solo lectura en la SD se cambia por el cable."""
        link = self.fat.dev
        if getattr(link, "version", 2) >= 2:
            return
        if not os.path.exists(PRG):
            raise Error("el SERVIDOR.PRG de la SD es antiguo: compila el nuevo (tools/build_servidor.sh)")
        self.say("  actualizando el servidor del C64 (hasta el reset)...")
        link.upgrade()
        if link.version < 2:
            raise Error("build/servidor/SERVIDOR.PRG es antiguo")

    def stopped(self, text):
        """Avisa en el C64, si se puede, que la copia no termino."""
        try:
            self.fat.notify(KEEP, RED, text)
        except (Error, OSError):
            pass

    def run(self, args):
        if not args:
            return
        cmd = {"dir": "ls", "bajar": "get", "subir": "put", "deshacer": "undo"}.get(args[0].lower(), args[0].lower())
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
        link.upgrade()
        sh = Shell(Fat(link))
        sh.fat.undo_dir = os.path.join(os.path.expanduser("~"), ".c64sd")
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
                if "no responde" not in str(e):
                    sh.stopped("NO SE PUDO COMPLETAR")
            except KeyboardInterrupt:
                print("\n  cancelado")
                link._quiet()
                sh.stopped("CANCELADO")
            except EOFError:
                break
    except Error as e:
        sys.exit(str(e))
    finally:
        ser.close()


if __name__ == "__main__":
    main(sys.argv[1:])
