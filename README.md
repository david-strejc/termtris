# TERMTRIS

*~ 4 Medved & Akiz ~*

Tetris for the Linux terminal, written in pure x86-64 assembly. No libc, no
curses — raw syscalls only (`read`, `write`, `ioctl`, `nanosleep`). Static
binary under 14 KB.

```
   _____  ___  ___  __  __  _____  ___  ___  ___
  |_   _|| __|| _ \|  \/  ||_   _|| _ \|_ _|/ __|
    | |  | _| |   /| |\/| |  | |  |   / | | \__ \
    |_|  |___||_|_\|_|  |_|  |_|  |_|_\|___||___/
```

## Build & run

```sh
make
./termtris
```

Requires `nasm` and `ld` (binutils).

## Controls

| Key | Action |
|-----|--------|
| `a` / `←` | move left |
| `d` / `→` | move right |
| `w` / `↑` | rotate |
| `s` / `↓` | soft drop |
| `SPACE` | hard drop |
| `q` | quit |

## Difficulty

Home screen offers three bear-sized modes (Medvěd = bear):

- **CUB** — gentle, starting level 1
- **BEAR** — proper tetris, starting level 4
- **GRIZZLY** — savage, starting level 8

Gravity speeds up every 10 cleared lines on top of the chosen base.

## Design

- Every tetromino rotation is a single 16-bit word — a 4×4 grid where
  bit = `y*4 + x`. The entire piece table is 56 bytes, and collision,
  locking, drawing and the ghost piece all walk the same bit loop.
- One frame = one `write(2)`. The frame is composed into a buffer with a
  bump pointer and flushed in a single syscall — flicker-free without
  curses.
- Non-blocking input via termios `VMIN=0`; no threads, no `select`.
- xorshift64 RNG seeded from `rdtsc`.

## Testing

`nasm -DTESTFILL` pre-fills two full bottom rows so the first piece lock
must clear both — a deterministic line-clear test despite the random
piece stream.
