; ============================================================
; TERMTRIS - Tetris for Linux terminal, pure x86-64 assembly.
; No libc. Raw syscalls only. nasm -felf64 + ld.
;
; Design notes (the "own path" choices):
;   * Every tetromino rotation is one 16-bit word: a 4x4 grid,
;     bit = y*4 + x. The whole piece table is 56 bytes.
;   * Collision / lock / draw all walk the same bit loop -
;     there is exactly one geometry representation in the game.
;   * One frame = one write(2). The frame is composed into a
;     buffer with a bump pointer, then flushed in a single
;     syscall - zero flicker without curses.
;   * Ghost piece rendered as dim shade blocks.
;   * RNG: xorshift64 seeded from rdtsc.
;
; Keys: a/d or arrows move, w/up rotate, s/down soft drop,
;       SPACE hard drop, q quit.
; ============================================================

BITS 64
global _start

%define SYS_READ       0
%define SYS_WRITE      1
%define SYS_IOCTL      16
%define SYS_NANOSLEEP  35
%define SYS_EXIT       60

%define TCGETS   0x5401
%define TCSETS   0x5402

%define BW 10                       ; board width  (cells)
%define BH 20                       ; board height (cells)

%macro EMIT 1                       ; append constant string to frame
    lea     rsi, [%1]
    mov     edx, %1 %+ _len
    call    emit
%endmacro

; ------------------------------------------------------------
section .data

; 7 pieces x 4 rotations, one 16-bit mask each (bit = y*4+x)
pieces:
    dw 0x00F0, 0x4444, 0x0F00, 0x2222   ; I
    dw 0x0066, 0x0066, 0x0066, 0x0066   ; O
    dw 0x0072, 0x0262, 0x0270, 0x0232   ; T
    dw 0x0036, 0x0462, 0x0360, 0x0231   ; S
    dw 0x0063, 0x0264, 0x0630, 0x0132   ; Z
    dw 0x0071, 0x0226, 0x0470, 0x0322   ; J
    dw 0x0074, 0x0622, 0x0170, 0x0223   ; L

colordig:  db '6','3','5','2','1','4','7'   ; bright: cyan yel mag grn red blu wht
scoretbl:  dd 0, 100, 300, 500, 800

s_init:    db 0x1b,"[2J",0x1b,"[?25l"
s_init_len equ $-s_init
s_home:    db 0x1b,"[H"
s_home_len equ $-s_home
s_reset:   db 0x1b,"[0m"
s_reset_len equ $-s_reset
s_bye:     db 0x1b,"[0m",0x1b,"[?25h",0x1b,"[2J",0x1b,"[H"
s_bye_len  equ $-s_bye

title:     db "   T E R M T R I S",10
title_len  equ $-title
topb:      db "  +--------------------+",10
topb_len   equ $-topb
botb:      db "  +--------------------+",10
botb_len   equ $-botb
s_left:    db "  |"
s_left_len equ $-s_left
s_right:   db 0x1b,"[0m|"
s_right_len equ $-s_right

c_pre:     db 0x1b,"[9"                          ; + digit + c_post
c_pre_len  equ $-c_pre
c_post:    db "m",0xe2,0x96,0x88,0xe2,0x96,0x88  ; m + two full blocks
c_post_len equ $-c_post
c_ghost:   db 0x1b,"[90m",0xe2,0x96,0x91,0xe2,0x96,0x91  ; dim light-shade
c_ghost_len equ $-c_ghost
c_empty:   db 0x1b,"[90m",0xc2,0xb7," "          ; dim middle dot grid
c_empty_len equ $-c_empty
sp2:       db "  "
sp2_len    equ $-sp2

lbl_next:  db "    NEXT"
lbl_next_len equ $-lbl_next
pv_pad:    db "    "
pv_pad_len equ $-pv_pad
lbl_score: db "    SCORE "
lbl_score_len equ $-lbl_score
lbl_lines: db "    LINES "
lbl_lines_len equ $-lbl_lines
lbl_level: db "    LEVEL "
lbl_level_len equ $-lbl_level
help:      db "  a/d move  w rotate  s drop  SPACE slam  q quit",10
help_len   equ $-help
gomsg:     db "  GAME OVER  SCORE "
gomsg_len  equ $-gomsg

; ---- home screen -------------------------------------------
blankln:   db 10
blankln_len equ $-blankln
art1:      db "   _____  ___  ___  __  __  _____  ___  ___  ___ ",10
art1_len   equ $-art1
art2:      db "  |_   _|| __|| _ \|  \/  ||_   _|| _ \|_ _|/ __|",10
art2_len   equ $-art2
art3:      db "    | |  | _| |   /| |\/| |  | |  |   / | | \__ \",10
art3_len   equ $-art3
art4:      db "    |_|  |___||_|_\|_|  |_|  |_|  |_|_\|___||___/",10
art4_len   equ $-art4
ded:       db "         ",0x1b,"[93m~  4  M e d v e d  &  A k i z  ~",0x1b,"[0m",10
ded_len    equ $-ded
seldiff:   db "        SELECT DIFFICULTY",10
seldiff_len equ $-seldiff
%define MLEN 19
mnames:    db "CUB      gentle    "
           db "BEAR     proper    "
           db "GRIZZLY  savage    "
sel_on:    db "      ",0x1b,"[93m> "
sel_on_len equ $-sel_on
sel_off:   db "      ",0x1b,"[90m  "
sel_off_len equ $-sel_off
endln:     db 0x1b,"[0m",10
endln_len  equ $-endln
thelp:     db "   w/s choose    ENTER or SPACE start    q quit",10
thelp_len  equ $-thelp
diffmap:   db 0, 3, 7                    ; menu index -> starting level
lbl_mode:  db "    MODE  "
lbl_mode_len equ $-lbl_mode
ded2:      db "  ",0x1b,"[90m4 Medved & Akiz",0x1b,"[0m",10
ded2_len   equ $-ded2

; ------------------------------------------------------------
section .bss

termios_old: resb 64
termios_raw: resb 64
board:       resb BW*BH             ; 0 = empty, 1..7 = piece color
cur:         resd 1
rot:         resd 1
px:          resd 1
py:          resd 1
nextp:       resd 1
score:       resq 1
lines:       resd 1
level:       resd 1
gravcnt:     resd 1
ghosty:      resd 1
menusel:     resd 1
baselevel:   resd 1
rng:         resq 1
outp:        resq 1                 ; frame buffer bump pointer
obuf:        resb 16384
ibuf:        resb 64
ts:          resq 2
numbuf:      resb 24

; ------------------------------------------------------------
section .text

; ---- frame buffer helpers ----------------------------------
; emit: append rsi/rdx bytes at [outp]
emit:
    mov     rdi, [outp]
    mov     rcx, rdx
    rep movsb
    mov     [outp], rdi
    ret

; emitc: append the byte in al
emitc:
    mov     rdi, [outp]
    stosb
    mov     [outp], rdi
    ret

; emitnum: append unsigned rax as decimal
emitnum:
    lea     rsi, [numbuf+24]
    mov     rcx, 10
.digit:
    xor     edx, edx
    div     rcx
    add     dl, '0'
    dec     rsi
    mov     [rsi], dl
    test    rax, rax
    jnz     .digit
    lea     rdx, [numbuf+24]
    sub     rdx, rsi
    jmp     emit

; ---- rng ----------------------------------------------------
; xorshift64 -> rax
rand:
    mov     rax, [rng]
    mov     rcx, rax
    shl     rcx, 13
    xor     rax, rcx
    mov     rcx, rax
    shr     rcx, 7
    xor     rax, rcx
    mov     rcx, rax
    shl     rcx, 17
    xor     rax, rcx
    mov     [rng], rax
    ret

; ---- geometry ----------------------------------------------
; collide(edi=piece, esi=rot, edx=px, ecx=py) -> eax=1 hit
collide:
    push    rbx
    mov     eax, edi
    shl     eax, 2
    add     eax, esi
    movzx   ebx, word [pieces + rax*2]
    xor     r8d, r8d                ; bit index
.bit:
    bt      ebx, r8d
    jnc     .next
    mov     r9d, r8d
    and     r9d, 3
    add     r9d, edx                ; cell x
    mov     r10d, r8d
    shr     r10d, 2
    add     r10d, ecx               ; cell y
    cmp     r9d, 0
    jl      .hit
    cmp     r9d, BW
    jge     .hit
    cmp     r10d, BH
    jge     .hit
    cmp     r10d, 0
    jl      .next                   ; above the well is fine
    imul    r11d, r10d, BW
    add     r11d, r9d
    cmp     byte [board + r11], 0
    jne     .hit
.next:
    inc     r8d
    cmp     r8d, 16
    jl      .bit
    xor     eax, eax
    pop     rbx
    ret
.hit:
    mov     eax, 1
    pop     rbx
    ret

; covers(edi=x, esi=y, edx=px, ecx=py, r8d=mask) -> eax=1
covers:
    mov     eax, edi
    sub     eax, edx
    js      .no
    cmp     eax, 4
    jge     .no
    mov     r9d, esi
    sub     r9d, ecx
    js      .no
    cmp     r9d, 4
    jge     .no
    shl     r9d, 2
    add     eax, r9d
    bt      r8d, eax
    jnc     .no
    mov     eax, 1
    ret
.no:
    xor     eax, eax
    ret

; ---- game ops ----------------------------------------------
lock_piece:
    push    rbx
    mov     eax, [cur]
    shl     eax, 2
    add     eax, [rot]
    movzx   r8d, word [pieces + rax*2]
    mov     edx, [px]
    mov     ecx, [py]
    mov     ebx, [cur]
    inc     ebx                     ; stored cell = piece+1
    xor     r9d, r9d
.bit:
    bt      r8d, r9d
    jnc     .next
    mov     eax, r9d
    and     eax, 3
    add     eax, edx
    mov     r10d, r9d
    shr     r10d, 2
    add     r10d, ecx
    imul    r10d, r10d, BW
    add     r10d, eax
    mov     [board + r10], bl
.next:
    inc     r9d
    cmp     r9d, 16
    jl      .bit
    pop     rbx
    ret

clear_lines:
    push    rbx
    xor     ebx, ebx                ; cleared count
    mov     r8d, BH-1               ; y
.row:
    cmp     r8d, 0
    jl      .score
    imul    r9d, r8d, BW
    xor     ecx, ecx
.cell:
    cmp     byte [board + r9 + rcx], 0
    je      .notfull
    inc     ecx
    cmp     ecx, BW
    jl      .cell
    ; row full: pull everything above down one row
    inc     ebx
    mov     r10d, r8d
.shift:
    test    r10d, r10d
    jz      .zerotop
    imul    r11d, r10d, BW
    lea     rdi, [board + r11]
    lea     rsi, [rdi - BW]
    mov     ecx, BW
    rep movsb
    dec     r10d
    jmp     .shift
.zerotop:
    lea     rdi, [board]
    xor     eax, eax
    mov     ecx, BW
    rep stosb
    jmp     .row                    ; re-check same y (a new row fell in)
.notfull:
    dec     r8d
    jmp     .row
.score:
    test    ebx, ebx
    jz      .out
    mov     eax, [level]
    inc     eax
    imul    eax, dword [scoretbl + rbx*4]
    add     [score], rax
    add     [lines], ebx
    mov     eax, [lines]
    xor     edx, edx
    mov     ecx, 10
    div     ecx
    add     eax, [baselevel]
    mov     [level], eax
.out:
    pop     rbx
    ret

spawn:
    mov     eax, [nextp]
    mov     [cur], eax
    call    rand
    xor     edx, edx
    mov     rcx, 7
    div     rcx
    mov     [nextp], edx
    mov     dword [rot], 0
    mov     dword [px], 3
    mov     dword [py], 0
    mov     edi, [cur]
    xor     esi, esi
    mov     edx, 3
    xor     ecx, ecx
    call    collide
    test    eax, eax
    jnz     game_over
    ret

; step_down: gravity by one; locks + clears + respawns on floor
step_down:
    mov     edi, [cur]
    mov     esi, [rot]
    mov     edx, [px]
    mov     ecx, [py]
    inc     ecx
    call    collide
    test    eax, eax
    jnz     .land
    inc     dword [py]
    ret
.land:
    call    lock_piece
    call    clear_lines
    call    spawn
    ret

do_rotate:
    mov     esi, [rot]
    inc     esi
    and     esi, 3
    mov     edi, [cur]
    mov     edx, [px]
    mov     ecx, [py]
    call    collide                 ; in place
    test    eax, eax
    jz      .ok
    dec     edx                     ; kick left
    call    collide
    test    eax, eax
    jz      .ok
    add     edx, 2                  ; kick right
    call    collide
    test    eax, eax
    jz      .ok
    sub     edx, 3                  ; kick left 2 (vertical I at wall)
    call    collide
    test    eax, eax
    jz      .ok
    add     edx, 4                  ; kick right 2
    call    collide
    test    eax, eax
    jz      .ok
    ret
.ok:
    mov     [rot], esi
    mov     [px], edx
    ret

hard_drop:
.fall:
    mov     edi, [cur]
    mov     esi, [rot]
    mov     edx, [px]
    mov     ecx, [py]
    inc     ecx
    call    collide
    test    eax, eax
    jnz     .land
    inc     dword [py]
    add     qword [score], 2
    jmp     .fall
.land:
    jmp     step_down               ; already grounded -> locks

calc_ghost:
    mov     eax, [py]
    mov     [ghosty], eax
.fall:
    mov     edi, [cur]
    mov     esi, [rot]
    mov     edx, [px]
    mov     ecx, [ghosty]
    inc     ecx
    call    collide
    test    eax, eax
    jnz     .done
    inc     dword [ghosty]
    jmp     .fall
.done:
    ret

; ---- input --------------------------------------------------
poll_input:
    push    r12
    push    r13
    xor     edi, edi
    lea     rsi, [ibuf]
    mov     edx, 64
    xor     eax, eax                ; SYS_READ
    syscall
    test    rax, rax
    jle     .done
    mov     r12, rax                ; count
    xor     r13d, r13d              ; index
.next:
    cmp     r13, r12
    jge     .done
    movzx   eax, byte [ibuf + r13]
    inc     r13
    cmp     al, 0x1b
    jne     .key
    ; arrow: ESC [ A..D
    lea     rcx, [r13 + 1]
    cmp     rcx, r12
    jge     .done
    cmp     byte [ibuf + r13], '['
    jne     .next
    movzx   eax, byte [ibuf + r13 + 1]
    add     r13, 2
    cmp     al, 'A'
    je      .as_w
    cmp     al, 'B'
    je      .as_s
    cmp     al, 'C'
    je      .as_d
    cmp     al, 'D'
    je      .as_a
    jmp     .next
.as_w:  mov al, 'w'
        jmp .key
.as_s:  mov al, 's'
        jmp .key
.as_d:  mov al, 'd'
        jmp .key
.as_a:  mov al, 'a'
.key:
    cmp     al, 'q'
    je      quit
    cmp     al, 'a'
    je      .left
    cmp     al, 'd'
    je      .right
    cmp     al, 'w'
    je      .rot
    cmp     al, 's'
    je      .soft
    cmp     al, ' '
    je      .slam
    jmp     .next
.left:
    mov     edi, [cur]
    mov     esi, [rot]
    mov     edx, [px]
    dec     edx
    mov     ecx, [py]
    call    collide
    test    eax, eax
    jnz     .next
    dec     dword [px]
    jmp     .next
.right:
    mov     edi, [cur]
    mov     esi, [rot]
    mov     edx, [px]
    inc     edx
    mov     ecx, [py]
    call    collide
    test    eax, eax
    jnz     .next
    inc     dword [px]
    jmp     .next
.rot:
    call    do_rotate
    jmp     .next
.soft:
    add     qword [score], 1
    call    step_down
    jmp     .next
.slam:
    call    hard_drop
    jmp     .next
.done:
    pop     r13
    pop     r12
    ret

; ---- rendering ----------------------------------------------
render:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    call    calc_ghost
    lea     rax, [obuf]
    mov     [outp], rax
    EMIT    s_home
    EMIT    title
    EMIT    topb
    mov     eax, [cur]              ; active mask -> r13d
    shl     eax, 2
    add     eax, [rot]
    movzx   r13d, word [pieces + rax*2]
    xor     ebx, ebx                ; y
.row:
    EMIT    s_left
    xor     r12d, r12d              ; x
.col:
    mov     edi, r12d               ; active piece here?
    mov     esi, ebx
    mov     edx, [px]
    mov     ecx, [py]
    mov     r8d, r13d
    call    covers
    test    eax, eax
    jnz     .active
    mov     edi, r12d               ; ghost here?
    mov     esi, ebx
    mov     edx, [px]
    mov     ecx, [ghosty]
    mov     r8d, r13d
    call    covers
    test    eax, eax
    jnz     .ghost
    imul    eax, ebx, BW            ; settled cell?
    add     eax, r12d
    movzx   ebp, byte [board + rax]
    test    ebp, ebp
    jz      .empty
    jmp     .block
.active:
    mov     ebp, [cur]
    inc     ebp
.block:
    EMIT    c_pre
    mov     al, [colordig + rbp - 1]
    call    emitc
    EMIT    c_post
    jmp     .colend
.ghost:
    EMIT    c_ghost
    jmp     .colend
.empty:
    EMIT    c_empty
.colend:
    inc     r12d
    cmp     r12d, BW
    jl      .col
    EMIT    s_right
    ; ---- side panel per row ----
    cmp     ebx, 1
    je      .sd_next
    cmp     ebx, 9
    je      .sd_score
    cmp     ebx, 11
    je      .sd_lines
    cmp     ebx, 13
    je      .sd_level
    cmp     ebx, 15
    je      .sd_mode
    cmp     ebx, 3
    jl      .sd_end
    cmp     ebx, 6
    jg      .sd_end
    ; preview rows 3..6 show next piece rot 0
    EMIT    pv_pad
    mov     eax, [nextp]
    shl     eax, 2
    movzx   r14d, word [pieces + rax*2]
    mov     r15d, ebx
    sub     r15d, 3
    shl     r15d, 2                 ; bit base of this mini row
    xor     ebp, ebp
.pv:
    bt      r14d, r15d
    jnc     .pvempty
    EMIT    c_pre
    mov     eax, [nextp]
    mov     al, [colordig + rax]
    call    emitc
    EMIT    c_post
    jmp     .pvnext
.pvempty:
    EMIT    sp2
.pvnext:
    inc     r15d
    inc     ebp
    cmp     ebp, 4
    jl      .pv
    EMIT    s_reset
    jmp     .sd_end
.sd_next:
    EMIT    lbl_next
    jmp     .sd_end
.sd_score:
    EMIT    lbl_score
    mov     rax, [score]
    call    emitnum
    jmp     .sd_end
.sd_lines:
    EMIT    lbl_lines
    mov     eax, [lines]
    call    emitnum
    jmp     .sd_end
.sd_level:
    EMIT    lbl_level
    mov     eax, [level]
    inc     eax
    call    emitnum
    jmp     .sd_end
.sd_mode:
    EMIT    lbl_mode
    mov     eax, [menusel]
    imul    eax, eax, MLEN
    lea     rsi, [mnames + rax]
    mov     edx, 7
    call    emit
.sd_end:
    mov     al, 10
    call    emitc
    inc     ebx
    cmp     ebx, BH
    jl      .row
    EMIT    botb
    EMIT    help
    EMIT    ded2
    ; flush the frame in one write
    mov     rdx, [outp]
    lea     rsi, [obuf]
    sub     rdx, rsi
    mov     edi, 1
    mov     eax, SYS_WRITE
    syscall
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; ---- home screen --------------------------------------------
title_render:
    push    rbx
    lea     rax, [obuf]
    mov     [outp], rax
    EMIT    s_home
    EMIT    blankln
    EMIT    art1
    EMIT    art2
    EMIT    art3
    EMIT    art4
    EMIT    blankln
    EMIT    ded
    EMIT    blankln
    EMIT    seldiff
    EMIT    blankln
    xor     ebx, ebx                ; menu row
.mrow:
    cmp     ebx, [menusel]
    je      .on
    EMIT    sel_off
    jmp     .name
.on:
    EMIT    sel_on
.name:
    mov     eax, ebx
    imul    eax, eax, MLEN
    lea     rsi, [mnames + rax]
    mov     edx, MLEN
    call    emit
    EMIT    endln
    inc     ebx
    cmp     ebx, 3
    jl      .mrow
    EMIT    blankln
    EMIT    thelp
    mov     rdx, [outp]
    lea     rsi, [obuf]
    sub     rdx, rsi
    mov     edi, 1
    mov     eax, SYS_WRITE
    syscall
    pop     rbx
    ret

; title_input -> eax=1 when start chosen
title_input:
    push    r12
    push    r13
    xor     edi, edi
    lea     rsi, [ibuf]
    mov     edx, 64
    xor     eax, eax                ; SYS_READ
    syscall
    test    rax, rax
    jle     .none
    mov     r12, rax
    xor     r13d, r13d
.next:
    cmp     r13, r12
    jge     .none
    movzx   eax, byte [ibuf + r13]
    inc     r13
    cmp     al, 0x1b
    jne     .key
    lea     rcx, [r13 + 1]
    cmp     rcx, r12
    jge     .none
    cmp     byte [ibuf + r13], '['
    jne     .next
    movzx   eax, byte [ibuf + r13 + 1]
    add     r13, 2
    cmp     al, 'A'
    je      .up
    cmp     al, 'B'
    je      .down
    jmp     .next
.key:
    cmp     al, 'q'
    je      quit
    cmp     al, 'w'
    je      .up
    cmp     al, 's'
    je      .down
    cmp     al, 10
    je      .start
    cmp     al, 13
    je      .start
    cmp     al, ' '
    je      .start
    jmp     .next
.up:
    mov     eax, [menusel]
    dec     eax
    jns     .setsel
    mov     eax, 2
.setsel:
    mov     [menusel], eax
    jmp     .next
.down:
    mov     eax, [menusel]
    inc     eax
    cmp     eax, 3
    jl      .setsel
    xor     eax, eax
    jmp     .setsel
.start:
    mov     eax, 1
    jmp     .out
.none:
    xor     eax, eax
.out:
    pop     r13
    pop     r12
    ret

title_screen:
.loop:
    call    title_render
    call    title_input
    test    eax, eax
    jnz     .start
    mov     qword [ts], 0
    mov     qword [ts + 8], 30000000
    mov     eax, SYS_NANOSLEEP
    lea     rdi, [ts]
    xor     esi, esi
    syscall
    jmp     .loop
.start:
    mov     eax, [menusel]
    movzx   eax, byte [diffmap + rax]
    mov     [baselevel], eax
    mov     [level], eax
    ret

; ---- terminal -----------------------------------------------
restore_term:
    mov     eax, SYS_IOCTL
    xor     edi, edi
    mov     esi, TCSETS
    lea     rdx, [termios_old]
    syscall
    ret

; ---- endings ------------------------------------------------
quit:
    call    restore_term
    mov     edi, 1
    lea     rsi, [s_bye]
    mov     edx, s_bye_len
    mov     eax, SYS_WRITE
    syscall
    xor     edi, edi
    mov     eax, SYS_EXIT
    syscall

game_over:
    call    restore_term
    lea     rax, [obuf]
    mov     [outp], rax
    EMIT    s_reset
    EMIT    gomsg
    mov     rax, [score]
    call    emitnum
    mov     al, 10
    call    emitc
    lea     rsi, [obuf]
    mov     rdx, [outp]
    sub     rdx, rsi
    mov     edi, 1
    mov     eax, SYS_WRITE
    syscall
    ; show cursor again
    mov     edi, 1
    lea     rsi, [s_bye]
    mov     edx, s_bye_len - 6      ; skip the trailing clear+home
    mov     eax, SYS_WRITE
    syscall
    xor     edi, edi
    mov     eax, SYS_EXIT
    syscall

; ---- entry --------------------------------------------------
_start:
    ; save termios, build raw copy
    mov     eax, SYS_IOCTL
    xor     edi, edi
    mov     esi, TCGETS
    lea     rdx, [termios_old]
    syscall
    lea     rsi, [termios_old]
    lea     rdi, [termios_raw]
    mov     ecx, 60
    rep movsb
    and     dword [termios_raw + 12], ~(2 | 8)   ; ~(ICANON|ECHO)
    mov     byte [termios_raw + 22], 0           ; VTIME = 0
    mov     byte [termios_raw + 23], 0           ; VMIN  = 0 -> non-blocking read
    mov     eax, SYS_IOCTL
    xor     edi, edi
    mov     esi, TCSETS
    lea     rdx, [termios_raw]
    syscall

    ; clear screen, hide cursor
    mov     edi, 1
    lea     rsi, [s_init]
    mov     edx, s_init_len
    mov     eax, SYS_WRITE
    syscall

    ; seed rng from tsc
    rdtsc
    shl     rdx, 32
    or      rax, rdx
    mov     rcx, 0x9E3779B97F4A7C15
    xor     rax, rcx
    or      rax, 1
    mov     [rng], rax

    ; home screen: dedication + difficulty pick
    call    title_screen

    ; wipe title, start game
    mov     edi, 1
    lea     rsi, [s_init]
    mov     edx, s_init_len
    mov     eax, SYS_WRITE
    syscall

%ifdef TESTFILL
    ; test hook: two full bottom rows -> first lock must clear both
    lea     rdi, [board + 18*BW]
    mov     al, 1
    mov     ecx, 2*BW
    rep stosb
%endif
    call    rand
    xor     edx, edx
    mov     rcx, 7
    div     rcx
    mov     [nextp], edx
    call    spawn

mainloop:
    call    poll_input
    ; gravity: every (22 - 2*level) ticks, floor 3; tick = 30ms
    mov     ecx, [level]
    add     ecx, ecx
    mov     edx, 22
    sub     edx, ecx
    cmp     edx, 3
    jge     .gd
    mov     edx, 3
.gd:
    mov     eax, [gravcnt]
    inc     eax
    mov     [gravcnt], eax
    cmp     eax, edx
    jl      .nograv
    mov     dword [gravcnt], 0
    call    step_down
.nograv:
    call    render
    mov     qword [ts], 0
    mov     qword [ts + 8], 30000000
    mov     eax, SYS_NANOSLEEP
    lea     rdi, [ts]
    xor     esi, esi
    syscall
    jmp     mainloop
