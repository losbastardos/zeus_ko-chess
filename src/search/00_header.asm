; ============================================================
; Copyright (c) 2026 Marek Suchy <marek.suchy@gmail.com>
; Vsetky prava vyhradene / All rights reserved.
; ============================================================

; ============================================================
; search.asm - NegaMax search s make/unmake
; ============================================================

%include "chess.inc"

DEFAULT REL

; A/B diagnostika heuristik (default = zapnute)
%ifndef ENABLE_PROBCUT
%define ENABLE_PROBCUT 1
%endif
%ifndef ENABLE_RFP
%define ENABLE_RFP 1
%endif
%ifndef ENABLE_RAZOR
%define ENABLE_RAZOR 1
%endif
%ifndef ENABLE_NULL_PRUNE
%define ENABLE_NULL_PRUNE 1
%endif
%ifndef ENABLE_LMP
%define ENABLE_LMP 1
%endif
%ifndef ENABLE_HISTORY_MALUS
%define ENABLE_HISTORY_MALUS 1
%endif
%ifndef ENABLE_FUTILITY
%define ENABLE_FUTILITY 1
%endif
%ifndef ENABLE_LMR
%define ENABLE_LMR 1
%endif
%ifndef LMR_INDEX_MIN
%define LMR_INDEX_MIN 5
%endif
%ifndef LMR_DEPTH_MIN
%define LMR_DEPTH_MIN 3
%endif
%ifndef LMR_BASE_REDUCTION
%define LMR_BASE_REDUCTION 1
%endif
%ifndef LMR_EXTRA_NON_IMPROVING
%define LMR_EXTRA_NON_IMPROVING 1
%endif
%ifndef NULL_MOVE_R
%define NULL_MOVE_R 3
%endif
%ifndef PROBCUT_MARGIN
%define PROBCUT_MARGIN 200
%endif
%ifndef LMP_BASE
%define LMP_BASE 3
%endif
%ifndef ENABLE_SINGULAR
%define ENABLE_SINGULAR 1
%endif
%ifndef ENABLE_TT
%define ENABLE_TT 1
%endif
%ifndef ENABLE_QDELTA
%define ENABLE_QDELTA 1
%endif
%ifndef ENABLE_CORR_HISTORY
%define ENABLE_CORR_HISTORY 1
%endif
%ifndef ENABLE_SEE_AUDIT
%define ENABLE_SEE_AUDIT 0
%endif

; Index [prev_piece][prev_to][cur_type][cur_to] (revizia po K6 gate FAIL).
; Vstup: eax = aktualny tah, %1 = prev_move, %2 = edi/edx index,
; %3 = r9d, %4 = docasny 32-bit register, %5 = 64-bit board base.
%macro CONT1_HISTORY_INDEX 5
    mov %2, %1
    shr %2, 6
    and %2, 0x3F                ; prev_to
    lea %5, [board]
%ifidn %2, edi
    movzx %4, byte [%5 + rdi]
%elifidn %2, edx
    movzx %4, byte [%5 + rdx]
%else
    %error "CONT1_HISTORY_INDEX out must be edi or edx"
%endif
    mov %3, %4
    dec %3
    and %3, 7
    and %4, 8
    imul %4, 3
    shr %4, 2
    add %3, %4                  ; prev_piece: biela 0..5, cierna 6..11
    shl %3, 6                   ; prev_piece * 64
    add %2, %3                  ; + prev_to
    imul %2, %2, 384            ; * cur_type(6) * cur_to(64)
    mov %3, eax
    and %3, 0x3F                ; cur_from
%ifidn %3, r9d
    movzx %4, byte [%5 + r9]
%else
    %error "CONT1_HISTORY_INDEX tmp1 must be r9d"
%endif
    and %4, 7
    dec %4                      ; cur_type 0..5, farba je v prev_piece
    shl %4, 6
    add %2, %4
    mov %3, eax
    shr %3, 6
    and %3, 0x3F
    add %2, %3                  ; + cur_to
%endmacro

UNDO_ENTRY_SIZE      equ 16

; Search pruning konstanty (E9)
RAZOR_MARGIN    equ 250         ; razoring: eval + margin < alpha pri depth 1
FUTILITY_MARGIN equ 150         ; futility: margin = FUTILITY_MARGIN * depth (d1: 150, d2: 300)
HISTORY_MALUS_THRESHOLD equ 0   ; history malus: prunej quiet tah za LMP hranicou ak history <= prah
EVAL_NONE       equ 0x7FFFFF00  ; sentinel: ziadny static eval (uzol v sachu)

%define PROT_READ   1
%define PROT_WRITE  2
%define MAP_SHARED  1
%define MAP_ANON    32
%define SIGCHLD     17
%define FUTEX_WAIT  0
%define FUTEX_WAKE  1

section .data

q_capture_value:
    dd 0, 100, 320, 330, 500, 900, 0

trace_w_init_prefix: db "info string wtrace init best_init=", 0
trace_w_alpha_init:  db " alpha_init=", 0
trace_w_stm:         db " stm=", 0
trace_w_fen:         db " fen=", 0
trace_w_reply_prefix: db "info string wtrace reply move=", 0
trace_w_score:       db " score=", 0
trace_w_flag:        db " flag=", 0
trace_w_alpha:       db " alpha=", 0
trace_w_beta:        db " beta=", 0
trace_w_eval:        db " eval_search=", 0
trace_w_final_prefix: db "info string wtrace final best=", 0
trace_w_returned:    db " returned=", 0
trace_w_flag_exact:  db "exact", 0
trace_w_flag_fl:     db "fail-low", 0
trace_w_flag_fh:     db "fail-high", 0


%if ENABLE_SEE_AUDIT = 1
see_audit_prefix:        db "info string see_audit calls=", 0
see_audit_repeats_txt:   db " repeats=", 0
see_audit_qnodes_txt:    db " qnodes=", 0
see_audit_ratio_txt:     db " calls_per_qnode_x1000=", 0
%endif

section .bss

undo_stack:     resb 64*UNDO_ENTRY_SIZE ; miesto pre 64 undo zaznamov
undo_sp:        resq 1          ; offset (v bajtoch) do undo_stack
nnue_delta_applied: resb 1      ; E10/F2: nnue2_move_delta(_inv) vratil 1
search_timespec: resq 2
search_ply:     resq 1          ; vzdialenost od rootu (pre mat skore + kille)
killers:        resd 2*64       ; dva killer tahy na kazdy ply
history:        resd 2*64*64    ; [side][from][to] history heuristic
cap_history:    resd 6*64*6     ; [figura][to][obet] capture history heuristic
countermoves:   resw 64*64      ; [prev_from][prev_to] -> quiet tah, ktory refutoval
cont_history:   resd 12*64*6*64 ; [prev_piece][prev_to][cur_type][cur_to]
cont_history2:  resd 64*64*64   ; [prev2_to][from][to] 2-ply continuation history
corr_history:   resd 2*1024     ; [side][hash&1023] eval correction (centipawns*64)
corr2_history:  resd 12*64      ; [figura][prev_to] countermove eval correction (centipawns*64)
move_stack:     resw 64         ; tah odohrany na danom ply (0 = null ply)
eval_stack:     resd 64         ; static eval na kazdom ply (pre improving flag)
root_best_move: resd 1          ; best move z predchadzajucej ID iteracie
null_stack:     resb 64*16      ; ulozene stavy pre null-move (side/ep/hash/halfmove)
asp_alpha:      resd 1          ; aspiration window (root)
asp_beta:       resd 1
asp_delta:      resd 1
asp_use:        resd 1          ; 1 = pouzi asp window (nastavuje uci_go)
asp_retry:      resd 1          ; pocet aspiration re-search retry
asp_prev_depth: resd 1          ; hlbska z predch. iteracie (kontrola continuity ID)
root_alpha:     resd 1          ; aktualne alpha v root slucke
root_trace_count:  resd 1       ; diagnostika: pocet top root kandidatov (max 5)
root_trace_moves:  resw 5       ; diagnostika: root tahy (zoradene podla skore)
root_trace_scores: resd 5       ; diagnostika: root skore (zoradene zostupne)
root_diag_count:   resd 1       ; detailny root log: pocet zaznamov
root_diag_moves:   resw 256     ; tah
root_diag_scores:  resd 256     ; vratene score
root_diag_alpha:   resd 256     ; alpha okno final callu
root_diag_beta:    resd 256     ; beta okno final callu
root_diag_flag:    resb 256     ; 0=exact,1=fail-low,2=fail-high
root_diag_nodes:   resq 256     ; uzly na root tah
root_diag_pv0:     resw 256     ; prvy child PV tah
root_diag_a_tmp:   resd 1
root_diag_b_tmp:   resd 1
root_diag_nodes_start: resq 1
trace_white_enable:  resb 1     ; zapina cieleny trace White uzla po d4e5
trace_white_active:  resb 1     ; interny flag pre aktualny uzol
trace_root_target:   resb 1     ; 1 ak root aktualne prehladava d4e5 vetvu
trace_move_alpha:    resd 1
trace_move_beta:     resd 1
trace_char:          resb 1
smp_worker_mode: resd 1         ; 1 = volanie z helper procesu (rovno do single rezimu)
smp_child_pids:    resq 8

; --- Lightweight profilove countery (bench/report; inkrement = 1 instr) ---
prof_qnodes:    resq 1          ; uzly v quiescence
prof_evals:     resq 1          ; volania evaluate
prof_movegen:   resq 1          ; volania generate_all_moves
prof_makes:     resq 1          ; volania make_move
prof_unmakes:   resq 1          ; volania unmake_move
prof_allprune:  resq 1          ; all-prune fallbacky v negamax

%if ENABLE_SEE_AUDIT = 1
see_audit_calls:    resq 1
see_audit_repeats:  resq 1
see_audit_table:    resq 16384   ; open-addressing set klucov (move,position)
%endif

section .text

global make_move, unmake_move, quiescence, negamax, search_best_move, perft
global undo_sp, undo_stack
global asp_alpha, asp_beta, asp_delta, asp_use, asp_retry
global root_trace_count, root_trace_moves, root_trace_scores
global root_diag_count, root_diag_moves, root_diag_scores, root_diag_alpha, root_diag_beta
global root_diag_flag, root_diag_nodes, root_diag_pv0
global trace_white_enable
global smp_worker_mode, smp_child_pids
global prof_qnodes, prof_evals, prof_movegen, prof_makes, prof_unmakes, prof_allprune

extern board, side, castle, enpassant, halfmove, fullmove
extern moved_piece, captured_piece
extern move_list, move_count
extern pv_moves, pv_moves_len, pv_table, pv_len, root_pv_table, root_pv_len
extern nodes_searched, search_last_score
extern search_limits, uci_stop_flag
extern apply_move_search, update_position_state_search
extern pos_sync_move_delta, pos_sync_move_delta_undo
extern generate_all_moves, is_in_check, evaluate
extern qs_gen_mode
extern filter_legal_moves
extern promo_pieces, moved_piece, captured_piece
extern see
extern compute_hash
extern hash_delta_pieces, hash_delta_state
extern nnue2_move_delta, nnue2_move_delta_inv, nnue_acc_hash
extern nnue3_pstate
extern bb_occ
extern tt_probe, tt_store, position_hash, tt_generation
extern check_repetition
extern hash_history, hash_count
extern tb_piece_count, tb_probe_wdl, tb_probe_dtz, tb_path_len
extern tb_dtz_debug_helper_ret, tb_dtz_debug_helper_ok
extern uci_syzygy_probe_depth
extern uci_own_book
extern search_poll_input
extern book_lookup_all, book_moves, book_moves_len, book_mode, book_search_depth, book_rating_flag
extern singular_excl
extern smp_check_stop, smp_signal_stop
extern write_cstr, print_number, msg_newline
extern uci_emit_fen, uci_print_move_token
extern uci_print_signed_number

; ============================================================
; search_eval_checked - wrapper evaluate (piece-list dual-check
; infra odstranena; BB iteracia v evaluate je primarna aj jedina cesta)
; ============================================================
search_eval_checked:
    jmp evaluate


; ============================================================
; check_time - periodicka kontrola timeoutu pre UCI search
; Vystup: eax = 1 ak treba zastavit, inak 0
; Pozor: volajuce negamax/quiescence maju v rdi/rsi/rdx/rcx argumenty
; (ukladaju ich az po call), preto su tu okrem rbx ulozene aj tie.
; ============================================================
