
; ============================================================
; tb_piece_count - spocita neprazdne policka na sachovnici
; Vystup: eax = pocet figurok na sachovnici (0..64)
; ============================================================
tb_piece_count:
    ; bb_occ je inkrementalne synchronizovany s board[64] (bbtest)
    popcnt rax, [bb_occ]
    ret
