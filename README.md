# Commodore 64 en Tang Nano 9K

Versión **1.0.0** (mando Sega Genesis).

Commodore 64 PAL y NTSC (se elige desde el menú) para la **Sipeed Tang Nano 9K** (Gowin GW1NR-LV9QN88PC6/I5).
Tiene salida HDMI con audio y usa la PSRAM integrada como memoria. Las ROMs
van dentro del bitstream (BSRAM usada como ROM), así que la flash SPI de la
placa queda libre para otras aplicaciones. Está basado en FPGA64 / C64Nano.

> **Estado:** funciona en la placa: arranca hasta `READY.` por HDMI y
> ejecuta BASIC tecleado desde el terminal (`PRINT 2+2` → `4`). Joystick y
> sonido aún sin probar.

> **El repositorio no incluye ROMs.** Usa las tuyas; VICE las trae en su
> carpeta `C64`. Un bitstream compilado con ellas lleva las ROMs de
> Commodore: no lo distribuyas.

## Características

| Bloque | Implementación |
|---|---|
| CPU | 6510: `cpu65xx_fast` de Peter Wendrich (FPGA64) con puerto de E/S $00/$01 |
| Vídeo | VIC-II de FPGA64/C64Nano: 6569 (PAL, HDMI 720x576 a 50 Hz) o 6567R8 (NTSC, HDMI 720x480 a 59,2 Hz); 2 píxeles por dot |
| Sonido | SID 6581 de C64Nano/MiSTer, con filtros; por HDMI (48 kHz) y PWM |
| E/S | 2 x CIA 6526 de C64Nano |
| Memoria | PSRAM integrada: 64 KB de RAM. ROMs (20 KB) en BSRAM dentro del bitstream |
| Teclado | Terminal serie por el USB de la placa (115200 8N1) |
| Joystick | Mando Sega Genesis de 6 botones (o joystick de Atari), puerto 2 (o 1, tecla J del menú), segundo botón por POTX |
| Menú | Cartucho de 16 KB en BSRAM: navega la microSD (FAT16/FAT32), carga `.PRG` y `.CRT`, abre `.D64` / `.D81` |
| Modo disco | Tras arrancar un programa de un `.D64` / `.D81`, `LOAD` al dispositivo 8 lee de esa imagen (juegos multiparte) |
| Cartuchos | Normal 8K/16K/Ultimax, Ocean, C64GS/System 3, Magic Desk, EasyFlash; imagen en el segundo chip de PSRAM |
| EasyFlash | Chips de flash emulados para EAPI: las partidas se guardan en `EFSAVES.DAT` de la SD |
| REU | 1750 de 512 KB (`src/c64/reu_lite.v`) en el segundo chip de PSRAM: STASH, FETCH, SWAP, VERIFY, autoload, IRQ, disparo por `$FF00`. Activa mientras corre un programa (no en el menú ni con un `.CRT`) |

Uso de la FPGA: 8555 / 8640 de lógica, 26 / 26 BSRAM (22 de ellas las
ROMs y el menú), 4318 / 4320 CLS: **llena, no cabe nada más**. Cumple tiempos
con la opción de colocación 2 de Gowin, salvo el reset de los serializadores
HDMI, que ya salía así. Sin emulación del lápiz óptico del VIC. NetSID
(`src/sound/netsid`) queda como SID alternativo más pequeño, no se compila.

Sin disquetera emulada (sí LOAD desde imágenes y puerto IEC para una real),
ni casete; ver
[docs/factibilidad.md](docs/factibilidad.md).

## Qué necesitas

- Tang Nano 9K y un monitor HDMI que acepte 576p a 50 Hz (PAL) o 480p a 60 Hz (NTSC).
- Gowin EDA (probado con 1.9.12.03), Git Bash y Python 3.
- ROMs del C64: BASIC `901226-01`, KERNAL `901227-03` y CHARGEN `901225-01`.
- Para simular, GHDL de msys2 (ucrt64).

## Puesta en marcha

### 1. ROMs

```sh
python tools/make_roms.py --basic basic-901226-01.bin     --kernal kernal-901227-03.bin --chargen chargen-901225-01.bin
```

Genera `src/c64/c64_roms_pkg.vhd`, que no se versiona porque lleva las ROMs.
Hay que regenerarlo para cambiar de KERNAL (por ejemplo, JiffyDOS) y
volver a compilar.

El menú (`menu/`, en C con cc65 en `D:\cc65`) se compila con
`bash tools/build_menu.sh`, que genera `src/c64/c64_menu_pkg.vhd`. Este sí se
versiona, porque es código propio.

### 2. Bitstream

Con el IDE, abre `C64_TN9K.gprj` y ejecuta *Run All*; el resultado queda en
`impl/pnr/c64.fs`. Si añades o quitas fuentes, regenera el proyecto con
`python tools/make_gprj.py`.

Desde Git Bash, sin el IDE:

```sh
PNR=1 bash tools/synth.sh c64 9k
# resultado: build/c64/impl/pnr/c64.fs
```

La ruta de Gowin se cambia con la variable `GW_SH`.

> **Versión de Gowin:** usa la 1.9.12.03. Con la 1.9.12.04 este diseño
> pierde sin avisar 4 KB de la ROM del menú (pantalla negra). Con otra
> versión, comprueba que en `impl/gwsynthesis/c64.vg` el módulo `c64_roms`
> tenga los bloques `qs[0]` a `qs[17]`.

### 3. Grabar

Con Gowin Programmer, `c64.fs` en la flash interna de la FPGA (Embedded
Flash Mode, *embFlash Erase, Program*) o en SRAM para probar. La flash SPI
externa no se usa.

### ROMs desde la flash SPI (opcional)

Con el *generic* `ROMS_IN_BSRAM => false` de `c64_sys`, las ROMs se copian
al arrancar desde la flash SPI (dirección `FLASH_ADDR`) a la PSRAM, y se
liberan 12 BSRAM. La imagen se genera con `tools/make_flash.py` y se graba
con *exFlash C Bin Erase, Program*.

## Uso

### Mando Sega Genesis

El mando va al DB9 de siempre más SELECT (pin 7 del DB9) al pin 41 de la placa.

| Mando | En el juego |
|---|---|
| Cruceta | joystick |
| **B** | disparo |
| **C** | segundo botón (POTX) |
| **A** | arriba (saltar) |
| **Start** | `SPACE` (en el menú, carga) |
| **Y** | `RETURN` |
| **Y + Start** | `RUN/STOP` |
| **Z** | abre o cierra el teclado en pantalla |
| **X** (0,4 s) | menú (como S1) |
| **Y + Z** (2 s) | salir del núcleo (vuelve a cargar la flash interna) |

El teclado en pantalla es una sola casilla: izquierda y derecha recorren
`F1 F3 F5 F7 1 2 Y N` y **B** pulsa la tecla. El segundo botón se lee igual en
los dos puertos.

### Menú

Al encender (y con S1) arranca el menú, que lista la microSD (FAT16 o FAT32,
nombres 8.3). Si la SD no responde, cualquier tecla reintenta.

| Tecla / joystick | Acción |
|---|---|
| CRSR arriba / abajo, joystick | Mover |
| CRSR izquierda / derecha, joystick | Página |
| RETURN, disparo | Entrar en la carpeta o cargar el archivo |
| V, o la barra de arriba | PAL / NTSC (ver abajo) |
| J, o la barra de arriba | Joystick al puerto 1 / puerto 2 (se mantiene hasta apagar) |
| RUN/STOP (Esc) | BASIC |

- `.PRG` entre `$0200` y `$FFFF` (lo que va de `$C000` en adelante pasa por la PSRAM y se copia al arrancar); los que cargan en `$0801` se ejecutan con RUN.
- `.D64` / `.D81`: se abren como una carpeta con sus programas (y archivos
  SEQ / USR); RETURN carga y arranca el elegido, sin KERNAL ni disquetera.
- `.CRT` de los tipos de la tabla de arriba; otro tipo da "TIPO DE CRT NO
  SOPORTADO". S1 vuelve al menú.
- EasyFlash: al volver al menú con S1 después de guardar en un juego, el menú
  copia los sectores modificados a `EFSAVES.DAT` (lo crea la primera vez,
  4 MB, 16 juegos de hasta 4 sectores de 64 KB) y los restaura al cargar el
  juego. Si se apaga sin pasar por el menú, se pierde lo guardado en esa
  sesión. El `.CRT` no se modifica.

### PAL / NTSC

Arranca en PAL. Para cambiar:

- En el menú, joystick arriba desde el primer archivo: sube a la barra.
  Izquierda / derecha elige vídeo o puerto del joystick, disparo lo cambia.
- Tecla V en el menú.
- S2 mantenido y S1: también sirve si el monitor no muestra uno de los modos.

El C64 se reinicia en el otro modo, que se conserva al pulsar S1 pero no al
cortar la energía. En NTSC va a 32,4 MHz, un 1 % más lento que uno real
(32,73 MHz): el PLL no puede dar la frecuencia exacta.

### Teclado por el terminal

Abre el puerto serie USB de la placa (115200 8N1, sin control de flujo).
Cada carácter pulsa la tecla del C64 que lo produce.

| Terminal | C64 |
|---|---|
| Letras (mayúsculas o minúsculas) | La letra, sin SHIFT |
| `! " # $ % & ' ( )` | SHIFT + 1 … 9 |
| `[ ] < > ?` | SHIFT + `:` `;` `,` `.` `/` |
| `^` / `_` / `\` | Flecha arriba / flecha izquierda / libra |
| Enter / Retroceso | RETURN / INST DEL |
| Esc o Ctrl+C | RUN/STOP |
| Ctrl+L | CLR (SHIFT + HOME) |
| Cursores (secuencias ANSI) | Teclas de cursor |

El terminal recibe el eco de lo que se escribe (Enter devuelve CR LF).
Está pensado para teclear a mano: el texto pegado pierde caracteres.

### Archivos de la SD desde el PC

Con `SERVIDOR.PRG` corriendo en el C64 se puede ver la microSD desde el PC, por
el mismo cable USB (115200), bajar archivos (unos 9 KB/s) y subirlos (unos
3,6 KB/s, comprobados sector por sector):

```
bash tools/build_servidor.sh        # build/servidor/SERVIDOR.PRG, copiarlo a la SD
python -m pip install pyserial
python tools/c64sd.py COM3          # ls, cd, get, put, mkdir, rm, mv, undo, pwd, exit
```

Con ventana: `python tools/c64sd_gui.py`, o doble clic en `Tarjeta SD del C64.bat`.
El PC queda a la izquierda y la SD a la derecha, con botones para copiar,
cancelar, deshacer, crear carpetas, cambiar nombres, mover y borrar, y abajo un
terminal del C64. El C64 muestra en pantalla lo que está haciendo, con el
nombre del archivo y una barra de avance. Si el servidor de la SD es antiguo, el
PC envía el nuevo por el cable (dura hasta S1).

`SERVIDOR.PRG` atiende también cualquier terminal serie (PuTTY, 115200) con
órdenes al estilo de Linux: `ls [-l]`, `cd`, `pwd`, `mkdir`, `rmdir`, `rm`, `cp`,
`mv`, `cat`, `run juego.prg`, `clear`, `exit` y `help`. Tab completa, la flecha
arriba repite y Ctrl-C corta. Muestra y acepta nombres largos; los nombres nuevos
son 8.3. Lo hecho en el terminal no se puede deshacer. COM3 lo usa un programa a
la vez: PuTTY o la ventana, que ya trae el terminal.

Para la ventana, el C64 solo entrega sectores; las carpetas FAT16/FAT32 y los nombres largos los
interpreta el PC. Cada sector se comprueba con la CRC de la propia tarjeta. S1
sale del servidor. Si un archivo ya existe, pregunta antes de reemplazarlo, y `undo` deshace el último
cambio hecho desde el PC (lo que había se anota en `~/.c64sd`). `tools/test_c64sd.py` prueba todo sin placa (6502 simulado).

### Botones y conexiones

| Función | Pin / botón |
|---|---|
| Reset | S1, o pulsador externo entre el pin 86 y GND (banco de 1,8 V) |
| RESTORE | S2 |
| Mando: arriba / abajo / izquierda / derecha (DB9 1-4) | 30 / 33 / 34 / 40 |
| Mando: DB9 pin 6 / pin 9 | 29 / 35 |
| Mando: SELECT (DB9 pin 7) | 41 |
| `RECONFIG_N` (salir del núcleo) | 9 |
| microSD (SCK / CMD / CS / DAT0) | 36 / 37 / 38 / 39 (zócalo de la placa) |
| Bus IEC de la disquetera: ATN / CLK / DATA / RESET | 25 / 26 / 27 / 28 (drenador abierto, con adaptador de nivel) |
| Audio PWM izquierdo / derecho (mono) | 77 / 76 |

Los pines son de 3,3 V. Joystick y botones son activos a 0, con pull-up. El
audio PWM necesita un filtro RC.

### Modo disco (LOAD desde la imagen)

Al arrancar un programa de un `.D64` / `.D81` queda activo el modo disco:
cada `LOAD` al dispositivo 8 (del juego o escrito en BASIC) lee el archivo
de esa misma imagen. Así funcionan los juegos multiparte que cargan sus
partes con el `LOAD` del KERNAL.

- Nombres con `0:`, sufijo `,S` / `,P` (se ignora), comodines `?` y `*`.
  `LOAD"X",8` carga en `$0801`; `LOAD"X",8,1` en la dirección del archivo.
- Cómo funciona: el vector `ILOAD` ($0330) apunta a una rutina de 26 bytes
  que la FPGA muestra en `$DFE0` (`$DF00-$DFDF` es la REU). Para el dispositivo 8 enciende la ROM del
  menú, guarda la página cero y `$C000-$CFFF` del juego en la PSRAM, trae el
  estado del menú (FAT, directorio de la imagen) y carga con el código de
  siempre; después lo deja todo como estaba. Otros dispositivos: KERNAL.
- No sirve para juegos con cargador rápido propio ni discos protegidos (para
  eso, disquetera real o SD2IEC por el bus IEC). Sin `LOAD"$",8` ni `SAVE`.
- Mientras está activo, la unidad 8 del bus IEC no se usa para `LOAD`. El
  reset (S1 o pin 86) lo desactiva.

### Disquetera real (bus IEC)

Una 1541/1571/1581 o un SD2IEC se conectan a los pines 25-28 a través de un
adaptador de nivel bidireccional de drenador abierto (módulo de 4 canales con
BSS138, como los de I2C): lado de 3,3 V a la placa, lado de 5 V a la
disquetera. **Nunca directo: el bus IEC es de 5 V.**

| DIN-6 de la disquetera | Señal | Tang Nano 9K (por el adaptador) |
|---|---|---|
| 1 | SRQ | sin conectar |
| 2 | GND | GND |
| 3 | ATN | 25 |
| 4 | CLK | 26 |
| 5 | DATA | 27 |
| 6 | RESET | 28 (opcional: la disquetera se reinicia con el C64) |

El adaptador necesita 3,3 V (LV) y 5 V (HV) de referencia; el pin de 5 V de la
placa sirve. Con la disquetera conectada, `LOAD"*",8,1` y los cargadores
rápidos funcionan como en un C64.

### LEDs

| LED | Encendido significa |
|---|---|
| 0 | La flash respondió (solo con ROMs en flash) |
| 1 | **Error:** petición a la PSRAM con el canal ocupado |
| 2 | **Error:** PSRAM no inicializada |
| 3 | ROMs listas (copiadas, en modo flash) |
| 4 | Raster HDMI enganchado al VIC |
| 5 | Parpadeo: hay reloj |

Arranque normal: 3 y 4 encendidos, 1 y 2 apagados, 5 parpadeando (y el 0,
en modo flash).

### Informe por UART

Desactivado por defecto: con `DEBUG_REPORT => true` en `c64_sys`, en vez
del eco sale cada ~1 s una línea por el puerto serie USB (115200 8N1):

    C64 ST=36 FB=00 CK=0000 A=E5CD D=78 VF=D5

| Campo | Significado |
|---|---|
| ST | bit 0 flash respondió, 1 ROMs listas, 2 PSRAM lista, 3 **error** de desborde PSRAM, 4 HDMI enganchado, 5 C64 fuera de reset (normal: `36`; `37` en modo flash) |
| FB / CK | Solo en modo flash: primer byte y suma de 16 bits de lo copiado (`make_flash.py` imprime los esperados) |
| A / D | Último acceso de la CPU a memoria y el byte leído. En `READY.` ronda $E5CD-$E5D4 (espera de tecla) |
| VF | Cuadros del VIC (debe avanzar unos 50 por línea) |

## Simulación

```sh
FASTBOOT=1 bash sim/run_c64.sh build/flash/c64_flash.bin 300   # ROMS=carpeta de las ROMs de VICE
```

Cada 10 ms imprime los LEDs y la pantalla del C64 como texto. Al final deja
el último cuadro HDMI en `build/sim/c64/frame.ppm`. `FASTBOOT=1` acorta la
prueba de RAM del KERNAL en una copia de las ROMs; sin él, el arranque
tarda unos 2 s simulados. `TRACE=n` vuelca los últimos n accesos a memoria.
Unos 300 ms de simulación tardan ~20 minutos.

## Pendientes / problemas conocidos

- Resueltos: **Sonic** (`Sonic_the_Hedgehog_R5.d81`, con la REU y la carga
  compatible: tecla C, luego G) y **Empire Strikes Back**
  (`empire-strikes-back.d64`). Fallaban porque el trampolín, con el
  cartucho ya oculto, saltaba con `jmp` a una dirección de la ROM del menú:
  ejecutaba lo que hubiera en la RAM, y un BRK ahí reiniciaba los vectores
  del KERNAL (ILOAD perdido: sus LOAD iban al bus IEC vacío) o se colgaba.
- `SAVE` a la imagen (récords de Pacman, etc.): no implementado.
- Juegos EasyFlash guardados por un KungFu Flash traen el EAPI del KFF:
  arrancan, pero no pueden guardar (habría que sustituir su EAPI al cargar).

## Arquitectura

```
tn9k_c64_top ── PLLs (63 MHz PSRAM / 31,5 MHz C64; 157,5 MHz TMDS / 31,5 MHz píxel), hdmi_phy
   └─ c64_sys ─┬─ fpga64_sid_iec   C64: cpu65xx, VIC-II, SID, 2 CIA, PLA   (src/c64, src/cpu)
               ├─ c64_mem          PSRAM die 0: RAM 64 KB; c64_roms en BSRAM (src/memory)
               ├─ flash_loader     (opcional) flash SPI -> PSRAM al arrancar
               ├─ vic2hdmi         búfer de 2 líneas, raster 1008x624 enganchado al VIC
               ├─ hdmi_tx          TMDS, InfoFrames (VIC 17) y audio 48 kHz
               └─ uart_hid         terminal -> teclado del C64
```

Cambios respecto al núcleo de C64Nano:
- `rom_sel` indica la región de cada acceso. Las ROMs se leen de una BSRAM
  propia (`c64_roms`) o, en modo flash, de la PSRAM.
- Las peticiones de memoria se adelantan a los slots `EXT1` / `CPU1`, para
  que la PSRAM (~240 ns) llegue antes que el VIC y la CPU tomen el dato.
- La CPU es `cpu65xx` con pipeline en la ALU. RDY se emula en el *wrapper*.
- La paleta pasa al lado HDMI, y la color RAM se infiere en lugar de usar
  la IP de Gowin.
- Un solo SID.

Más detalle en [docs/factibilidad.md](docs/factibilidad.md).

## Créditos y licencias

- **FPGA64** (VIC-II, cpu65xx, teclado, PLA): Peter Wendrich. Licencia propia
  de uso no comercial.
- **C64Nano** (adaptación a Gowin, integración): Stefan Voss, GPL-3.0.
- **CIA, SID y mejoras del núcleo**: MiSTer (Alexey Melnikov, Dar y otros), GPL.
- **NetSID** (alternativa, no compilada): Jan Derogee, ver `src/sound/netsid/CREDITS`.
- **Librerías SD y SPI del menú**: sdcard-spi-6502-cc65 y spi-6502-cc65 (Nelson Figueroa).
- **Controlador PSRAM**: basado en
  [psram-tang-nano-9k](https://github.com/zf3/psram-tang-nano-9k) de Feng Zhou
  ([Apache 2.0](LICENSE-APACHE-2.0.txt)).
- **HDMI, PLL, pines y flujo de compilación**: del port One Chip MSX para Tang
  Nano 9K.
- **Port a Tang Nano 9K**: Nelson Figueroa.
