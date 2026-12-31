perft:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    mov rbp, rsp
    mov r15, rdi            ; depth uloz pred helper volaniami

    test r15, r15
    jnz .recurse
    mov rax, 1
    jmp .done

.recurse:
    call generate_all_moves
    movzx r14, word [move_count]
    test r14, r14
    jz .zero

    ; lokalna kopia zoznamu tahov
    mov rax, r14
    shl rax, 1
    add rax, 15
    and rax, ~15
    sub rsp, rax

    lea rsi, [move_list]
    mov rdi, rsp
    mov rcx, r14
.copy_loop:
    mov ax, [rsi]
    mov [rdi], ax
    add rsi, 2
    add rdi, 2
    dec rcx
    jnz .copy_loop

    xor r13, r13            ; celkovy pocet
    xor r12, r12            ; index tahu

.move_loop:
    cmp r12, r14
    jge .loop_done

    movzx rax, word [rsp + r12*2]

    push r12
    push r13
    call make_move

    mov rdi, r15
    dec rdi
    call perft
    mov rbx, rax            ; uloz vysledok

    call unmake_move

    pop r13
    pop r12
    add r13, rbx
    inc r12
    jmp .move_loop

.loop_done:
    mov rax, r13
    jmp .done

.zero:
    xor rax, rax

.done:
    mov rsp, rbp
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret


; ============================================================
; collect_pv - ulozi celu PV do pv_moves[] (pre panel/UCI)
; Pouziva predpocitanu pv_table z searchu (rychlejsie ako TT sonda).
; ============================================================
collect_pv:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 360              ; aligned 16B, ulozisko 40 hashov navstivenych pozicii

    xor ebx, ebx              ; pocet tahov v pv_moves (a aplikovanych cez make_move)
    xor r12d, r12d            ; index do root_pv_table
    mov r13, [root_pv_len]
    cmp r13, 40
    jle .pv_pref_loop
    mov r13, 40

.pv_pref_loop:
    cmp r12, r13
    jge .pv_tt_walk
    ; skopiruj root_pv_table[r12] len ak je legalny v aktualnej pozicii
    lea rsi, [root_pv_table]
    movzx r14d, word [rsi + r12*2]
    call generate_all_moves
    movzx ecx, word [move_count]
    lea rsi, [move_list]
    xor r15d, r15d
.pv_pref_find:
    cmp r15, rcx
    jge .pv_tt_walk            ; stary fragment mimo legalnych -> koniec prefixu
    movzx eax, word [rsi + r15*2]
    cmp eax, r14d
    je .pv_pref_apply
    inc r15
    jmp .pv_pref_find

.pv_pref_apply:
    ; uloz aktualny hash do zoznamu pre detekciu cyklov (bez testu — prefix je unikatny z searchu)
    mov rax, [position_hash]
    mov [rsp + rbx*8], rax
    mov word [pv_moves + rbx*2], r14w
    mov eax, r14d
    call make_move
    inc qword [search_ply]
    inc ebx
    inc r12
    jmp .pv_pref_loop

.pv_tt_walk:
    cmp ebx, 40
    jge .pv_done_walk

    ; kontrola opakovaneho hashu (cyklus v TT)
    mov rax, [position_hash]
    xor ecx, ecx
.pv_rep_scan:
    cmp rcx, rbx
    jge .pv_rep_ok
    cmp rax, [rsp + rcx*8]
    je .pv_done_walk
    inc rcx
    jmp .pv_rep_scan
.pv_rep_ok:
    mov [rsp + rbx*8], rax

    ; TT sonda bez filtra skore (rsi=0 -> vrati ulozeny tah v r8w pri hite)
    mov rdi, rax
    xor esi, esi
    mov rdx, -1000000
    mov rcx, 1000000
    call tt_probe
    test r8w, r8w
    jz .pv_done_walk
    movzx r14d, r8w

    ; overenie legalnosti tahu (ochrana proti kolizii hashu)
    call generate_all_moves
    movzx ecx, word [move_count]
    lea rsi, [move_list]
    xor r15d, r15d
.pv_legal_scan:
    cmp r15, rcx
    jge .pv_done_walk
    movzx eax, word [rsi + r15*2]
    cmp eax, r14d
    je .pv_found_legal
    inc r15
    jmp .pv_legal_scan

.pv_found_legal:
    mov word [pv_moves + rbx*2], r14w
    mov eax, r14d
    call make_move
    inc qword [search_ply]
    inc ebx
    jmp .pv_tt_walk

.pv_done_walk:
    mov [pv_moves_len], rbx

.pv_unmake_loop:
    test rbx, rbx
    jz .pv_exit
    dec qword [search_ply]
    call unmake_move
    dec ebx
    jmp .pv_unmake_loop

.pv_exit:
    lea rsp, [rbp - 40]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; ============================================================
; book_pick_move - knizny tah s volitenym vypoctom
; book_mode=0: legacy — prvy knizny tah (okamzity)
; book_mode=1: "thinking book" — engine si vypocita svoj najlepsi tah
;   na book_search_depth (search_best_move) a knizny tah overi:
;   - ak je search-best v knihe -> hra sa search-best (kniha suhlasi)
;   - inak sa knizny tah ohodnoti (make/negamax/unmake); ak je v
;     margine BOOK_MARGIN cp od search-best, hra sa knizny (zachova
;     opening znalost/inventory), inak prevezme search-best
; Vystup: rax = 16-bit tah, 0 = ziaden knizny tah
; ============================================================
%define BOOK_MARGIN 80

global book_pick_move
book_pick_move:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov byte [book_rating_flag], 1
    call book_lookup_all          ; naplni book_moves / book_moves_len
    mov r12, [book_moves_len]
    test r12, r12
    jz .none
    cmp byte [book_mode], 0
    je .first
    ; vlastny vypocet: najlepsi tah na nizkej hlbke
    movzx rdi, byte [book_search_depth]
    call search_best_move
    mov rbx, rax                  ; search-best move
    test rbx, rbx
    jz .first                     ; search nenasiel nic -> knizny prvy
    mov r13d, dword [search_last_score]  ; search-best skore
    ; je search-best v knihe?
    xor rcx, rcx
.find_loop:
    cmp rcx, r12
    jae .verify_book
    lea rax, [book_moves]
    movzx edx, word [rax + rcx*2]
    cmp edx, ebx
    je .return_best               ; kniha suhlasi s vypoctom
    inc rcx
    jmp .find_loop
.verify_book:
    ; ohodnot prvy knizny tah
    lea rax, [book_moves]
    movzx r14d, word [rax]
    mov rax, r14
    call make_move
    movzx rdi, byte [book_search_depth]
    dec rdi
    mov rsi, -INF
    mov rdx, INF
    mov rcx, 1
    call negamax
    neg eax                       ; skore knizneho tahu z pohladu root
    mov r15d, eax
    call unmake_move
    ; knizny v margine? -> hra sa knizny, inak search-best
    mov eax, r13d
    sub eax, r15d                 ; search_best - book
    cmp eax, BOOK_MARGIN
    jg .return_book
.return_best:
    mov rax, rbx
    jmp .ret
.return_book:
    mov eax, r14d
    jmp .ret
.first:
    lea rax, [book_moves]
    movzx eax, word [rax]
    jmp .ret
.none:
    xor eax, eax
.ret:
    mov byte [book_rating_flag], 0
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

