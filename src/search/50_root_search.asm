search_best_move:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbp, rsp

    ; helper procesy (smp.asm) musia ist rovno do single rezimu;
    ; poistka proti buducej SMP dispatch logike
    cmp dword [smp_worker_mode], 0
    jne .sbm_single

.sbm_single:
    mov rbx, rdi            ; odloz hlbku searchu pred volaniami

    mov qword [nodes_searched], 0
    mov qword [prof_qnodes], 0
    mov qword [prof_evals], 0
    mov qword [prof_movegen], 0
    mov qword [prof_makes], 0
    mov qword [prof_unmakes], 0
    mov qword [prof_allprune], 0
%if ENABLE_SEE_AUDIT = 1
    call see_audit_reset
%endif
    mov dword [search_last_score], 0
    mov qword [search_ply], 0
    mov qword [root_pv_len], 0   ; root PV zacina prazdna

    ; vynuluj killer tabulku; history/cap_history/countermoves/continuation/corr
    ; len pri prvej ID iteracii
    lea rdi, [killers]
    mov rcx, 2*64
    xor eax, eax
    rep stosd
    cmp rbx, 1
    jne .skip_history_clear
    lea rdi, [history]
    mov rcx, (2*64*64)/2      ; 16-bit slova -> po dvoch v dworde
    rep stosd
    lea rdi, [cap_history]
    mov rcx, (6*64*6)/2
    rep stosd
    lea rdi, [countermoves]
    mov rcx, 64*64/2          ; slova -> po dvoch v dworde
    rep stosd
    lea rdi, [cont_history]
    mov rcx, (64*64*64)/2
    rep stosd
    lea rdi, [cont_history2]
    mov rcx, (64*64*64)/2
    rep stosd
    lea rdi, [corr_history]
    mov rcx, 2*1024
    rep stosd
    lea rdi, [corr2_history]
    mov rcx, 12*64
    rep stosd
    ; nova pozicia/go: reset root ordering hintu z predch. iteracie
    mov dword [root_best_move], 0
    ; nova generacia TT pri kazdom novom go (prva ID iteracia)
    inc dword [tt_generation]
.skip_history_clear:

    call generate_all_moves
    mov r15, rbx
    movzx r12, word [move_count]
    test r12, r12
    jz .no_moves

    ; lokalna kopia tahov + TB root ordering polia:
    ;   [rsp, rsp+move_bytes)                      tahy (word)
    ;   [rsp+move_bytes, +cls_bytes)               TB trieda/tah (0=none,1=win,2=draw,3=loss)
    ;   [rsp+move_bytes+cls_bytes, +4*r12)         DTZ v parent perspektive (signed dword)
    mov rax, r12
    shl rax, 1
    add rax, 7
    and rax, ~7              ; move_bytes (8-align)
    mov rcx, rax
    lea rax, [r12 + 7]
    and rax, ~7              ; cls_bytes (8-align)
    add rcx, rax
    mov rax, r12
    shl rax, 2               ; dtz bytes
    add rcx, rax
    add rcx, 64              ; TB root ordering lokalov [rbp-8..rbp-40]
    sub rsp, rcx

    lea rsi, [move_list]
    mov rdi, rsp
    mov rcx, r12
.copy_loop:
    mov ax, [rsi]
    mov [rdi], ax
    add rsi, 2
    add rdi, 2
    dec rcx
    jnz .copy_loop

    ; --- TB ROOT DTZ ORDERING (probe raz na root poziciu) ---
    ; Podmienky: nie sme v book (uci_own_book=0), nastavena TB cesta,
    ; tb_piece_count <= TB_ROOT_MAX_PIECES. Kazdy tah sa probe-ne
    ; (make -> tb_probe_dtz -> unmake) a dostane TB triedu; DTZ hodnota
    ; sa zoberie z helper debug globalu (signed, child STM perspektiva,
    ; negovane do parent perspektivy). Ak neprobuje ziadny tah
    ; (vsetko TB_NOT_FOUND), ordering sa nijak nemeni.
    ; tb_probe_dtz vracia triedu strany na tahu: 0=draw, 1=win, 2=loss,
    ; TB_NOT_FOUND = tabulka/trieda neexistuje.
    mov qword [rbp - 8], 0          ; tbroot_active
    mov qword [rbp - 16], 0         ; tbroot_cls_base
    mov qword [rbp - 24], 0         ; tbroot_dtz_base
    mov qword [rbp - 32], 0         ; tbroot_probovanych
    cmp byte [uci_own_book], 0
    jne .tbroot_done
    cmp qword [tb_path_len], 0
    jle .tbroot_done
    call tb_piece_count
    cmp eax, TB_ROOT_MAX_PIECES
    jg .tbroot_done
    mov rax, r12
    shl rax, 1
    add rax, 7
    and rax, ~7              ; move_bytes
    lea rcx, [rsp + rax]     ; cls base
    mov [rbp - 16], rcx
    lea rdx, [r12 + 7]
    and rdx, ~7
    add rdx, rcx             ; dtz base
    mov [rbp - 24], rdx
    xor edx, edx
.tbroot_zero:
    cmp rdx, r12
    jae .tbroot_zero_done
    mov byte [rcx + rdx], 0
    inc rdx
    jmp .tbroot_zero
.tbroot_zero_done:
    xor ecx, ecx             ; i = 0
.tbroot_probe:
    cmp rcx, r12
    jae .tbroot_probe_done
    movzx eax, word [rsp + rcx*2]
    push rcx
    call make_move
    call tb_probe_dtz
    mov r8, [rsp]            ; index i
    xor r9d, r9d             ; 0 = ziaden TB info
    cmp eax, TB_NOT_FOUND
    je .tbroot_store
    inc qword [rbp - 32]
    cmp eax, 2               ; child loss -> parent vyhra
    je .tbroot_parent_win
    cmp eax, 1               ; child win -> parent prehra
    je .tbroot_parent_loss
    mov r9d, 2               ; draw
    jmp .tbroot_map_dtz
.tbroot_parent_win:
    mov r9d, 1
    jmp .tbroot_map_dtz
.tbroot_parent_loss:
    mov r9d, 3
.tbroot_map_dtz:
    ; helper DTZ (child STM, signed) -> parent D = -dtz, clamp [-999,999]
    ; neznama DTZ (fallback trieda): win -> +500, loss -> -500 (stred pasma)
    mov r10d, dword [tb_dtz_debug_helper_ret]
    cmp byte [tb_dtz_debug_helper_ok], 0
    je .tbroot_dtz_default
    cmp r10d, DTZ_UNSUPPORTED
    je .tbroot_dtz_default
    cmp r10d, TB_NOT_FOUND
    je .tbroot_dtz_default
    neg r10d
    jmp .tbroot_dtz_clamp
.tbroot_dtz_default:
    mov r10d, 500
    cmp r9d, 3
    je .tbroot_loss_default
    cmp r9d, 1
    jne .tbroot_dtz_clamp
    ; parent win bez helper DTZ: ak je child prave matovaný, D=1
    ; (najrychlejsia mozna vyhra); inak neznama DTZ = 500
    push r8
    push r9
    call generate_all_moves
    call filter_legal_moves
    movzx eax, word [move_count]
    test eax, eax
    jnz .tbroot_mate_done
    movzx eax, byte [side]
    call is_in_check
    test eax, eax
    jz .tbroot_mate_done
    mov r10d, 1
.tbroot_mate_done:
    pop r9
    pop r8
    jmp .tbroot_dtz_clamp
.tbroot_loss_default:
    mov r10d, -500
.tbroot_dtz_clamp:
    cmp r10d, 999
    jle .tbroot_dtz_lo
    mov r10d, 999
.tbroot_dtz_lo:
    cmp r10d, -999
    jge .tbroot_dtz_save
    mov r10d, -999
.tbroot_dtz_save:
    mov rax, [rbp - 24]
    mov dword [rax + r8*4], r10d
.tbroot_store:
    mov rax, [rbp - 16]
    mov byte [rax + r8], r9b
    call unmake_move
    pop rcx
    inc rcx
    jmp .tbroot_probe
.tbroot_probe_done:
    cmp qword [rbp - 32], 0
    je .tbroot_done
    mov qword [rbp - 8], 1
.tbroot_done:

    mov r13, -INF           ; best score
    xor r14d, r14d          ; best move
    mov dword [root_trace_count], 0
    mov dword [root_diag_count], 0
    xor rcx, rcx
    ; aspiration: ak nepoziadane, pouzi plne okno
    cmp dword [asp_use], 0
    jne .asp_ready
    mov dword [asp_alpha], -INF
    mov dword [asp_beta], INF
.asp_ready:
    mov eax, [asp_alpha]
    mov [root_alpha], eax

.move_loop:
    ; na roote kontrolujeme stop/time vzdy (pocet root tahov je maly)
    call check_time
    test eax, eax
    jnz .loop_done

    cmp byte [uci_stop_flag], 0
    jne .loop_done

    cmp rcx, r12
    jge .loop_done

    ; jednoduche ordering: captures/promocie dopredu (selection)
    mov r10, rcx            ; best index
    mov r11d, -1            ; best score
    mov r8, rcx             ; scan index
    lea rsi, [board]

.root_sel_loop:
    cmp r8, r12
    jge .root_sel_done

    movzx rax, word [rsp + r8*2]
    xor edx, edx

    ; root ordering key:
    ; - promo bonus
    ; - capture MVV-LVA (+capture history)
    ; - quiet history
    mov r9d, eax
    shr r9d, 12
    and r9d, 0xF

    ; promo bonus
    cmp r9d, FLAG_PROMO_Q
    jb .root_not_promo
    cmp r9d, FLAG_PROMO_N
    ja .root_not_promo
    add edx, 80000
.root_not_promo:

    ; en-passant je capture aj ked board[to] je prazdny
    cmp r9d, FLAG_ENPASSANT
    je .root_cap_ep

    movzx edi, ax
    shr edi, 6
    and edi, 0x3F
    bt qword [bb_occ], rdi
    jc .root_cap_normal

    ; cieleny tie-break: nepreferuj manualny krok kralom z e1/e8,
    ; ked su root skore remizovane.
    movzx r9d, ax
    and r9d, 0x3F                 ; from
    cmp r9d, 4                    ; e1
    je .root_king_home_check
    cmp r9d, 60                   ; e8
    jne .root_rook_home_check
.root_king_home_check:
    movzx edi, byte [rsi + r9]
    and edi, PIECE_MASK
    cmp edi, KING
    jne .root_rook_home_check
    sub edx, 25000

    ; sekundarny tie-break: v otvarani nepreferuj manualny tah domacou vezou
    ; z a1/h1/a8/h8, ak nejde o nutenu takticku volbu.
.root_rook_home_check:
    movzx r9d, ax
    and r9d, 0x3F                 ; from
    cmp r9d, 0                    ; a1
    je .root_rook_home_sq
    cmp r9d, 7                    ; h1
    je .root_rook_home_sq
    cmp r9d, 56                   ; a8
    je .root_rook_home_sq
    cmp r9d, 63                   ; h8
    jne .root_quiet_hist
.root_rook_home_sq:
    movzx edi, byte [rsi + r9]
    and edi, PIECE_MASK
    cmp edi, ROOK
    jne .root_quiet_hist
    movzx edi, word [fullmove]
    cmp edi, 12
    ja .root_quiet_hist
    sub edx, 12000

    ; quiet history[side][from][to]
.root_quiet_hist:
    movzx edi, byte [side]
    shl edi, 12
    mov r9d, eax
    and r9d, 0x3F
    shl r9d, 6
    add edi, r9d
    mov r9d, eax
    shr r9d, 6
    and r9d, 0x3F
    add edi, r9d
    lea r9, [history]
    movzx edi, word [r9 + rdi*2]
    add edx, edi
    jmp .root_score_done

.root_cap_ep:
    ; EP: victim pawn, attacker pawn
    add edx, 200900
    movzx edi, ax
    shr edi, 6
    and edi, 0x3F
    imul edi, edi, 6
    lea r9, [cap_history]
    movzx edi, word [r9 + rdi*2]
    add edx, edi
    jmp .root_score_done

.root_cap_normal:
    ; capture MVV-LVA + live cap_history
    movzx edi, ax
    shr edi, 6
    and edi, 0x3F
    movzx edi, byte [rsi + rdi]      ; victim
    and edi, PIECE_MASK
    lea r9, [q_capture_value]
    mov edi, dword [r9 + rdi*4]
    imul edi, edi, 10
    add edx, 200000
    add edx, edi

    movzx edi, ax
    and edi, 0x3F
    movzx edi, byte [rsi + rdi]      ; attacker
    and edi, PIECE_MASK
    sub edx, dword [r9 + rdi*4]

    ; cap_history index = (attacker-1)*384 + to*6 + (victim-1)
    movzx edi, ax
    and edi, 0x3F
    movzx edi, byte [rsi + rdi]
    and edi, PIECE_MASK
    dec edi
    imul edi, edi, 384
    mov r9d, edi
    movzx edi, ax
    shr edi, 6
    and edi, 0x3F
    imul edi, edi, 6
    add r9d, edi
    movzx edi, ax
    shr edi, 6
    and edi, 0x3F
    movzx edi, byte [rsi + rdi]
    and edi, PIECE_MASK
    dec edi
    add r9d, edi
    lea rdi, [cap_history]
    movzx r9d, word [rdi + r9*2]
    add edx, r9d

.root_score_done:
    ; --- TB root ordering bonus ---
    ; Vyhra (najmensia DTZ prva) > remiza > prehra (najvacsia DTZ prva).
    ; Tier bonusy (10/20/30M) dominuju nad default klucom aj prev-iter
    ; bonusom (+1M), takze TB-informovane tahy idu vzdy vpred.
    cmp qword [rbp - 8], 0
    je .tbroot_key_done
    mov rdi, [rbp - 16]
    movzx edi, byte [rdi + r8]
    cmp edi, 1
    je .tbroot_key_win
    cmp edi, 2
    je .tbroot_key_draw
    cmp edi, 3
    jne .tbroot_key_done
    ; prehra: najvacsia DTZ (oddaluj prehru) prva
    mov rdi, [rbp - 24]
    mov edi, dword [rdi + r8*4]     ; D < 0
    neg edi
    cmp edi, 999
    jle .tbroot_loss_add
    mov edi, 999
.tbroot_loss_add:
    add edx, 10000000
    add edx, edi
    jmp .tbroot_key_done
.tbroot_key_win:
    ; vyhra: najmensia DTZ (najkratsia vyhra) prva
    mov rdi, [rbp - 24]
    mov edi, dword [rdi + r8*4]     ; D > 0
    cmp edi, 999
    jle .tbroot_win_sub
    mov edi, 999
.tbroot_win_sub:
    mov r9d, 999
    sub r9d, edi
    add edx, 30000000
    add edx, r9d
    jmp .tbroot_key_done
.tbroot_key_draw:
    add edx, 20000000
.tbroot_key_done:
    ; best move z predchadzajucej ID iteracie ma prioritu
    cmp ax, word [root_best_move]
    jne .root_score_cmp
    add edx, 1000000
.root_score_cmp:
    cmp edx, r11d
    jle .root_sel_next
    mov r11d, edx
    mov r10, r8

.root_sel_next:
    inc r8
    jmp .root_sel_loop

.root_sel_done:
    cmp r10, rcx
    je .root_sel_picked
    mov ax, [rsp + rcx*2]
    mov dx, [rsp + r10*2]
    mov [rsp + rcx*2], dx
    mov [rsp + r10*2], ax

.root_sel_picked:

    movzx rax, word [rsp + rcx*2]
    mov byte [trace_root_target], 0
    cmp byte [trace_white_enable], 0
    je .root_trace_target_done
    cmp eax, 2331                 ; d4e5
    jne .root_trace_target_done
    mov byte [trace_root_target], 1
.root_trace_target_done:
    mov r9, [nodes_searched]
    mov [root_diag_nodes_start], r9
    push rcx
    call make_move
    inc qword [search_ply]
    mov rcx, [rsp]          ; obnov index

    mov rdi, r15
    dec rdi
    ; Root PVS default: plne okno len pre prvy tah.
    test rcx, rcx
    jz .root_full
.root_pvs:
    ; PVS null window: child (-(alpha+1), -alpha) ako v negamax slucke
    movsxd rsi, dword [root_alpha]
    neg rsi
    dec rsi                 ; -(alpha+1)
    movsxd rdx, dword [root_alpha]
    neg rdx                 ; -alpha
    mov eax, [root_alpha]
    mov [root_diag_a_tmp], eax
    mov eax, [root_alpha]
    inc eax
    mov [root_diag_b_tmp], eax
    jmp .root_call
.root_full:
    mov eax, [asp_alpha]
    mov [root_diag_a_tmp], eax
    mov eax, [asp_beta]
    mov [root_diag_b_tmp], eax
    movsxd rsi, dword [asp_beta]
    neg rsi                 ; -beta
    movsxd rdx, dword [asp_alpha]
    neg rdx                 ; -alpha
.root_call:
    push rcx                ; zachovaj index
    mov rcx, 1              ; allow_null = 1
    call negamax
    pop rcx                 ; obnov index
    neg eax
    ; PVS re-search: null-window tah s alpha < score < beta
    cmp qword [rsp], 0
    je .root_searched
    cmp eax, dword [root_alpha]
    jle .root_searched
    cmp eax, dword [asp_beta]
    jge .root_searched
    mov rdi, r15
    dec rdi
    mov eax, [asp_alpha]
    mov [root_diag_a_tmp], eax
    mov eax, [asp_beta]
    mov [root_diag_b_tmp], eax
    movsxd rsi, dword [asp_beta]
    neg rsi
    movsxd rdx, dword [asp_alpha]
    neg rdx
    push rcx                ; zachovaj index
    mov rcx, 1
    call negamax
    pop rcx                 ; obnov index
    neg eax
.root_searched:
    dec qword [search_ply]
    call unmake_move
    mov byte [trace_root_target], 0
    pop rcx                 ; index pushnuty pred make_move

    cmp byte [uci_stop_flag], 0
    jne .loop_done

    ; detailny root log: score, okno, fail flag, nodes, child pv0
    mov edx, [root_diag_count]
    cmp edx, 256
    jae .root_diag_done

    mov bx, word [rsp + rcx*2]
    mov [root_diag_moves + rdx*2], bx
    mov [root_diag_scores + rdx*4], eax
    mov esi, [root_diag_a_tmp]
    mov [root_diag_alpha + rdx*4], esi
    mov esi, [root_diag_b_tmp]
    mov [root_diag_beta + rdx*4], esi

    mov esi, eax
    mov edi, [root_diag_a_tmp]
    cmp esi, edi
    jle .root_diag_fl
    mov edi, [root_diag_b_tmp]
    cmp esi, edi
    jge .root_diag_fh
    mov byte [root_diag_flag + rdx], 0
    jmp .root_diag_flag_done
.root_diag_fl:
    mov byte [root_diag_flag + rdx], 1
    jmp .root_diag_flag_done
.root_diag_fh:
    mov byte [root_diag_flag + rdx], 2
.root_diag_flag_done:

    mov r8, [nodes_searched]
    sub r8, [root_diag_nodes_start]
    mov [root_diag_nodes + rdx*8], r8
    mov bx, word [pv_table + 128]
    mov [root_diag_pv0 + rdx*2], bx
    inc dword [root_diag_count]
.root_diag_done:

    ; diagnostika: udrzuj top 5 root tahov podla skore zostupne
    movzx r8d, word [rsp + rcx*2]
    push rax
    push rcx
    push rdx
    push rsi
    push rdi
    push rbx
    push r8

    mov edx, dword [root_trace_count]
    cmp edx, 5
    jb .trace_insert

    mov esi, dword [root_trace_scores + 4*4]
    cmp eax, esi
    jle .trace_done
    mov edx, 4
    jmp .trace_store

.trace_insert:
    inc dword [root_trace_count]

.trace_store:
    mov dword [root_trace_scores + rdx*4], eax
    mov bx, word [rsp]
    mov word [root_trace_moves + rdx*2], bx

.trace_bubble:
    test edx, edx
    jz .trace_done
    mov esi, dword [root_trace_scores + rdx*4]
    mov edi, dword [root_trace_scores + rdx*4 - 4]
    cmp esi, edi
    jle .trace_done

    mov dword [root_trace_scores + rdx*4 - 4], esi
    mov dword [root_trace_scores + rdx*4], edi

    mov bx, word [root_trace_moves + rdx*2]
    mov di, word [root_trace_moves + rdx*2 - 2]
    mov word [root_trace_moves + rdx*2 - 2], bx
    mov word [root_trace_moves + rdx*2], di

    dec edx
    jmp .trace_bubble

.trace_done:
    pop r8
    pop rbx
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rax

    cmp eax, r13d
    jl .next
    jg .take_new

    ; tie-break pri rovnakom score:
    ; v otvoreni nepreferuj manualne tahy domacim kralom/vezou,
    ; ak uz best tah je takejto povahy a novy tah nie je.
    mov ebx, eax
    movzx r8d, word [rsp + rcx*2]
    mov edi, r8d
    call is_home_opening_move
    mov edx, eax
    movzx r8d, r14w
    mov edi, r8d
    call is_home_opening_move
    mov esi, eax
    mov eax, ebx

    cmp esi, 1
    jne .next                       ; best nie je home-king -> ponechaj best
    cmp edx, 0
    jne .next                       ; current je tiez home-king -> bez zmeny

.take_new:
    mov r13d, eax
    mov dword [root_alpha], eax   ; alpha = best
    movzx r14d, word [rsp + rcx*2]

    ; --- update root PV (ply 0) ---
    push rax
    push rbx
    push rcx
    push rsi
    push rdi
    push r14

    lea rdi, [root_pv_table]     ; prvy tah root PV
    mov [rdi], r14w

    mov rcx, [pv_len + 8]        ; dlzka child PV (root dieta je na ply 1)
    mov rbx, rcx
    lea rsi, [pv_table + 128]    ; child PV zaciatok
    lea rdi, [root_pv_table + 2] ; parent za prvym tahom
    rep movsw

    inc rbx
    mov [root_pv_len], rbx       ; dlzka root PV

    pop r14
    pop rdi
    pop rsi
    pop rcx
    pop rbx
    pop rax

.next:
    inc rcx
    jmp .move_loop

.loop_done:
    test r14d, r14d
    jnz .have_best
    cmp r12, 0
    je .have_best
    movzx r14d, word [rsp]
    mov r13d, 0

.have_best:
    mov dword [root_best_move], r14d   ; pre ordering v dalsej ID iteracii

    mov dword [search_last_score], r13d
    mov edi, r14d
    call collect_pv         ; naplni pv_moves[] pre panel/UCI vypis
    mov eax, r14d
    jmp .sbm_exit

.no_moves:
    xor eax, eax

.sbm_exit:
%if ENABLE_SEE_AUDIT = 1
    call see_audit_emit
%endif
    mov rsp, rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; vrati 1, ak je tah manualny home-king/home-rook tah v ranom otvoreni
; (pre tie-break pri rovnakom root score)
is_home_opening_move:
    push rbx
    push r12
    mov r12d, edi
    mov r9d, edi
    shr r9d, 12
    cmp r9d, FLAG_CASTLE
    je .not_home

    mov r9d, edi
    and r9d, 0x3F
    cmp r9d, 4
    je .check_king
    cmp r9d, 60
    jne .check_rook

.check_king:
    lea r11, [board]
    movzx r10d, byte [r11 + r9]
    and r10d, PIECE_MASK
    cmp r10d, KING
    jne .check_rook
    mov eax, 1
    jmp .done

.check_rook:
    cmp r9d, 0
    je .rook_sq
    cmp r9d, 7
    je .rook_sq
    cmp r9d, 56
    je .rook_sq
    cmp r9d, 63
    jne .not_home

.rook_sq:
    lea r11, [board]
    movzx r10d, byte [r11 + r9]
    and r10d, PIECE_MASK
    cmp r10d, ROOK
    jne .not_home
    movzx r10d, word [fullmove]
    cmp r10d, 12
    ja .not_home
    mov eax, 1
    jmp .done

.not_home:
    xor eax, eax

.done:
    pop r12
    pop rbx
    ret

; ============================================================
; perft - spocita legalne listove uzly do danej hlbky
; Vstup:  rdi = hlbka
; Vystup: rax = pocet uzlov (64-bit)
; ============================================================
