; ============================================================
; Copyright (c) 2026 Marek Suchy <marek.suchy@gmail.com>
; Vsetky prava vyhradene / All rights reserved.
; ============================================================

; ============================================================
; position.asm - bitboard jadro (E10/F1)
;
; Drzi bitboard stav pozicie ako primarnu reprezentaciu pre
; attack query: bb_pieces[color*6 + typ-1], bb_side[2], bb_occ.
; Slider utoky cez magic bitboardy (konstanty v magics.inc,
; runtime tabulka magic_attacks plni pos_magics_init pri starte).
;
; Invariant F1: bb stav je konzistentny s board[64] po kazdej
; zmene boardu - pos_bb_init sa vola v init_board, parse_fen_string,
; apply_move (move.asm) a unmake_move (search.asm). Hot search
; cesty nerobia ziaden re-sync (F2 prejde na inkrementalne bts/btr
; priamo v make/unmake).
; ============================================================

%include "chess.inc"
%include "bitboard_tables.inc"      ; bb_knight_attacks, bb_king_attacks
%include "magics.inc"               ; magics_bishop/rook, MAGICS_* equ

DEFAULT REL

%define BB_FILE_A 0x0101010101010101
%define BB_FILE_H 0x8080808080808080
%define MAGIC_REC_SIZE 32           ; dq mask, magic, shift, offset

section .bss

global bb_pieces, bb_side, bb_occ
bb_pieces:  resq 12                 ; [color_idx*6 + typ-1]
bb_side:    resq 2                  ; 0 = biela occupancy, 1 = cierna
bb_occ:     resq 1                  ; celkova occupancy

global magic_attacks
magic_attacks: resq MAGICS_TOTAL    ; bishop sekcia (5248) + rook (102400)

section .text

global pos_bb_init, pos_magics_init
global pos_bb_move_delta, pos_validate
global bb_attacks_bishop, bb_attacks_rook, bb_attacks_queen
global is_square_attacked_bb
global pos_piece_at_sq_bb
global pos_sync_from_board, pos_sync_move_delta
global pos_sync_move_delta_undo
global pos_magics_validate

extern board
extern side
extern promo_pieces
extern nnue3_epoch

; ============================================================
; pos_bb_init - prelozi board[64] do bitboardov (plny re-sync)
; Zodpoveda povodnemu bb_sync z bb.asm (ten je teraz alias).
; ============================================================
pos_bb_init:
    push rbx
    push r12
    lea rbx, [board]
    lea rdi, [bb_pieces]
    xor eax, eax
    mov rcx, 15                  ; bb_pieces(12) + bb_side(2) + bb_occ(1), contiguous
    rep stosq
    xor r12, r12                 ; sq 0..63
.loop:
    cmp r12, 64
    jae .done
    movzx eax, byte [rbx + r12]
    test eax, eax
    jz .next
    ; color_idx = (piece & 8) >> 3  ->  edx
    mov edx, eax
    and edx, COLOR_MASK
    shr edx, 3
    ; typ - 1 -> ecx
    mov ecx, eax
    and ecx, PIECE_MASK
    dec ecx
    ; slot = color_idx*6 + typ-1  ->  r8d
    mov r8d, edx
    imul r8d, r8d, 6
    add r8d, ecx
    ; bit = 1 << sq  ->  r9
    mov r9, 1
    mov ecx, r12d
    shl r9, cl
    ; bb_pieces[slot] |= bit
    lea rdi, [bb_pieces]
    mov ecx, r8d
    or [rdi + rcx*8], r9
    ; bb_side[color_idx] |= bit
    lea rdi, [bb_side]
    mov ecx, edx
    or [rdi + rcx*8], r9
    ; bb_occ |= bit
    lea rdi, [bb_occ]
    or [rdi], r9
.next:
    inc r12
    jmp .loop
.done:
    pop r12
    pop rbx
    ret

; ============================================================
; pos_sync_from_board - jednotny full sync entrypoint (M1)
; Vstup: board[64] uz obsahuje novu poziciu
; Vystup: bb_pieces/bb_side/bb_occ zosynchronizovane z board
; ============================================================
pos_sync_from_board:
    inc qword [nnue3_epoch]      ; lazy NNUE3 acc: full resync = invalidacia
    jmp pos_bb_init

; ============================================================
; pos_piece_at_sq_bb - vrati figurku na poli zo stavu bb_pieces
; Vstup:  eax = sq (0..63)
; Vystup: al = figurka (0 ak prazdne)
; Pozn.: board[64] nemeneny; helper pre unifikovany print path.
; ============================================================
pos_piece_at_sq_bb:
    mov ecx, eax
    mov rdx, 1
    shl rdx, cl                  ; bit maska pre sq
    xor eax, eax                 ; default: prazdne
    xor r8d, r8d                 ; slot 0..11
.slot_loop:
    cmp r8d, 12
    jae .done
    lea r9, [bb_pieces]
    mov r10, [r9 + r8*8]
    test r10, rdx
    jz .next_slot
    cmp r8d, 6
    jb .white
    mov eax, r8d
    sub eax, 5                   ; 6..11 -> 1..6
    or eax, BLACK                ; cierna figurka
    ret
.white:
    mov eax, r8d
    inc eax                      ; 0..5 -> 1..6
    ret
.next_slot:
    inc r8d
    jmp .slot_loop
.done:
    ret

; ============================================================
; gen_attacks (interne) - ray-casting utoky z policka
; Vstup:  edi = sq, rsi = occupancy, edx = 0 bishop / 1 rook
; Vystup: rax = attack bitboard
; Nici:   rcx, rdx, rsi, rdi, r8-r11
; ============================================================
global gen_attacks
gen_attacks:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12d, edi                ; sq
    mov r13, rsi                 ; occ
    lea r8, [bb_dirs_bishop]
    test edx, edx
    jz .have_dirs
    lea r8, [bb_dirs_rook]
.have_dirs:
    xor eax, eax                 ; vysledok
    xor r9d, r9d                 ; index smeru
.dir_loop:
    cmp r9d, 4
    jae .done
    mov r10, [r8 + r9*8]         ; df | dr<<32
    movsx r14, r10d              ; df
    shr r10, 32
    movsx r15, r10d              ; dr
    ; start = (f + df, r + dr)
    mov ecx, r12d
    and ecx, 7
    add ecx, r14d                ; f
    mov ebx, r12d
    shr ebx, 3
    add ebx, r15d                ; r
.ray:
    cmp ecx, 0
    jl .next_dir
    cmp ecx, 7
    jg .next_dir
    cmp ebx, 0
    jl .next_dir
    cmp ebx, 7
    jg .next_dir
    mov edi, ebx
    shl edi, 3
    add edi, ecx                 ; s = r*8 + f
    bts rax, rdi
    bt  r13, rdi                 ; blocker?
    jc .next_dir
    add ecx, r14d
    add ebx, r15d
    jmp .ray
.next_dir:
    inc r9d
    jmp .dir_loop
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ============================================================
; pos_magics_init - runtime naplnenie magic_attacks
; Pre kazde policko, pre bishop aj rook sekciu: enumeruje vsetky
; podmnoziny relevantnej masky (carry-ripple), vypocita ray-casting
; utoky a ulozi ich na magic_attacks[offset + ((sub * magic) >> shift)].
; Volat raz pri starte (main _start).
; ============================================================
pos_magics_init:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 24                  ; [rsp]=magic, [rsp+8]=shift, [rsp+16]=offset
%ifdef POS_MAGICS_DEBUG
    lea rdi, [dbg_pm_start]
    call write_cstr
%endif
    lea r15, [magics_bishop]
    xor ebp, ebp                 ; 0 = bishop sekcia
%ifdef POS_MAGICS_DEBUG
    lea rdi, [dbg_pm_bishop]
    call write_cstr
%endif
.sect_loop:
    xor r12d, r12d               ; sq
.sq_loop:
    cmp r12d, 64
    jae .sect_done
%ifdef POS_MAGICS_DEBUG
    mov eax, r12d
    and eax, 15
    jnz .no_dbg_sq
    lea rdi, [dbg_pm_sq]
    call write_cstr
    mov rax, r12
    call print_number
    call print_newline
.no_dbg_sq:
%endif
    mov r13, r12
    shl r13, 5                   ; sq * MAGIC_REC_SIZE
    add r13, r15                 ; adresa zaznamu
    mov rbx, [r13]               ; mask
    mov rax, [r13 + 8]
    mov [rsp], rax               ; magic
    mov rax, [r13 + 16]
    mov [rsp + 8], rax           ; shift
    mov rax, [r13 + 24]
    mov [rsp + 16], rax          ; offset
    xor r14, r14                 ; subset = 0
.sub_loop:
%ifdef POS_MAGICS_DEBUG
    test ebp, ebp
    jz .no_dbg_sub
    test r12d, r12d
    jnz .no_dbg_sub
    cmp qword [dbg_pm_cnt], 20
    jae .no_dbg_sub
    inc qword [dbg_pm_cnt]
    lea rdi, [dbg_pm_sub]
    call write_cstr
    mov rax, r14
    call print_number
    call print_newline
.no_dbg_sub:
%endif
    mov rax, r14
    imul rax, [rsp]              ; sub * magic
    mov rcx, [rsp + 8]
    shr rax, cl                  ; idx
    push rax
    mov edi, r12d
    mov rsi, r14
    mov edx, ebp
    call gen_attacks
    pop rcx                      ; idx
    add rcx, [rsp + 16]          ; offset + idx
    lea rdx, [magic_attacks]
    mov [rdx + rcx*8], rax
    ; dalsia podmnozina: (sub - mask) & mask
    mov rax, r14
    sub rax, rbx
    and rax, rbx
    test rax, rax
    jz .sq_next
    mov r14, rax
    jmp .sub_loop
.sq_next:
    inc r12d
    jmp .sq_loop
.sect_done:
%ifdef POS_MAGICS_DEBUG
    lea rdi, [dbg_pm_sect]
    call write_cstr
    mov rax, r12
    call print_number
    call print_newline
%endif
    test ebp, ebp
    jnz .fin
    lea r15, [magics_rook]
    mov ebp, 1
    jmp .sect_loop
.fin:
    add rsp, 24
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ============================================================
; pos_magics_validate - porovna magic_attacks s referenciou
; (gen_attacks) pre vsetky podmnoziny bishop+rook masiek.
; Vystup: rax = pocet mismatchov (0 = OK)
; ============================================================
pos_magics_validate:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 32                  ; [0]=magic [8]=shift [16]=offset [24]=mismatch

    xor eax, eax
    mov [rsp + 24], rax
    lea r15, [magics_bishop]
    xor ebp, ebp                 ; 0 = bishop sekcia

.sect_loop:
    xor r12d, r12d               ; sq
.sq_loop:
    cmp r12d, 64
    jae .sect_done

    mov r13, r12
    shl r13, 5                   ; sq * MAGIC_REC_SIZE
    add r13, r15                 ; adresa zaznamu
    mov rbx, [r13]               ; mask
    mov rax, [r13 + 8]
    mov [rsp], rax               ; magic
    mov rax, [r13 + 16]
    mov [rsp + 8], rax           ; shift
    mov rax, [r13 + 24]
    mov [rsp + 16], rax          ; offset

    xor r14, r14                 ; subset = 0
.sub_loop:
    mov rax, r14
    imul rax, [rsp]              ; subset * magic
    mov rcx, [rsp + 8]
    shr rax, cl                  ; idx

    push rax
    mov edi, r12d
    mov rsi, r14
    mov edx, ebp
    call gen_attacks             ; rax = referencia
    pop rcx                      ; idx
    add rcx, [rsp + 16]          ; offset + idx
    lea rdx, [magic_attacks]
    mov r8, [rdx + rcx*8]        ; tabulkovy vysledok
    cmp r8, rax
    je .next_subset
    inc qword [rsp + 24]

.next_subset:
    ; dalsia podmnozina: (sub - mask) & mask
    mov rax, r14
    sub rax, rbx
    and rax, rbx
    test rax, rax
    jz .sq_next
    mov r14, rax
    jmp .sub_loop

.sq_next:
    inc r12d
    jmp .sq_loop

.sect_done:
    test ebp, ebp
    jnz .fin
    lea r15, [magics_rook]
    mov ebp, 1
    jmp .sect_loop

.fin:
    mov rax, [rsp + 24]
    add rsp, 32
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ============================================================
; bb_attacks_common (interne) - magic hash lookup
; Vstup:  eax = sq, rdx = occupancy, r8 = tabulka zaznamov
; Vystup: rax = attack bitboard
; Nici:   rcx, rdx, r8, r9
; ============================================================
bb_attacks_common:
    mov r9d, eax
    shl r9, 5                    ; sq * MAGIC_REC_SIZE
    and rdx, [r8 + r9]           ; occ & mask
    imul rdx, [r8 + r9 + 8]      ; * magic
    mov rcx, [r8 + r9 + 16]
    shr rdx, cl                  ; >> shift
    mov rax, [r8 + r9 + 24]      ; offset
    add rax, rdx
    lea r8, [magic_attacks]
    mov rax, [r8 + rax*8]
    ret

; ============================================================
; bb_attacks_bishop - utoky strelca cez magics
; Vstup: eax = sq, rdx = occupancy -> rax = attack bitboard
; ============================================================
bb_attacks_bishop:
    lea r8, [magics_bishop]
    jmp bb_attacks_common

; ============================================================
; bb_attacks_rook - utoky veze cez magics
; Vstup: eax = sq, rdx = occupancy -> rax = attack bitboard
; ============================================================
bb_attacks_rook:
    lea r8, [magics_rook]
    jmp bb_attacks_common

; ============================================================
; bb_attacks_queen - utoky damy (or bishop, rook)
; Vstup: eax = sq, rdx = occupancy -> rax = attack bitboard
; ============================================================
bb_attacks_queen:
    ; inline magic bishop+rook (bez call/ret a bez ukladania rbx);
    ; mnozina clobrovanych registru je rovnaka ako predtym okrem rbx
    mov r9d, eax
    shl r9, 5                    ; sq * MAGIC_REC_SIZE (spolocne pre obe tabulky)
    mov r10, rdx                 ; povodne occ pre rook cast
    lea r8, [magics_bishop]
    and rdx, [r8 + r9]
    imul rdx, [r8 + r9 + 8]
    mov rcx, [r8 + r9 + 16]
    shr rdx, cl
    mov rax, [r8 + r9 + 24]
    add rax, rdx
    lea rcx, [magic_attacks]
    mov r11, [rcx + rax*8]       ; bishop utoky

    mov rdx, r10
    lea r8, [magics_rook]
    and rdx, [r8 + r9]
    imul rdx, [r8 + r9 + 8]
    mov rcx, [r8 + r9 + 16]
    shr rdx, cl
    mov rax, [r8 + r9 + 24]
    add rax, rdx
    lea rcx, [magic_attacks]
    mov rax, [rcx + rax*8]       ; rook utoky
    or rax, r11
    ret

; ============================================================
; is_square_attacked_bb - zisti, ci je policko napadnute superom
; Vstup:  eax = policko (0..63), ebx = side (0/1) ktoreho kral tam stoji
; Vystup: eax = 1 ak je policko napadnute superom, inak 0
; Poziadavka: bb stav je aktualny (invariant F1)
; Pesiaci/jazdec/kral identicky s povodnou logikou bb.asm,
; slidery cez inline magic lookup s occupancy z bb_occ.
; ============================================================
is_square_attacked_bb:
    mov r10d, eax                ; sq
    mov r11d, ebx                ; side: 0 = biely, 1 = cierny
    xor r11d, 1                  ; enemy_idx
    imul r11d, r11d, 6           ; enemy base slot
    mov ecx, r10d
    mov rdi, 1
    shl rdi, cl                  ; test bit = 1<<sq
    lea rsi, [bb_pieces]

    ; --- pesiaci: tabulka priamych utocnikov na cielove policko ---
    mov ecx, ebx
    xor ecx, 1                  ; enemy side 0/1 -> table offset 0/64
    shl rcx, 6
    add rcx, r10
    lea rax, [bb_see_pawn_attackers]
    mov rax, [rax + rcx*8]
    and rax, [rsi + r11*8]
    test rax, rax
    jnz .attacked

    ; --- jazdci ---
    lea rax, [bb_knight_attacks]
    mov rcx, r10
    mov rax, [rax + rcx*8]
    lea rcx, [r11 + 1]
    and rax, [rsi + rcx*8]
    jnz .attacked

    ; --- kral ---
    lea rax, [bb_king_attacks]
    mov rcx, r10
    mov rax, [rax + rcx*8]
    lea rcx, [r11 + 5]
    and rax, [rsi + rcx*8]
    jnz .attacked

    ; --- slidery: ciele do rdi (bishop|queen), r11 (rook|queen) ---
    lea rcx, [r11 + 2]
    mov rdi, [rsi + rcx*8]
    lea rcx, [r11 + 4]
    or rdi, [rsi + rcx*8]
    lea rcx, [r11 + 3]
    mov rdx, [rsi + rcx*8]
    lea rcx, [r11 + 4]
    or rdx, [rsi + rcx*8]
    mov r11, rdx
    mov rsi, [bb_occ]            ; rsi (bb_pieces) uz netreba; occ pre obe casti

    test rdi, rdi
    jz .rook_part                ; nema zmysel dotaz bez cielovej figury
    mov r9d, r10d
    shl r9, 5
    lea r8, [magics_bishop]
    mov rdx, rsi
    and rdx, [r8 + r9]
    imul rdx, [r8 + r9 + 8]
    mov rcx, [r8 + r9 + 16]
    shr rdx, cl
    mov rax, [r8 + r9 + 24]
    add rax, rdx
    lea r8, [magic_attacks]
    mov rax, [r8 + rax*8]
    test rax, rdi
    jnz .attacked

.rook_part:
    test r11, r11
    jz .not_attacked
    mov r9d, r10d
    shl r9, 5
    lea r8, [magics_rook]
    mov rdx, rsi
    and rdx, [r8 + r9]
    imul rdx, [r8 + r9 + 8]
    mov rcx, [r8 + r9 + 16]
    shr rdx, cl
    mov rax, [r8 + r9 + 24]
    add rax, rdx
    lea r8, [magic_attacks]
    mov rax, [r8 + rax*8]
    test rax, r11
    jnz .attacked

.not_attacked:
    xor eax, eax
    ret
.attacked:
    mov eax, 1
    ret

section .bss
dbg_pm_cnt: resq 1
section .text

; ============================================================
; pos_bb_move_delta - inkrementalna bitboard delta tahu
; Vstup:  eax = 16-bitovy tah, esi = moved_piece (figurka na from
;         pred tahom), edi = captured_piece (0 ak nie je; pri EP
;         pesiac supera), [side] = strana tahu (pri unmake uz
;         obnovena na mover)
; Vystup: bb_pieces/bb_side/bb_occ xor delta; board[64] NEMENI
; Pouzitie: apply_move (move.asm) a unmake_move (search.asm)
; namiesto plneho pos_bb_init re-syncu. XOR delta je samoinverzna.
; Nici: rax, rcx, rdx, rsi, rdi, r8-r11 (callee-saved zachovane)
; ============================================================
pos_bb_move_delta:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r13d, esi               ; moved_piece
    mov r14d, edi               ; captured_piece
    movzx r15d, byte [side]
    movzx ebp, ax
    and ebp, 0x3F               ; from
    movzx r12d, ax
    shr r12d, 6
    and r12d, 0x3F              ; to
    shr eax, 12
    mov r8d, eax                ; flags
    mov ecx, ebp
    mov rbx, 1
    shl rbx, cl                 ; fbit = 1<<from
    mov ecx, r12d
    mov eax, 1
    shl rax, cl                 ; tbit = 1<<to (rax; 64-bit shl, cl 0..63)

    cmp r8d, FLAG_ENPASSANT
    je .ep
    cmp r8d, FLAG_CASTLE
    je .castle
    cmp r8d, FLAG_PROMO_Q
    jb .normal
    cmp r8d, FLAG_PROMO_N
    jbe .promo

; ---------- normalny tah (aj s capture) ----------
.normal:
    mov ecx, r13d
    and ecx, PIECE_MASK
    dec ecx
    mov edx, r15d
    imul edx, edx, 6
    add ecx, edx
    lea rdi, [bb_pieces]
    xor [rdi + rcx*8], rbx      ; vlastny slot: -fbit
    xor [rdi + rcx*8], rax      ;                +tbit
    jmp .common

; ---------- promocia ----------
.promo:
    lea rdi, [bb_pieces]
    mov edx, r15d
    imul edx, edx, 6
    xor [rdi + rdx*8], rbx      ; pesiac odchadza z from
    lea rdi, [promo_pieces]
    movzx ecx, byte [rdi + r8]  ; promo typ
    dec ecx
    mov edx, r15d
    imul edx, edx, 6
    add ecx, edx
    lea rdi, [bb_pieces]
    xor [rdi + rcx*8], rax      ; promo figurka na to
    jmp .common

; ---------- spolocny tail: bb_side + bb_occ + capture ----------
.common:
    movzx edx, byte [side]
    lea rdi, [bb_side]
    xor [rdi + rdx*8], rbx
    xor [rdi + rdx*8], rax
    lea rdi, [bb_occ]
    xor [rdi], rbx              ; from sa vzdy uvofnuje/zaseda
    test r14b, r14b
    jnz .cap
    xor [rdi], rax              ; bez capture: to sa meni
    jmp .done
.cap:
    ; to zostava obsadene (zmena vlastnika) - occ bez zmeny
    mov ecx, r14d
    and ecx, PIECE_MASK
    dec ecx
    mov edx, r15d
    xor edx, 1
    imul edx, edx, 6
    add ecx, edx
    lea rdi, [bb_pieces]
    xor [rdi + rcx*8], rax      ; zajata figurka prec z to
    movzx edx, byte [side]
    xor edx, 1
    lea rdi, [bb_side]
    xor [rdi + rdx*8], rax
    jmp .done

; ---------- en passant ----------
; brany pesiac stoji na to-8 (biely) / to+8 (cierny)
.ep:
    mov ecx, r12d
    cmp byte [side], 0
    jne .ep_blk
    sub ecx, 8
    jmp .ep_bit
.ep_blk:
    add ecx, 8
.ep_bit:
    mov edx, 1
    shl rdx, cl                 ; epbit (64-bit shl, cl 0..63)
    lea rdi, [bb_pieces]
    mov esi, r15d
    imul esi, esi, 6
    mov rcx, rbx
    xor rcx, rax                ; fbit^tbit
    xor [rdi + rsi*8], rcx      ; vlastny pesiak: from->to
    mov esi, r15d
    xor esi, 1
    imul esi, esi, 6
    xor [rdi + rsi*8], rdx      ; superov pesiak prec
    movzx esi, byte [side]
    lea rdi, [bb_side]
    xor [rdi + rsi*8], rcx
    movzx esi, byte [side]
    xor esi, 1
    xor [rdi + rsi*8], rdx
    xor rcx, rdx
    lea rdi, [bb_occ]
    xor [rdi], rcx
    jmp .done

; ---------- rosada ----------
; kral fbit->tbit; veza podla ciela: WK 7->5, WQ 0->3, BK 63->61, BQ 56->59
.castle:
    mov rsi, rbx
    xor rsi, rax                ; kralovska delta fbit^tbit
    lea rdi, [bb_pieces]
    mov edx, r15d
    imul edx, edx, 6
    xor [rdi + rdx*8 + 40], rsi ; kral slot (base+5)
    cmp r12d, 6
    je .c_wk
    cmp r12d, 2
    je .c_wq
    cmp r12d, 62
    je .c_bk
    mov ecx, 56                 ; BQ: veza 56->59
    mov edx, 59
    jmp .c_rook
.c_wk:
    mov ecx, 7
    mov edx, 5
    jmp .c_rook
.c_wq:
    mov ecx, 0
    mov edx, 3
    jmp .c_rook
.c_bk:
    mov ecx, 63
    mov edx, 61
.c_rook:
    mov rax, 1
    shl rax, cl                 ; rfbit
    mov ecx, edx
    mov rdx, 1
    shl rdx, cl                 ; rtbit
    xor rax, rdx                ; delta veze
    lea rdi, [bb_pieces]
    mov ecx, r15d
    imul ecx, ecx, 6
    xor [rdi + rcx*8 + 24], rax ; veza slot (base+3)
    xor rsi, rax                ; celkova delta kral+veza
    movzx edx, byte [side]
    lea rdi, [bb_side]
    xor [rdi + rdx*8], rsi
    lea rdi, [bb_occ]
    xor [rdi], rsi
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ============================================================
; pos_sync_move_delta - jednotny delta sync entrypoint (M1)
; Vstup/Vystup rovnaky ako pos_bb_move_delta
; ============================================================
pos_sync_move_delta:
    jmp pos_bb_move_delta

; ============================================================
; pos_sync_move_delta_undo - delta sync priamo z undo entry
; Vstup: rdi = ptr na undo zaznam, layout:
;        +0 from, +1 to, +2 flags, +3 moved_piece, +4 captured_piece
; ============================================================
pos_sync_move_delta_undo:
    movzx eax, byte [rdi + 0]   ; from
    movzx edx, byte [rdi + 1]   ; to
    shl edx, 6
    or eax, edx
    movzx edx, byte [rdi + 2]   ; flags
    shl edx, 12
    or eax, edx
    movzx esi, byte [rdi + 3]   ; moved_piece
    movzx edi, byte [rdi + 4]   ; captured_piece
    jmp pos_sync_move_delta

; ============================================================
; pos_validate - bbtest harness (F3): porovna priamy bb stav
; s mailbox-derived (pos_bb_init). Priamy stav sa ulozi, prepocta
; sa z board[64] a porovna sa; potom sa priamy stav obnovi.
; Vystup: rax = pocet mismatchov (0 = OK)
; ============================================================
pos_validate:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 128
    lea rsi, [bb_pieces]
    mov rdi, rsp
    mov ecx, 15                 ; bb_pieces(12) + bb_side(2) + bb_occ(1)
    rep movsq
    call pos_bb_init
    xor eax, eax
    xor ecx, ecx
.cmp_loop:
    cmp ecx, 15
    jae .fin
    mov rdx, [rsp + rcx*8]
    lea rdi, [bb_pieces]
    cmp rdx, [rdi + rcx*8]
    je .ok
    inc rax
.ok:
    inc ecx
    jmp .cmp_loop
.fin:
    lea rdi, [bb_pieces]
    mov rsi, rsp
    mov ecx, 15
    rep movsq
    add rsp, 128
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

section .rodata
%ifdef POS_MAGICS_DEBUG
extern write_cstr, print_number, print_newline
dbg_pm_start: db "PM: start", 10, 0
dbg_pm_bishop: db "PM: bishop sect", 10, 0
dbg_pm_sect: db "PM: sect done sq=", 0
dbg_pm_sq: db "PM: sq=", 0
dbg_pm_sub: db "PM:  sub=", 0
%endif
; smerove vektory pre gen_attacks: 1 qword = df | dr<<32 (index r9*8)
bb_dirs_bishop:
    dq 0x0000000100000001        ; (+1, +1)
    dq 0xFFFFFFFF00000001        ; (+1, -1)
    dq 0x00000001FFFFFFFF        ; (-1, +1)
    dq 0xFFFFFFFFFFFFFFFF        ; (-1, -1)
bb_dirs_rook:
    dq 0x0000000000000001        ; (+1,  0)
    dq 0x00000000FFFFFFFF        ; (-1,  0)
    dq 0x0000000100000000        ; ( 0, +1)
    dq 0xFFFFFFFF00000000        ; ( 0, -1)
section .text

