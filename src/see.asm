; ============================================================
; Copyright (c) 2026 Marek Suchy <marek.suchy@gmail.com>
; Vsetky prava vyhradene / All rights reserved.
; ============================================================

; ============================================================
; see.asm - Static Exchange Evaluation (swap algorithm, bitboard)
; ============================================================

%include "chess.inc"

%define BB_NOT_FILE_H 0x7F7F7F7F7F7F7F7F
%define BB_NOT_FILE_A 0xFEFEFEFEFEFEFEFE

DEFAULT REL

section .data

global see

; hodnoty figur v centipwnych (zhoda s eval.asm)
see_values:
    dd 0            ; EMPTY
    dd 100          ; PAWN
    dd 320          ; KNIGHT
    dd 330          ; BISHOP
    dd 500          ; ROOK
    dd 900          ; QUEEN
    dd 20000        ; KING

section .text

extern board, side
extern bb_occ, bb_pieces
extern bb_knight_attacks, bb_king_attacks
extern bb_attacks_bishop, bb_attacks_rook
extern promo_pieces

%ifdef SEE_DIFF
extern see_old
extern write_cstr, print_number, msg_newline
extern uci_emit_fen

see:
    ; wrapper: spocita NEW aj OLD, pri nesulade vypise pripad; vracia NEW
    push r12
    push r13
    push r14
    movzx r12d, ax
    call see_new
    mov r13d, eax               ; new
    mov eax, r12d
    call see_old
    mov r14d, eax               ; old
    cmp r14d, r13d
    je .ok
    lea rdi, [see_diff_msg1]
    call write_cstr
    mov eax, r12d
    call print_number
    lea rdi, [see_diff_msg2]
    call write_cstr
    movsxd rax, r13d
    call print_number
    lea rdi, [see_diff_msg3]
    call write_cstr
    movsxd rax, r14d
    call print_number
    lea rdi, [see_diff_msg4]
    call write_cstr
    call uci_emit_fen
    lea rdi, [msg_newline]
    call write_cstr
.ok:
    mov eax, r13d
    pop r14
    pop r13
    pop r12
    ret

section .rodata
see_diff_msg1: db "SEEDIFF mv=", 0
see_diff_msg2: db " new=", 0
see_diff_msg3: db " old=", 0
see_diff_msg4: db " fen=", 0
section .text
%endif

; ============================================================
; see - staticka vymenna evaluacia tahu na aktualnej pozicii
; Vstup:  ax = 16-bit tah (from/to/flags)
; Vystup: eax = skore v centipwnych z pohladu strany, ktora taha prva
;         (kladne = vymena je pre nu vyhodna)
; Algoritmus: klasicky swap algorithm nad bitboardmi. pieces[12] a occ
; sa inicializuju z globalnych bb_pieces/bb_occ, uvodny tah sa aplikuje
; (vymazanie tahanec/zajata figura; figura na 'to' sa sleduje len cez
; r15 = jej hodnota, nikdy neutoci na vlastny ciel). Utocnici na ciel:
; pesiaci/jazdec/kral z pevnych masiek, strelec/veza/dama cez magics
; s aktualnou occ — odobranim utocnika z occ sa odhali x-ray.
; Vyber: najmenej hodnotna figura, v ramci typu najnizsi index policka
; (bsf) — rovnaky tie-break ako povodny mailbox scan.
; Zaver: fold gain[d-1] = min(gain[d-1], -gain[d]).
; ============================================================
%ifdef SEE_DIFF
see_new:
%else
see:
%endif
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 416            ; gain[32] 128B + pieces[12] 96B + occ + pad

    ; Lokaly:
    ; [rbp-232..rbp-105] = gain[32]
    ; [rbp-336..rbp-249] = pieces[12] (qword, slot = side*6 + typ-1)
    ; [rbp-344] = occ
    ; r12 = to, r13 = strana na tahu vo vymene, r14 = pieces base,
    ; r15d = hodnota figury na 'to', ebx = d (po uvodnom tahu)

    movzx eax, ax           ; sanita: ocisti bity nad 16
    mov ebx, eax            ; cely tah
    mov r12d, eax
    shr r12d, 6
    and r12d, 0x3F          ; to

    ; pieces = bb_pieces (12 qword), occ = bb_occ
    lea r14, [rbp - 336]
    lea rsi, [bb_pieces]
    mov rax, [rsi]
    mov [r14], rax
    mov rax, [rsi + 8]
    mov [r14 + 8], rax
    mov rax, [rsi + 16]
    mov [r14 + 16], rax
    mov rax, [rsi + 24]
    mov [r14 + 24], rax
    mov rax, [rsi + 32]
    mov [r14 + 32], rax
    mov rax, [rsi + 40]
    mov [r14 + 40], rax
    mov rax, [rsi + 48]
    mov [r14 + 48], rax
    mov rax, [rsi + 56]
    mov [r14 + 56], rax
    mov rax, [rsi + 64]
    mov [r14 + 64], rax
    mov rax, [rsi + 72]
    mov [r14 + 72], rax
    mov rax, [rsi + 80]
    mov [r14 + 80], rax
    mov rax, [rsi + 88]
    mov [r14 + 88], rax
    mov rax, [bb_occ]
    mov [rbp - 344], rax

    ; ---- gain[0] = hodnota branej figury ----
    mov eax, ebx
    shr eax, 12
    cmp eax, FLAG_ENPASSANT
    je .cap_ep
    lea rsi, [board]
    movzx ecx, byte [rsi + r12]
    and ecx, PIECE_MASK
    lea rdx, [see_values]
    mov ecx, dword [rdx + rcx*4]
    mov [rbp - 232], ecx
    jmp .cap_done
.cap_ep:
    lea rdx, [see_values]
    mov ecx, dword [rdx + PAWN*4]
    mov [rbp - 232], ecx
.cap_done:

    ; ---- aplikuj uvodny tah na bitboardoch ----
    movzx r8d, byte [side]      ; my (0/1)
    mov r9d, r8d
    xor r9d, 1                  ; enemy
    mov r13d, r9d               ; vymena zacina superom

    ; odstran tahanu figuru z jej bitboardu (from)
    mov ecx, ebx
    and ecx, 0x3F               ; from
    lea rsi, [board]
    movzx edx, byte [rsi + rcx]
    and edx, PIECE_MASK         ; typ tahanej figury (pre promo PAWN)
    mov r10d, edx               ; uschovaj typ
    mov eax, r8d
    imul eax, eax, 6
    lea eax, [rax + rdx - 1]    ; slot = my*6 + typ-1
    btr qword [r14 + rax*8], rcx
    ; occ: from vymaz, to nastav
    btr qword [rbp - 344], rcx
    bts qword [rbp - 344], r12

    ; odstran zajatu figuru (okrem EP; tam pesiac za cielom)
    mov eax, ebx
    shr eax, 12
    cmp eax, FLAG_ENPASSANT
    je .apply_ep
    lea rsi, [board]
    movzx edx, byte [rsi + r12]
    and edx, PIECE_MASK
    test edx, edx
    jz .apply_victim_done
    mov eax, r9d
    imul eax, eax, 6
    lea eax, [rax + rdx - 1]
    btr qword [r14 + rax*8], r12
    jmp .apply_victim_done
.apply_ep:
    ; biely taha: zajaty cierny pesiac na to-8; cierny: to+8
    mov ecx, r12d
    test r8d, r8d
    jnz .ep_black
    sub ecx, 8
    jmp .ep_clear
.ep_black:
    add ecx, 8
.ep_clear:
    mov eax, r9d
    imul eax, eax, 6            ; slot = enemy*6 + PAWN-1
    btr qword [r14 + rax*8], rcx
    btr qword [rbp - 344], rcx
.apply_victim_done:

    ; r15d = hodnota figury na 'to' (promo = promovana figura)
    mov eax, ebx
    shr eax, 12
    cmp eax, FLAG_PROMO_Q
    jb .no_promo
    cmp eax, FLAG_PROMO_N
    ja .no_promo
    lea rdi, [promo_pieces]
    movzx r10d, byte [rdi + rax]    ; promo typ pre flag 1..4
.no_promo:
    lea rdx, [see_values]
    mov r15d, dword [rdx + r10*4]

    ; ---- swap loop ----
    xor ebx, ebx                ; d = 0
.swap_loop:
    ; maska tbit = 1 << to
    mov rax, 1
    mov ecx, r12d
    shl rax, cl

    ; --- pesiaci (slot 0) ---
    test r13d, r13d
    jnz .atk_black_pawns
    ; bieli utocnici: t-7 (t nie FILE_H), t-9 (t nie FILE_A)
    ; file guardy patria na CIEL pred shiftom (inak wrap a7->h5 typ chyb)
    mov rdx, rax
    mov rcx, BB_NOT_FILE_H
    and rdx, rcx
    shr rdx, 7
    mov rsi, rax
    mov rcx, BB_NOT_FILE_A
    and rsi, rcx
    shr rsi, 9
    or rdx, rsi
    jmp .atk_pawns_ready
.atk_black_pawns:
    ; cierni utocnici: t+7 (t nie FILE_A), t+9 (t nie FILE_H)
    mov rdx, rax
    mov rcx, BB_NOT_FILE_A
    and rdx, rcx
    shl rdx, 7
    mov rsi, rax
    mov rcx, BB_NOT_FILE_H
    and rsi, rcx
    shl rsi, 9
    or rdx, rsi
.atk_pawns_ready:
    mov ecx, r13d
    imul ecx, ecx, 6            ; side base slot
    and rdx, [r14 + rcx*8]
    jnz .found_pawn

    ; --- jazdci (slot 1) ---
    lea rax, [bb_knight_attacks]
    mov rsi, r12
    mov rdx, [rax + rsi*8]
    and rdx, [r14 + rcx*8 + 8]
    jnz .found_knight

    ; --- strelci|damy (slot 2|4) cez magics ---
    ; poradie hodnot: BISHOP(330) < ROOK(500) < QUEEN(900) — damy z bishop
    ; smeru si odkladame do [rbp-352], kym neoverime ciste veze.
    mov qword [rbp - 352], 0
    mov r8, [r14 + rcx*8 + 16]
    or r8, [r14 + rcx*8 + 32]
    mov r9, [r14 + rcx*8 + 24]
    or r9, [r14 + rcx*8 + 32]
    test r8, r8
    jz .rook_test
    push r8
    push r9
    mov eax, r12d
    mov rdx, [rbp - 344]
    call bb_attacks_bishop
    pop r9
    pop r8
    test rax, r8
    jz .rook_test
    mov ecx, r13d
    imul ecx, ecx, 6
    mov rdx, rax
    and rdx, [r14 + rcx*8 + 16] ; cisti strelci
    jnz .found_bishop_pure
    mov rdx, rax
    and rdx, [r14 + rcx*8 + 32] ; damy v bishop smere -> kandidati
    mov [rbp - 352], rdx
.rook_test:
    test r9, r9
    jz .queen_test
    push r8
    push r9
    mov eax, r12d
    mov rdx, [rbp - 344]
    call bb_attacks_rook
    pop r9
    pop r8
    test rax, r9
    jz .queen_test
    mov ecx, r13d
    imul ecx, ecx, 6
    mov rdx, rax
    and rdx, [r14 + rcx*8 + 24] ; ciste veze
    jnz .found_rook_pure
    mov rdx, rax
    and rdx, [r14 + rcx*8 + 32]
    or [rbp - 352], rdx         ; damy v rook smere
.queen_test:
    mov rdx, [rbp - 352]
    test rdx, rdx
    jnz .found_queen
    ; --- kral (slot 5) ---
    mov ecx, r13d
    imul ecx, ecx, 6
    lea rax, [bb_king_attacks]
    mov rsi, r12
    mov rdx, [rax + rsi*8]
    and rdx, [r14 + rcx*8 + 40]
    jnz .found_king
    jmp .swap_done

.found_pawn:
    mov r10d, PAWN
    mov r11d, 0                 ; slot v ramci strany
    jmp .have_attacker
.found_knight:
    mov r10d, KNIGHT
    mov r11d, 1
    jmp .have_attacker
.found_bishop_pure:
    mov r10d, BISHOP
    mov r11d, 2
    jmp .have_attacker
.found_rook_pure:
    mov r10d, ROOK
    mov r11d, 3
    jmp .have_attacker
.found_queen:
    mov r10d, QUEEN
    mov r11d, 4
    jmp .have_attacker
.found_king:
    mov r10d, KING
    mov r11d, 5

.have_attacker:
    ; rdx = maska utocnikov daneho typu; vyber najnizsi bit (bsf)
    bsf rsi, rdx                ; sq utocnika
    ; gain[d] = val(na to) - gain[d-1]
    inc ebx
    lea rcx, [rbp - 232]
    mov edx, dword [rcx + rbx*4 - 4]
    mov eax, r15d
    sub eax, edx
    mov dword [rcx + rbx*4], eax
    ; hodnota figury na 'to' = utocnik
    lea rcx, [see_values]
    mov r15d, dword [rcx + r10*4]
    ; odobrat utocnika z pieces + occ (odhali x-ray)
    mov ecx, r13d
    imul ecx, ecx, 6
    add ecx, r11d               ; slot
    btr qword [r14 + rcx*8], rsi
    btr qword [rbp - 344], rsi
    xor r13d, 1
    jmp .swap_loop
.swap_done:

    ; ---- fold: gain[d-1] = min(gain[d-1], -gain[d]) ----
.fold_loop:
    test ebx, ebx
    jz .fold_done
    lea rcx, [rbp - 232]
    mov edx, dword [rcx + rbx*4]
    neg edx
    mov eax, dword [rcx + rbx*4 - 4]
    cmp eax, edx
    cmovg eax, edx
    mov dword [rcx + rbx*4 - 4], eax
    dec ebx
    jmp .fold_loop
.fold_done:
    mov eax, dword [rbp - 232]

    lea rsp, [rbp - 40]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret
