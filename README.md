# SendDisk

A cross-platform (macOS / Linux / Windows) remake of the Windows **XDISKWIN2**
MFC utility, written in Flutter. It talks to a NEC **PC-8801** or
**PC-8001mkII** over a null-modem serial cable to transfer disk images and
dump ROMs, using the TransDisk 2.07 protocol by cisc.

## Modes

| Mode            | Purpose                                                          |
|-----------------|------------------------------------------------------------------|
| Send XDISK2.BAS | Bootstrap the PC-88 receiver program over serial (drive AB:)     |
| Receive Disk    | Read a disk in the PC-88's drive and save it as a .d88 image     |
| Send Disk       | Write a .d88 image onto a disk in the PC-88's drive              |
| Get ROM         | Dump the PC-88's ROMs (N88-BASIC, BIOS, kanji, ...)              |
| Send XDISK2-80  | Bootstrap loader for the PC-8001mkII variant                     |

## Disk Image Manager

The **Image Manager** (toolbar button) opens a .d88 image and browses its
filesystem: extract files, add files, delete files, and save the
modified image. Multi-image .d88 containers are supported — the
modified image is spliced back into the container on save.

Supported filesystems:
- **N88-DISK BASIC** — 2D (320KB), 2DD (640KB) and 1D layouts. Add
  files as ASCII text, tokenized BASIC, or machine code (with a load
  address). Filenames are the N88 convention (max 6.3 characters).
- **MS-DOS FAT12** — PC-88 DOS disks, including subdirectory
  navigation. Filenames are the DOS convention (max 8.3).

Many game disks (e.g. 1942) have **no filesystem** — they boot custom
code that reads raw sectors. These images still open in **Sector view**,
which shows a hex dump of any track/sector for inspection.

## Serial setup

- Connect a USB-to-serial adapter to the PC-88's CMT (RS-232) port via a
  null-modem cable.
- In **Settings**, pick the port, baud rate (9600 or 19200; 19200 enables
  burst mode when the machine's siotype supports it), drive, and options.
- The machine must be running the matching receiver:
  - `xdisk2.bas` on PC-8801 (PC-8801mkIISR or later recommended)
  - `xdisK2_80.bas` on PC-8001mkII, loaded via `RSLOAD.BAS` over the CMT line

This can be sent across the serial link using the Send XDISK2.BAS option and typing following on the PC88: `load "COM:N81X"`.

## Protocol notes

- 9600/19200 baud 8N1 with XON/XOFF flow control; optional burst mode
  doubles the baud rate on PC-88 → PC data packets when supported.
- Packets are bit-packed 8→7-bit (`0x40`–`0xBF` wire chars) with
  CRC-16/CCITT framing; data packets may be RLE/LZ77 compressed.
- Received disks are written in D88 format (164-track table,
  688-byte header). Multi-image .d88 containers are supported and
  listed with a dropdown.
- ROM dumps produce `_sys.d88` / `_rom.d88` images like the original.

## Asset provenance

`assets/` contains the receiver payloads bundled by the original tool:
- `xdisk2.bas` — PC-8801 receiver (Shift-JIS), from XDISKWIN2
- `rsload.bas`, `xdisk2_80.bas` — PC-8001mkII loader/receiver from the
  author's TransDisk80 distribution

## Linux

Serial port access requires the `dialout` group:

```sh
sudo usermod -aG dialout $USER   # then log out and back in
```

## Build

```sh
flutter build macos    # or linux / windows
flutter test
```

## Credits

- TransDisk 2.07 protocol & host implementation: **cisc**
- C++ reference port (xdisk3): **bferguson3**
- Windows GUI: XDISKWIN2
