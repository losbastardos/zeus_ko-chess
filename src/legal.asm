; ============================================================
; Copyright (c) 2026 Marek Suchy <marek.suchy@gmail.com>
; Vsetky prava vyhradene / All rights reserved.
; ============================================================

; ============================================================
; legal.asm - legal move filter a detekcia sachu
; ============================================================

%include "chess.inc"

DEFAULT REL

section .text

global find_king, is_square_attacked, is_in_check, filter_legal_moves

extern board, side, move_list, move_count, promo_pieces
extern bb_pieces, bb_side, bb_occ
extern is_square_attacked_bb
extern bb_attacks_rook, bb_attacks_bishop
extern bb_knight_attacks, bb_king_attacks, bb_see_pawn_attackers
extern position_hash

section .bss
last_check_hash:   resq 1
last_check_mask:   resq 1
last_check_side:   resb 1
last_check_val:    resb 1
last_check_double: resb 1

section .text

; ============================================================
; find_king - najde policko krala danej strany
; Vstup:  rax = side (0 = biely, 1 = cierny)
; Vystup: rax = index policka 0..63, alebo -1
; M2a: bitboard cesta cez bb_pieces[side*6 + KING-1]
; ============================================================
find_king:
    push rbx
    mov ebx, eax
    imul ebx, 6
    lea rdx, [bb_pieces]
    mov rax, [rdx + rbx*8 + 5*8]    ; king slot pre stranu
    test rax, rax
    jz .not_found
    bsf rax, rax
    jmp .done

.not_found:
    mov rax, -1
.done:
    pop rbx
    ret

; ============================================================
; is_square_attacked - zisti, ci je policko napadnute superom
; Vstup:  rax = policko (0..63), rbx = side (0 = biely, 1 = cierny)
; Vystup: rax = 1 ak je napadnute, inak 0
; E10/F1: mailbox verzia nahradena wrapperom cez bitboard query
; (is_square_attacked_bb z position.asm). Podpis je identicky;
; invariant F1 zarucuje aktualny bb stav (ziaden sync tu netreba).
; ============================================================
is_square_attacked:
    jmp is_square_attacked_bb

; ============================================================
; is_in_check - zisti, ci je kral danej strany v sachu
; Vstup:  rax = side
; Vystup: rax = 1 ak je v sachu, inak 0
; Bitboard cesta: bsf krala + is_square_attacked_bb (bb stav je
; konzistentny vdaka invariantu F3, ziaden re-sync netreba)
; ============================================================
is_in_check:
    push rbx
    push r12
    push r13
    push r14
    push r15
    movzx ebx, al
    mov rdx, [position_hash]
    cmp rdx, [last_check_hash]
    jne .ic_compute
    cmp bl, [last_check_side]
    jne .ic_compute
    movzx eax, byte [last_check_val]
    jmp .ic_ret
.ic_compute:
    mov eax, ebx
    imul eax, 6
    lea rdx, [bb_pieces]
    mov rax, [rdx + rax*8 + 5*8]
    test rax, rax
    jz .not_in_check
    bsf r15, rax                ; king_sq
    mov eax, ebx
    xor eax, 1
    imul r11d, eax, 6           ; enemy base slot
    xor r12d, r12d              ; checkers (figury, ktore sachuju)
    ; --- pesiaci, jazdci, kral ---
    mov ecx, ebx
    xor ecx, 1
    shl rcx, 6
    add rcx, r15
    lea rax, [bb_see_pawn_attackers]
    mov rax, [rax + rcx*8]
    lea rdx, [bb_pieces]
    and rax, [rdx + r11*8]
    lea rcx, [bb_knight_attacks]
    mov rcx, [rcx + r15*8]
    and rcx, [rdx + r11*8 + 8]
    or r12, rax
    or r12, rcx
    lea rax, [bb_king_attacks]
    mov rax, [rax + r15*8]
    and rax, [rdx + r11*8 + 40]
    or r12, rax
    mov r13, r12                ; check_mask pre leaperov = policko checkera
    ; --- diagonalni slideri (B/Q) ---
    mov rdi, [rdx + r11*8 + 16]
    or rdi, [rdx + r11*8 + 32]
    test rdi, rdi
    jz .ic_rook
    mov eax, r15d
    mov rdx, [bb_occ]
    call bb_attacks_bishop
    mov r14, rax                ; diagonala od krala na prazdnej/aktualnej occ
    and rax, rdi
    mov r10, rax                ; iteracna maska B/Q checkerov
    or r12, r10                 ; zapocitaj sliderov do checkers
.ic_b_loop:
    test r10, r10
    jz .ic_rook
    bsf rax, r10
    btr r10, rax
    mov r11, rax                ; S = checker sq (r8/r9 clobruje bb_attacks_common)
    mov eax, r11d
    mov rdx, [bb_occ]
    call bb_attacks_bishop
    and rax, r14                ; medzilehle policka medzi kralom a S
    mov ecx, r11d
    bts rax, rcx
    or r13, rax
    ; obnov enemy base pre dalsi bit (r11 je teraz S)
    mov eax, ebx
    xor eax, 1
    imul r11d, eax, 6
    jmp .ic_b_loop
.ic_rook:
    movzx ecx, byte [side]
    xor ecx, 1
    imul ecx, ecx, 6
    lea rdx, [bb_pieces]
    mov rdi, [rdx + rcx*8 + 24] ; enemy R
    or rdi, [rdx + rcx*8 + 32]  ; enemy Q
    test rdi, rdi
    jz .ic_finish
    mov eax, r15d
    mov rdx, [bb_occ]
    call bb_attacks_rook
    mov r14, rax
    and rax, rdi
    mov r10, rax
    or r12, r10                 ; zapocitaj sliderov do checkers
.ic_r_loop:
    test r10, r10
    jz .ic_finish
    bsf rax, r10
    btr r10, rax
    mov r11, rax
    mov eax, r11d
    mov rdx, [bb_occ]
    call bb_attacks_rook
    and rax, r14
    mov ecx, r11d
    bts rax, rcx
    or r13, rax
    jmp .ic_r_loop
.ic_finish:
    test r12, r12
    setnz al
    movzx eax, al
    lea rdx, [r12 - 1]
    test r12, rdx
    setnz dl                    ; dvojity sach?
    mov [last_check_double], dl
    test dl, dl
    jz .ic_store
    xor r13d, r13d              ; pri dvojitom sachu nie je blokovacie policko
    jmp .ic_store
.not_in_check:
    xor eax, eax
    xor r13d, r13d
    mov byte [last_check_double], 0
.ic_store:
    mov rdx, [position_hash]
    mov [last_check_hash], rdx
    mov [last_check_mask], r13
    mov [last_check_side], bl
    mov [last_check_val], al
.ic_ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ============================================================
; filter_legal_moves - odstrani z move_list tahy, po ktorych
;                      by vlastny kral zostal v sachu
;
; F3 pure-bit cesta: per tah sa aplikuje iba bitboard delta
; (btr from / bts to + capture/EP/castle delty), zavola sa
; is_square_attacked_bb(king_sq, own) a delta sa revertuje XORom.
; board[64] sa vobec nedotyka (hot cesta bez mailbox make/unmake).
;
; filter_apply_move:  vstup r12 = tah
;                     vystup rbx = from, r13 = to, r14 = flags,
;                            r15 = captured byte (0 ak nie je)
; filter_unmake_move: vstup rbx/r13/r14/r15 z apply (xor je
;                     samoinverzny, side = mover)
; ============================================================
filter_legal_moves:
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push r12
    push r13
    push r14
    push r15
    push rbp                ; rbp pouzivame ako cache move_count

    sub rsp, 24             ; [rsp] = from, [rsp+8] = pin maska (+8B pad, 16B align)

    ; v sachu pin maska aj tak neplati — najprv sach (casto z cache), az potom piny
    movzx eax, byte [side]
    call is_in_check
    test eax, eax
    jnz .in_check_all
    call compute_pin_mask
    mov [rsp + 8], rax
    jmp .pins_ready
.in_check_all:
    ; v sachu: ne-kralovske tahy musia zasahnut check_mask (checker + blok),
    ; inak ich netreba draho aplikovat. Double-check ma check_mask = 0.
    mov rax, [last_check_mask]
    mov [rsp + 16], rax
    movzx ebp, word [move_count]
    xor rcx, rcx
.check_loop:
    cmp rcx, rbp
    jge .done
    lea rsi, [move_list]
    movzx r12, word [rsi + rcx*2]
    mov rax, r12
    shr rax, 12
    cmp eax, FLAG_CASTLE
    je .remove_noapply          ; rosada zo sachu je vzdy nelegalna (aj ked je to tah krala)
    mov rax, r12
    and eax, 0x3F
    lea rdx, [board]
    movzx edx, byte [rdx + rax]
    and edx, PIECE_MASK
    cmp edx, KING
    je .check_full
    mov rax, r12
    shr rax, 12
    cmp eax, FLAG_ENPASSANT
    jne .check_mask_test
    cmp byte [last_check_double], 0
    je .check_full              ; single check: EP moze zobrat checker mimo to
    jmp .remove_noapply         ; double check: EP nemoze vyriesit
.check_mask_test:
    mov rax, r12
    shr rax, 6
    and eax, 0x3F               ; to
    bt qword [rsp + 16], rax
    jc .check_full
.remove_noapply:
    lea rsi, [move_list]
    dec ebp
    mov [move_count], bp
    cmp rcx, rbp
    je .remove_noapply_done
    movzx r8, word [rsi + rbp*2]
    mov [rsi + rcx*2], r8w
.remove_noapply_done:
    jmp .check_loop
.check_full:
    call filter_apply_move
    mov [rsp], rbx
    movzx eax, byte [side]
    imul eax, 6
    lea rdx, [bb_pieces]
    mov rax, [rdx + rax*8 + 5*8]
    test rax, rax
    jz .check_remove
    bsf rax, rax
    movzx rbx, byte [side]
    push rcx
    call is_square_attacked_bb
    pop rcx
    test rax, rax
    jnz .check_remove
    inc rcx
    mov rbx, [rsp]
    call filter_unmake_move
    jmp .check_loop
.check_remove:
    lea rsi, [move_list]
    dec ebp
    mov [move_count], bp
    cmp rcx, rbp
    je .check_remove_done
    movzx r8, word [rsi + rbp*2]
    mov [rsi + rcx*2], r8w
.check_remove_done:
    mov rbx, [rsp]
    call filter_unmake_move
    jmp .check_loop
.pins_ready:
    ; rbp = cachovany move_count (callees filter_apply_move /
    ; is_square_attacked_bb ho zachovavaju cez push/pop pary) —
    ; nemusime ho nacitavat z pamate kazdu iteraciu slucky
    movzx ebp, word [move_count]
    xor rcx, rcx            ; index i
.loop:
    cmp rcx, rbp
    jge .done

    lea rsi, [move_list]
    movzx r12, word [rsi + rcx*2]

    mov rax, r12
    shr rax, 12
    cmp eax, FLAG_ENPASSANT
    jae .full_check
    mov rax, r12
    and eax, 0x3F
    lea rdx, [board]
    movzx edx, byte [rdx + rax]
    and edx, PIECE_MASK
    cmp edx, KING
    je .full_check
    bt qword [rsp + 8], rax
    jc .full_check
    inc rcx
    jmp .loop
.full_check:
    call filter_apply_move
    mov [rsp], rbx          ; uloz from

    ; --- kontrola: vlastny kral v sachu? ---
    ; kralove policko priamo z bitboardov (aktualne po apply)
    movzx eax, byte [side]
    imul eax, 6
    lea rdx, [bb_pieces]
    mov rax, [rdx + rax*8 + 5*8]
    test rax, rax
    jz .remove              ; kral chyba (nemalo by nastat) -> drop
    bsf rax, rax            ; king_sq
    movzx rbx, byte [side]
    push rcx                ; is_square_attacked_bb je interne rcx (caller-saved!)
    call is_square_attacked_bb   ; zachova r12-r15, rbx
    pop rcx
    test rax, rax
    jnz .remove

    ; specialna kontrola rosady: kral nesmie prechadzat cez sach
    cmp r14, FLAG_CASTLE
    jne .legal

    mov rbx, [rsp]          ; from
    mov rax, r13
    sub rax, rbx
    sar rax, 1              ; smer = +/-1
    push rax                ; [rsp+8] = smer po push rcx
    push rcx
    movzx rbx, byte [side]
    mov rax, [rsp+16]       ; from
    push rcx
    call is_square_attacked_bb
    pop rcx
    test rax, rax
    jnz .castle_bad
    mov rax, [rsp+16]
    add rax, [rsp+8]        ; from + smer
    movzx rbx, byte [side]
    push rcx
    call is_square_attacked_bb
    pop rcx
    test rax, rax
    jnz .castle_bad
    mov rax, [rsp+16]
    mov r8, [rsp+8]         ; smer do r8 (rcx = loop index musi ostat)
    lea rax, [rax + r8*2]   ; from + 2*smer (= to)
    movzx rbx, byte [side]
    push rcx
    call is_square_attacked_bb
    pop rcx
    test rax, rax
    jnz .castle_bad
    pop rcx
    pop rax
    jmp .legal

.castle_bad:
    pop rcx
    pop rax
    jmp .remove

.legal:
    inc rcx
    mov rbx, [rsp]          ; obnov from (king check ho prepisal na side)
    call filter_unmake_move
    jmp .loop

.remove:
    ; nelegalny: odstran zo zoznamu (move_list je nezavisly od board)
    lea rsi, [move_list]
    dec ebp                 ; zniz aj cache (pocet platnych tahov)
    mov [move_count], bp
    cmp rcx, rbp
    je .remove_done         ; ak posledny, iba zniz pocet
    movzx r8, word [rsi + rbp*2]
    mov [rsi + rcx*2], r8w
.remove_done:
    mov rbx, [rsp]          ; obnov from (king check ho prepisal na side)
    call filter_unmake_move
    jmp .loop               ; neinkrementuj, skontroluj swapped move

.done:
    add rsp, 24

    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret

; ============================================================
; compute_pin_mask - maska vlastnych figuriek pinovanych na krala
; Sken 8 lucov z krala; prva vlastna figura je kandidat, dalsia
; nepriatelska musi byt slider prislusneho smeru alebo dama.
; Vystup: rax = bit maska from policok; board/bitboardy sa nemenia.
; ============================================================
compute_pin_mask:
    push rbx
    push r12
    push r13
    push r14
    push r15

    xor r12d, r12d
    movzx eax, byte [side]
    imul eax, 6
    lea rdx, [bb_pieces]
    mov rax, [rdx + rax*8 + 5*8]
    test rax, rax
    jnz .cpm_have_king
    mov r12, -1
    jmp .cpm_done
.cpm_have_king:
    bsf r14, rax
    ; fast-path: ak na prazdnej doske nie je na ziadnom luci krala nepriatelsky
    ; slider prislusneho smeru, ziadny pin neexistuje (2 magic dotazy vs 8 lucov)
    mov eax, r14d
    xor edx, edx
    call bb_attacks_rook
    mov r10, rax                ; rook luci (r8/r9 clobruje bb_attacks_common)
    mov eax, r14d
    xor edx, edx
    call bb_attacks_bishop
    mov r11, rax                ; bishop luci
    movzx ecx, byte [side]
    xor ecx, 1
    imul ecx, ecx, 6
    lea rdx, [bb_pieces]
    mov rax, [rdx + rcx*8 + 3*8] ; enemy R
    or rax, [rdx + rcx*8 + 4*8]  ; enemy Q
    test rax, r10
    jnz .cpm_walk
    mov rax, [rdx + rcx*8 + 2*8] ; enemy B
    or rax, [rdx + rcx*8 + 4*8]  ; enemy Q
    test rax, r11
    jz .cpm_done
.cpm_walk:
    lea rbx, [board]
    lea rdi, [pin_df]
    lea rsi, [pin_dr]
    xor r15d, r15d
.cpm_dir:
    mov r8, r14
    and r8d, 7
    mov r9, r14
    shr r9, 3
    mov r10, r14
    xor r13d, r13d
.cpm_ray:
    movsx rax, byte [rdi + r15]
    add r8, rax
    cmp r8, 0
    jl .cpm_next_dir
    cmp r8, 8
    jge .cpm_next_dir
    movsx rax, byte [rsi + r15]
    add r9, rax
    cmp r9, 0
    jl .cpm_next_dir
    cmp r9, 8
    jge .cpm_next_dir
    movsxd rcx, dword [pin_steps + r15*4]
    add r10, rcx
    movzx r11d, byte [rbx + r10]
    test r11d, r11d
    jz .cpm_ray
    mov edx, r11d
    and edx, 8
    movzx eax, byte [side]
    shl eax, 3
    cmp edx, eax
    jne .cpm_enemy
    test r13, r13
    jnz .cpm_next_dir
    mov r13, 1
    mov ecx, r10d
    shl r13, cl
    jmp .cpm_ray
.cpm_enemy:
    test r13, r13
    jz .cpm_next_dir
    and r11d, PIECE_MASK
    cmp r11d, QUEEN
    je .cpm_pin
    cmp r15d, 4
    jae .cpm_diag
    cmp r11d, ROOK
    jne .cpm_next_dir
    jmp .cpm_pin
.cpm_diag:
    cmp r11d, BISHOP
    jne .cpm_next_dir
.cpm_pin:
    or r12, r13
.cpm_next_dir:
    inc r15d
    cmp r15d, 8
    jl .cpm_dir
.cpm_done:
    mov rax, r12
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ============================================================
; ============================================================
; filter_apply_move - pure-bit aplikacia tahu r12 na bb stav
; (board[64] sa NEDOTYKA; typ hybanej figury sa zisti z bitov)
; Vystup: rbx = from, r13 = to, r14 = flags, r15d = captured byte,
;         r15[63:32] = slot hybanej figury pre rychly undo
; Nici: rax, rcx, rdx, rsi, rdi, r8-r11
; ============================================================
filter_apply_move:
    push rcx                ; zachovaj index filter slucky
    movzx rbx, r12w
    and rbx, 0x3F           ; from
    movzx r13, r12w
    shr r13, 6
    and r13, 0x3F           ; to
    movzx r14, r12w
    shr r14, 12             ; flags

    movzx r10d, byte [side]
    mov r11d, r10d
    xor r11d, 1
    imul r10d, r10d, 6      ; vlastny base slot
    imul r11d, r11d, 6      ; superov base slot

    mov r8, 1
    mov ecx, ebx
    shl r8, cl              ; fbit
    mov r9, 1
    mov ecx, r13d
    shl r9, cl              ; tbit

    cmp r14, FLAG_ENPASSANT
    je .ep
    cmp r14, FLAG_CASTLE
    je .castle
    cmp r14, FLAG_PROMO_Q
    jb .normal
    cmp r14, FLAG_PROMO_N
    jbe .promo

; ---------- normalny tah ----------
.normal:
    ; board[64] sa pocas filtra nemeni — typ figury je O(1) lookup
    lea rdi, [board]
    movzx ecx, byte [rdi + rbx]
    and ecx, PIECE_MASK
    dec ecx
    mov r15, rcx
    shl r15, 32
    lea rdi, [bb_pieces]
    mov edx, r10d
    add edx, ecx
    xor [rdi + rdx*8], r8
    xor [rdi + rdx*8], r9
    jmp .common

; ---------- promocia ----------
.promo:
    mov r15d, 0
    lea rdi, [bb_pieces]
    xor [rdi + r10*8], r8           ; pesiac odchadza z from
    lea rdi, [promo_pieces]
    movzx ecx, byte [rdi + r14]     ; promo typ
    dec ecx
    add ecx, r10d
    lea rdi, [bb_pieces]
    xor [rdi + rcx*8], r9           ; promo figurka na to
    jmp .common

; ---------- spolocny tail: bb_side + bb_occ + capture ----------
.common:
    movzx edx, byte [side]
    lea rdi, [bb_side]
    xor [rdi + rdx*8], r8
    xor [rdi + rdx*8], r9
    lea rdi, [bb_occ]
    xor [rdi], r8                   ; from sa uvofnuje
    movzx edx, byte [side]
    xor edx, 1
    lea rdi, [bb_side]
    test [rdi + rdx*8], r9          ; je na to superova figura?
    jnz .cap
    xor r15b, r15b
    lea rdi, [bb_occ]
    xor [rdi], r9                   ; bez capture: to sa obsadzuje
    jmp .fin
.cap:
    ; typ obete z board[to] (O(1) namiesto skenu slotov)
    lea rdi, [board]
    movzx ecx, byte [rdi + r13]
    and ecx, PIECE_MASK
    dec ecx
    mov r15b, cl
    inc r15b                        ; captured = typ | enemy<<3
    movzx edx, byte [side]
    xor edx, 1
    shl edx, 3
    or r15b, dl
    lea rdi, [bb_pieces]
    mov edx, r11d
    add edx, ecx
    xor [rdi + rdx*8], r9
    movzx edx, byte [side]
    xor edx, 1
    lea rdi, [bb_side]
    xor [rdi + rdx*8], r9
    jmp .fin

; ---------- en passant ----------
.ep:
    mov r15d, 0
    ; brany pesiac: biely to-8, cierny to+8
    mov rdx, r13
    cmp byte [side], 0
    jne .ep_black
    sub rdx, 8
    jmp .ep_sq
.ep_black:
    add rdx, 8
.ep_sq:
    mov ecx, edx
    mov rax, 1
    shl rax, cl                     ; epbit
    lea rdi, [bb_pieces]
    mov rsi, r8
    xor rsi, r9
    xor [rdi + r10*8], rsi          ; vlastny pesiak: from->to
    xor [rdi + r11*8], rax          ; superov pesiak prec
    movzx edx, byte [side]
    lea rdi, [bb_side]
    xor [rdi + rdx*8], rsi
    movzx edx, byte [side]
    xor edx, 1
    xor [rdi + rdx*8], rax
    xor rsi, rax
    lea rdi, [bb_occ]
    xor [rdi], rsi
    mov r15b, PAWN
    movzx edx, byte [side]
    xor edx, 1
    shl edx, 3
    or r15b, dl
    jmp .fin

; ---------- rosada ----------
.castle:
    mov r15, KING - 1
    shl r15, 32
    mov rsi, r8
    xor rsi, r9                     ; kralovska delta
    lea rdi, [bb_pieces]
    xor [rdi + r10*8 + 40], rsi     ; kral slot
    ; veza: WK 7->5, WQ 0->3, BK 63->61, BQ 56->59
    cmp r13, 6
    je .c_wk
    cmp r13, 2
    je .c_wq
    cmp r13, 62
    je .c_bk
    mov ecx, 56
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
    shl rax, cl                     ; rfbit
    mov ecx, edx
    mov rdx, 1
    shl rdx, cl                     ; rtbit
    xor rax, rdx                    ; delta veze
    lea rdi, [bb_pieces]
    xor [rdi + r10*8 + 24], rax
    xor rsi, rax                    ; celkova delta
    movzx edx, byte [side]
    lea rdi, [bb_side]
    xor [rdi + rdx*8], rsi
    lea rdi, [bb_occ]
    xor [rdi], rsi
    xor r15b, r15b                  ; captured = EMPTY

.fin:
    pop rcx
    ret

; ============================================================
; filter_unmake_move - inverzna delta (xor je samoinverzny)
; Vstup: rbx = from, r13 = to, r14 = flags, r15d = captured byte,
;        r15[63:32] = slot hybanej figury (side = mover, neprepinane)
; ============================================================
filter_unmake_move:
    push rcx                ; zachovaj index filter slucky
    movzx r10d, byte [side]
    mov r11d, r10d
    xor r11d, 1
    imul r10d, r10d, 6
    imul r11d, r11d, 6

    mov r8, 1
    mov ecx, ebx
    shl r8, cl                      ; fbit
    mov r9, 1
    mov ecx, r13d
    shl r9, cl                      ; tbit

    cmp r14, FLAG_ENPASSANT
    je .u_ep
    cmp r14, FLAG_CASTLE
    je .u_castle
    cmp r14, FLAG_PROMO_Q
    jb .u_normal
    cmp r14, FLAG_PROMO_N
    jbe .u_promo

; ---------- normalny tah ----------
; po apply je moved figura na 'to': hladaj vlastny slot s tbit
.u_normal:
    mov rcx, r15
    shr rcx, 32
    lea rdi, [bb_pieces]
    mov edx, r10d
    add edx, ecx
    xor [rdi + rdx*8], r9
    xor [rdi + rdx*8], r8
    jmp .u_common

; ---------- promocia ----------
.u_promo:
    lea rdi, [bb_pieces]
    lea rax, [promo_pieces]
    movzx ecx, byte [rax + r14]     ; promo typ
    dec ecx
    add ecx, r10d
    xor [rdi + rcx*8], r9           ; promo figurka prec z to
    xor [rdi + r10*8], r8           ; pesiak spat na from
    jmp .u_common

; ---------- spolocny tail ----------
.u_common:
    movzx edx, byte [side]
    lea rdi, [bb_side]
    xor [rdi + rdx*8], r9
    xor [rdi + rdx*8], r8
    lea rdi, [bb_occ]
    xor [rdi], r8                   ; from sa opat obsadzuje
    test r15b, r15b
    jnz .u_cap
    xor [rdi], r9                   ; bez capture: to sa uvofnovalo
    jmp .u_fin
.u_cap:
    ; zajata figurka spat na to
    mov ecx, r15d
    and ecx, PIECE_MASK
    dec ecx
    add ecx, r11d
    lea rdi, [bb_pieces]
    xor [rdi + rcx*8], r9
    movzx edx, byte [side]
    xor edx, 1
    lea rdi, [bb_side]
    xor [rdi + rdx*8], r9
    jmp .u_fin

; ---------- en passant ----------
.u_ep:
    mov rdx, r13
    cmp byte [side], 0
    jne .u_ep_black
    sub rdx, 8
    jmp .u_ep_sq
.u_ep_black:
    add rdx, 8
.u_ep_sq:
    mov ecx, edx
    mov rax, 1
    shl rax, cl                     ; epbit
    lea rdi, [bb_pieces]
    mov rsi, r8
    xor rsi, r9
    xor [rdi + r10*8], rsi          ; vlastny pesiak spat
    xor [rdi + r11*8], rax          ; superov pesiak spat
    movzx edx, byte [side]
    lea rdi, [bb_side]
    xor [rdi + rdx*8], rsi
    movzx edx, byte [side]
    xor edx, 1
    xor [rdi + rdx*8], rax
    xor rsi, rax
    lea rdi, [bb_occ]
    xor [rdi], rsi
    jmp .u_fin

; ---------- rosada ----------
.u_castle:
    mov rsi, r8
    xor rsi, r9
    lea rdi, [bb_pieces]
    xor [rdi + r10*8 + 40], rsi     ; kral slot
    cmp r13, 6
    je .u_wk
    cmp r13, 2
    je .u_wq
    cmp r13, 62
    je .u_bk
    mov ecx, 56
    mov edx, 59
    jmp .u_c_rook
.u_wk:
    mov ecx, 7
    mov edx, 5
    jmp .u_c_rook
.u_wq:
    mov ecx, 0
    mov edx, 3
    jmp .u_c_rook
.u_bk:
    mov ecx, 63
    mov edx, 61
.u_c_rook:
    mov rax, 1
    shl rax, cl
    mov ecx, edx
    mov rdx, 1
    shl rdx, cl
    xor rax, rdx
    lea rdi, [bb_pieces]
    xor [rdi + r10*8 + 24], rax
    xor rsi, rax
    movzx edx, byte [side]
    lea rdi, [bb_side]
    xor [rdi + rdx*8], rsi
    lea rdi, [bb_occ]
    xor [rdi], rsi

.u_fin:
    pop rcx
    ret

section .rodata
pin_df:     db 1, 0, -1, 0, 1, -1, -1, 1
pin_dr:     db 0, 1, 0, -1, 1, 1, -1, -1
align 4
pin_steps:  dd 1, 8, -1, -8, 9, 7, -9, -7
