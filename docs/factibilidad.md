# Factibilidad: C64 "tipo Ultimate64" en Tang Nano 9K

Fecha: 2026-11-27. Referencia: port One Chip MSX (`D:\Proyectos\onechip_msx_tangnano9k`).

## Veredicto

**Viable** como C64 completo con HDMI, ROMs y biblioteca de juegos en la flash
SPI, cartuchos (incluido EasyFlash) y un menú propio.
**No viable** como Ultimate64 completo. Lo que casi seguro no cabe es la
1541 *true drive* (6502 + 2 VIA + GCR) junto a un SID con filtros, y además no
hay USB host, red ni CPU de gestión independiente.

El dato que decide todo es el presupuesto de LUTs. El MSX ocupó el 98 % de la
GW1NR-9, y el C64 base es de un tamaño parecido.

## Antecedentes

- **C64Nano** (vossstef, derivado de FPGA64/MiST) soporta la 9K **sin C1541**,
  con expansión de memoria limitada, y necesita un MCU externo (BL616) para
  teclado USB y OSD. Confirma que el C64 base cabe y que la 1541 no.
- **VIC64-T9K** usa el VIC-II del C64Nano con un 6502 en la 9K, sobre la PSRAM.

## Recursos (GW1NR-9: 8640 LUT, 6480 FF, 26 BSRAM, 2 x 4 MB PSRAM, flash SPI 4 MB)

Estimación en LUT4 de Gowin, a validar con síntesis:

| Bloque | LUT aprox. | Notas |
|---|---|---|
| 6510 (T65) + puerto E/S | 1300-1600 | |
| VIC-II 656x (FPGA64/MiST) | 2200-3000 | Sprites, colisiones, bad lines |
| SID 6581/8580 | 1200-2200 | Filtro con multiplicadores DSP; versión simple sin filtro ~800 |
| 2 x CIA 6526 | 900-1200 | |
| PLA, bus, cartuchos | 300-600 | EasyFlash/Ocean/Magic Desk mapean en PSRAM |
| PSRAM (de `psram_chan`) | 400-600 | Reutilizado del MSX |
| HDMI con audio (de `hdmi_tx`) | 800-1200 | Reutilizado del MSX |
| Scandoubler / line lock | 200-300 | |
| Cargador flash → PSRAM | 150-250 | Hardware nuevo |
| Teclado UART/PS2, joystick | 300-400 | Reutilizado del MSX, mapa de matriz nuevo |
| **Total base** | **~7700-11300** | Cerca del límite: el rango alto no cabe |
| 1541 true drive | +2500-3500 | **No cabe** salvo recortes fuertes |

BSRAM: color RAM (1 bloque), búferes de línea HDMI (1-2), SID/HDMI (2-4).
Holgado si RAM y ROMs van en PSRAM.

## Memoria

El C64 hace un acceso por semiciclo (VIC en φ1 y CPU en φ2; en bad lines el VIC
toma ambos, pero la CPU está parada). Son unos 500 ns por acceso, y la PSRAM
contesta en unos 250 ns. Esto es mucho más fácil que el VDP del MSX, que pedía
un acceso por dot.

- **Die 0:** 64 KB de RAM, KERNAL, BASIC y CHARGEN (copiados de la flash al
  arrancar), y la ROM del cartucho activo (EasyFlash hasta 1 MB).
- **Die 1:** libre para REU 1750/1764 (hasta 2-4 MB) o GeoRAM. El DMA de la REU
  hace un byte por ciclo, sin problema de ancho de banda.
- **Color RAM:** 1 K x 4 en BSRAM. El VIC la lee en paralelo con la RAM.

## Relojes: el HDMI queda enganchado al C64 sin memoria de cuadro

Es la misma técnica que en el MSX: un búfer de dos líneas y un barrido HDMI
casi estándar.

| | Reloj de dot C64 | Línea C64 | HDMI 27 MHz | Barrido |
|---|---|---|---|---|
| PAL (6569) | 27 x 7/24 = 7,875 MHz (−0,06 %) | 504 dots = 64,00 µs | 2 x 864 px | 864 x 624, 50,08 Hz (576p, 1 línea menos) |
| NTSC (6567R8) | 27 x 10/33 = 8,1818 MHz (exacto) | 520 dots = 63,56 µs | 2 x 858 px | 858 x 526, 59,8 Hz (480p, 1 línea más) |

PLL PAL: 27 × 7/6 = 31,5 MHz de reloj maestro (VCO 504 MHz), con la PSRAM a
63 MHz desde el mismo VCO. **PAL tiene prioridad**: es lo que espera la mayoría
del software, y el MSX solo hizo NTSC.

## La flash como medio de carga

En el MSX la flash la lee la IPL del Z80 por software (comando 0x03), tras
despertarla con 0xAB. Para el C64 se reutilizan los pines y el despertar, y se
añaden dos piezas:

1. **Cargador hardware de arranque:** una FSM que, con el C64 en reset, copia
   de la flash a la PSRAM las ROMs (KERNAL, BASIC, CHARGEN y menú).
2. **Puerto de flash para la CPU** en `$DExx`, al estilo de un cartucho: el
   menú indica una dirección y lee bytes, o lanza un DMA de flash a RAM o PSRAM.

El bitstream va en la flash interna de la GW1NR-9, así que los 4 MB externos
quedan libres. Unos 3,9 MB sirven de biblioteca: cientos de PRG *onefile* y
decenas de CRT EasyFlash.

Esquema propuesto para la flash:

| Offset | Contenido |
|---|---|
| 0x000000 | Cabecera e índice (nombre, tipo, offset, tamaño) |
| 0x001000 | KERNAL 8 K, BASIC 8 K, CHARGEN 4 K, menú 8-16 K |
| 0x010000 | Biblioteca PRG / CRT |

Una herramienta Python, como `make_bios.py` del MSX, genera la imagen.

## El "Ultimate" posible

| Función del Ultimate64 | En TN9K |
|---|---|
| C64 PAL/NTSC con HDMI | Sí |
| Menú de carga | Sí, como ROM de cartucho que ejecuta el propio 6510 (sin OSD superpuesto) |
| Carga de PRG | Sí, DMA de flash a RAM y RUN; también desde SD en una fase posterior |
| Cartuchos CRT (8K/16K, Ocean, Magic Desk, EasyFlash) | Sí, en PSRAM |
| REU | Sí, en el die 1 |
| 1541 true drive / D64 | No probable. Alternativa: dispositivo 8 virtual que solo atiende LOAD del KERNAL (sin fastloaders) |
| Dual SID, USB, red, menú en caliente | No |

Sin 1541 fallan los juegos multicarga en disco y las demos con fastloader
propio. La mayoría del catálogo existe como *onefile* o como CRT EasyFlash, y
ese es el camino práctico.

### Comparación con KungFu Flash

Las funciones extra equivalen a un KungFu Flash integrado en la FPGA: menú en
el C64, carga de PRG, emulación de CRT y disco solo a nivel de KERNAL.

- El KFF hace el trabajo con un STM32. Aquí el mapeo de cartuchos es lógica en
  la FPGA y la carga es por DMA.
- Cada tipo de CRT cuesta LUTs, así que solo cabe un subconjunto: 8K/16K,
  Ocean, Magic Desk, EasyFlash y quizás Final Cartridge III. Action Replay,
  Retro Replay y GMod2 quedan fuera.
- Grabar en EasyFlash (EAPI) es posible, porque la flash SPI admite borrado de
  sectores de 4 KB.
- El firmware del KFF es GPL. Su launcher y su lógica de CRT sirven de
  referencia, pero su protocolo con el STM32 habría que adaptarlo.

## Qué se reutiliza del MSX

- `psram_chan.vhd`: casi directo. `psram_msx.vhd` sirve de modelo para el árbitro.
- `hdmi_tx`, `hdmi_phy`, `tmds_encoder_2`: directos. `vdp2hdmi` sirve de modelo para el line lock.
- `gw_rpll.vhd`, `tn9k.cst` (flash, SD, HDMI, LEDs, joystick), `tn9k.sdc`.
- `uart_kbd.vhd` y `eseps2.vhd`: cambiar el mapa a la matriz del C64.
- `tools/synth.sh`, el flujo de simulación (GHDL) y `flash_dump_top`.
- El T65 no está en el MSX. Viene con FPGA64/MiST, igual que VIC-II, SID y CIA.

## Riesgos

1. **LUTs:** decisivo. Se mide en la fase 0 antes de invertir más.
2. **Licencias:** FPGA64 (Peter Wendrich) tiene licencia propia de uso no
   comercial, y los bloques de MiST/MiSTer son GPL. Las ROMs de Commodore las
   aporta el usuario; las OpenROMs de MEGA65 son una alternativa libre.
3. **Teclado:** el PS/2 del MSX no se probó con teclado real y la placa no tiene
   USB host. Una matriz de C64 real ocupa 16 pines.
4. **Mezcla VHDL/Verilog** en Gowin: ya resuelto en proyectos similares.

## Resultados de la fase 0 (síntesis, 2026-11-27)

Medido con `tools/synth_phase0.sh`: `fpga64_sid_iec` del C64Nano como top, un
solo SID, GW1NR-9, solo síntesis.

| Variante | Lógica / 8640 | Registros | BSRAM |
|---|---|---|---|
| SID MiSTer (`SID=mister`) | 7258 (84 %) | 3119 | 22 / 26 |
| SID NetSID (`SID=netsid`) | 6103 (71 %) | 2793 | 14 / 26 |
| CPU cpu65xx + SID MiSTer (`CPU=wendrich`) | 7206 (83 %) | 3067 | 24 / 26 |
| CPU cpu65xx + NetSID | **5849 (68 %)** | 2741 | 16 / 26 |

CPU: el T65 ocupa 887 de lógica. El `cpu65xx_fast` de Peter Wendrich (copiado
de `fpga-6502-16k`, en `src/cpu`) ocupa 761 más 2 BSRAM para la tabla de
opcodes. Es la CPU original de FPGA64, con ciclos exactos y opcodes
ilegales. El *wrapper* `cpu_6510_wendrich.vhd` se llama igual que
`cpu_6510`, ignora `rdy` porque el núcleo ya detiene las lecturas con BA, y
genera `nmi_ack` al leer `$FFFA`.

Desglose con el SID MiSTer: VIC 1712, SID 2785, 2 CIA 975, CPU 887, teclado
USB 249 (se reemplaza), paleta 189 y lógica de unión ~460. NetSID ocupa 1474
y usa 4 multiplicadores.

Lo que se reutiliza del MSX, medido allí: PSRAM 336, HDMI con audio ~440,
line lock 124, teclado UART 140, top/PLL/reset ~180, más ~150 del cargador de
flash. Suma ~1350.

| Sistema completo estimado | Lógica | Margen para extras |
|---|---|---|
| Con SID MiSTer | ~8500 (98 %) | Ninguno, como el MSX |
| Con NetSID | ~7350 (85 %) | ~1300 para cartuchos, puerto de flash, menú y REU |

Comparación de los dos SID:

- **MiSTer:** 6581 y 8580, formas de onda combinadas con tablas del chip real,
  no linealidad del DAC y curvas de filtro por modelo. Es la fidelidad del
  MiSTer.
- **NetSID** (copia en `src/sound/netsid`, pasada a un solo reloj con enable):
  solo 6581 y un filtro más simple. Combina las formas de onda con un OR,
  cuando en el chip real se parecen más a un AND: los timbres combinados
  (pulso + sierra, etc.) suenan mal. Pasarlo a AND no cuesta lógica y se
  acerca más al chip real, aunque sin igualar las tablas del SID MiSTer.

El *wrapper* `sid_netsid_top` tiene los puertos de `sid_top`, así que el SID se
cambia sin tocar el resto.

## Estado (2026-11-27)

Fase 1 hecha y probada en la placa: el sistema completo (cpu65xx + SID
MiSTer) arranca hasta `READY.` por HDMI y ejecuta BASIC tecleado desde el
terminal. A petición del usuario, las ROMs van en BSRAM dentro del bitstream:
la flash SPI queda libre para otras aplicaciones. Ocupa 7432 / 8640 de
lógica (87 %) y 22 / 26 BSRAM, y cumple tiempos (36 MHz para 31,5). Ver
[README](../README.md).

Consecuencia para la fase 3: quedan solo 4 BSRAM, y la biblioteca de
PRG/CRT tendrá que vivir en la flash SPI (zona propia, sin tocar lo que el
usuario tenga) o en la microSD.

Hallazgos de la fase 1:
- La PSRAM necesita adelantar las peticiones del núcleo a `EXT1` / `CPU1`.
- `cpu65xx` necesita pipeline en la ALU para llegar a 31,5 MHz, y RDY
  emulado en el *wrapper*. Sin RDY, la CPU ejecutaba un BRK en la primera
  *bad line*.
- Pasar la paleta al lado HDMI y las ROMs a la PSRAM deja la ocupación muy
  por debajo de lo estimado (~8500).

## Plan por fases

0. **Prueba de síntesis (1-2 días):** sintetizar T65 + VIC-II + CIA + SID de
   FPGA64/MiST para la GW1NR-9 sin nada más y medir LUTs. Si pasa de ~6500,
   reducir el SID (sin filtro) o buscar un VIC más compacto.
1. Cargador flash → PSRAM, C64 PAL en BASIC por HDMI 576p, teclado UART.
2. SID y audio HDMI, y joystick.
3. Imagen de flash, menú-cartucho, carga de PRG y CRT (EasyFlash).
4. Opcional, según espacio: REU, SD con FAT, dispositivo 8 virtual, NTSC.
