; ============================================================
; Copyright (c) 2026 Marek Suchy <marek.suchy@gmail.com>
; Vsetky prava vyhradene / All rights reserved.
; ============================================================

; ============================================================
; nnue.asm - NNUE loader (faza 1: linearny PST model)
;
; Format net.nnue (little-endian):
;   magic "NNUE" u32, version u32 (=1)
;   MG: own[6][64] int16, enemy[6][64] int16
;   EG: own[6][64] int16, enemy[6][64] int16
;   spolu 3080 bajtov
;
; own/enemy su rel. strane na tahu (STM); figurky opacnej farby ako
; STM sa mirroruju (rel_sq = sq ^ 56). Loader nakopiruje hodnoty do
; pst_runtime_mg/eg layoutu [own 7x64][enemy 7x64] per faza
; (slot 0 = empty zostava nulovy), int16 -> int8 clip.
; Pri chybe suboru/magicu/verzie vrati eax=1 (caller fallback classic).
; ============================================================

%include "chess.inc"

DEFAULT REL

%define NNUE_MAGIC    0x45554e4e   ; "NNUE" little-endian
%define NNUE_VERSION  1
%define NNUE_FILESIZE (8 + 4*6*64*2)
; v3 (HalfKP) konstanty — syscall/mmap cisla ako v tt.asm/tb.asm
%define NNUE3_F       40960        ; 2*64*5*64 king-rel featury
%define NNUE3_MAXH    512          ; acc buffer limit (stack 2 KB)
%define SYS_MMAP      9
%define SYS_MUNMAP    11
%define SYS_LSEEK     8
%define SYS_READLINK  89
%define PROT_READ     1
%define MAP_PRIVATE   2


section .bss
nnue_buf: resb NNUE_FILESIZE

section .text
global nnue_load
extern pst_runtime_mg, pst_runtime_eg

; ============================================================
; nnue_load - nacita net subor do pst_runtime tabuliek
; Vstup:  rdi = cesta (NUL-terminated)
; Vystup: eax = 0 OK, 1 = chyba
; ============================================================
nnue_load:
    push rbx
    push r12
    push r13
    push r14
    ; open(path, O_RDONLY) - rdi uz obsahuje cestu
    mov rax, SYS_OPEN
    xor esi, esi                 ; O_RDONLY
    xor edx, edx
    syscall
    test rax, rax
    js .fail
    mov r12, rax                 ; fd
    ; read cely subor
    mov rax, SYS_READ
    mov rdi, r12
    lea rsi, [nnue_buf]
    mov rdx, NNUE_FILESIZE
    syscall
    mov r13, rax                 ; nacitane bajty
    mov rax, SYS_CLOSE
    mov rdi, r12
    syscall
    cmp r13, NNUE_FILESIZE
    jl .fail
    ; magic + verzia
    mov eax, dword [nnue_buf]
    cmp eax, NNUE_MAGIC
    jne .fail
    mov eax, dword [nnue_buf + 4]
    cmp eax, NNUE_VERSION
    jne .fail
    ; 4 sekcie: MG own, MG enemy, EG own, EG enemy
    ; zdroj offset v bufri: 8 + sekcia*768 ; kazda sekcia = 6 fig x 128 B
    ; ciel: faza baza + (sekcia&1 ? 7*64 : 0) + (fig+1)*64
    xor r14, r14                 ; sekcia 0..3
.sect_loop:
    cmp r14, 4
    jae .ok
    ; zdrojovy base = nnue_buf + 8 + sekcia*768
    mov rax, r14
    imul rax, rax, 768
    lea rbx, [nnue_buf + 8]
    add rbx, rax                 ; rbx = zdroj
    ; cielovy base: sekcia 0,1 -> mg ; 2,3 -> eg ; own (0,2) / enemy (1,3)
    mov rax, r14
    shr rax, 1                   ; 0 = mg, 1 = eg
    lea rdx, [pst_runtime_mg]
    cmp rax, 0
    je .phase_ok
    lea rdx, [pst_runtime_eg]
.phase_ok:
    mov rax, r14
    and rax, 1
    imul rax, rax, 7*64          ; enemy = +7*64 bajtov
    lea r13, [rdx + rax]         ; ciel base
    ; 6 figurok
    xor r12, r12                 ; fig 0..5
.fig_loop:
    cmp r12, 6
    jae .next_sect
    ; zdroj: rbx + fig*128 ; ciel: r13 + (fig+1)*64
    mov rax, r12
    shl rax, 7                   ; fig*128 (int16 = 2B)
    lea rsi, [rbx + rax]
    mov rax, r12
    shl rax, 6                   ; fig*64
    lea rdi, [r13 + rax]
    add rdi, 64                  ; +64 = preskoc empty slot 0
    ; skopiruj 64 hodnot s int8 clip
    xor rcx, rcx
.copy_loop:
    cmp rcx, 64
    jae .next_fig
    movsx eax, word [rsi + rcx*2]
    cmp eax, 127
    jle .clip_lo
    mov eax, 127
.clip_lo:
    cmp eax, -128
    jge .clip_done
    mov eax, -128
.clip_done:
    mov [rdi + rcx], al
    inc rcx
    jmp .copy_loop
.next_fig:
    inc r12
    jmp .fig_loop
.next_sect:
    inc r14
    jmp .sect_loop
.ok:
    xor eax, eax
    jmp .ret
.fail:
    mov eax, 1
.ret:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ============================================================
; NNUE faza 2: 1-skryta-vrstva forward pass
; Format net v2: magic, ver=2, H, shift1, shift2, b1q[H] i32,
; W1q[F x H] i16 (feature-major: W1[i*H + j]), b2q i32, W2q[H] i16
; Inference: acc[j] = sum_i x[i]*W1q[i*H+j] + b1q[j]
;            h[j]   = clip(acc[j] >> shift1, 0, 255)
;            eval   = (sum_j h[j]*W2q[j] + b2q) >> shift2   (cp)
; Feature indexy (zhodne s trainerom):
;   non-king: (own*5 + typ-1)*64 + rel_sq ; king: 640 + own*64 + rel_sq
;   own = (farba figury == strana na tahu) ? 0 : 1
;   rel_sq = (strana na tahu == biela) ? sq : sq ^ 56
; ============================================================

%define NNUE2_F 768
%define NNUE2_MAXH 256

section .bss
; V2 buffer: max H=256 → 20 + 4H + 2*768*H + 4 + 2H = 24 + 2054H ≤ 526 168.
; Loader validuje presnu ocakavanu velkost voci H z hlavicky (fix 2026-11-02:
; drive sa H=128 net (197 400 B) ticho truncatol na 150 000 B a EM2 vracal
; garbage namiesto fallbacku).
NNUE2_BUFSIZE equ 530000
nnue2_buf:   resb NNUE2_BUFSIZE
nnue2_ready: resb 1
nnue2_avx2_ok: resb 1
; Scratch pre relu aktivacie v AVX2 path, max H=256 byte.
nnue2_relu_tmp: resb 256
; --- NNUE v3 (HalfKP) ---
; Net sa cely mmapuje (20 MB pre H=256); forward robi plny recompute
; (bez inkrementalneho acc — ~15k MACov/eval, lacnejsie nez classic).
nnue3_base:      resq 1
nnue3_size:      resq 1
nnue3_H:         resd 1
nnue3_shift_acc: resd 1
nnue3_shift_out: resd 1
nnue3_ready:     resb 1
; Perzistentny akumulator (E10/F2): acc[perspektiva 0/1][j] int32,
; perspektiva = strana, z ktorej pohladu su featury (0 = biela, 1 = cierna).
; nnue_acc_hash = position_hash pozicie, pre ktoru je acc platny
; (pokial sa nezhoduje, eval robi refresh; sluzi aj ako invalidacia
; pri FEN/init/UI tahoch, ktore menia board mimo make/unmake).
nnue_accum:     resd 2*NNUE2_MAXH
nnue_acc_valid: resb 1
nnue_acc_hash:  resq 1
; Lazy per-ply akumulator pre HalfKP v3 (E11 krok 3, SF dizajn):
; stack[ply] = 4 riadky [rola s/o][perspektiva 0/1] x H int32, stride
; NNUE3_MAXH (2048 B/riadok, 8192 B/ply). ply = undo_sp/UNDO_ENTRY_SIZE.
; Slot je platny, ak pstate[ply]=1 a pepoch[ply]=nnue3_epoch. make_move
; len oznaci child slot stale (1 store); delta sa aplikuje az pri evalu
; (walk od najblizsieho platneho predka, king tah v retazi = refresh;
; K3: ak je king tah posledny krok a nie je to branie/rosada, staci
; refresh perspektivy hybajuceho sa krala). Epoch bumpuju
; apply_move/fen/init — zmeny boardu mimo search make/unmake.
; Null move board nemeni -> sloty ostavaju platne.
align 64
nnue3_stack:   resd 64*4*NNUE3_MAXH
nnue3_pstate:  resb 64
nnue3_pepoch:  resq 64
nnue3_epoch:   resq 1
nnue3_kc:      resb 1              ; 1 = king_rel cache platna (v ramci ensure)
nnue3_krel:    resd 2              ; king_rel cache per perspektiva
; Fuzz verify rezim (K2): 1 = kazdy nnue3_eval overi acc bit-exakt
; recompute (nnue3_acc_check); pocitadla pre UCI acc3verify.
nnue3_verify:  resb 1
nnue3_vcount:  resq 1
nnue3_vfail:   resq 1

global nnue2_ready, nnue_acc_valid, nnue_acc_hash

section .data
nnue2_H:      dd 0
nnue2_shift1: dd 0
nnue2_shift2: dd 0

section .text
global nnue2_load, nnue2_eval
global nnue2_feature_idx, nnue2_refresh
global nnue2_halfkp_idx, nnue2_halfkp_collect
global nnue2_move_delta, nnue2_move_delta_inv
global nnue2_fwd, nnue2_avx2_probe
global nnue3_load, nnue3_eval, nnue3_ready
global nnue3_acc_check, nnue3_epoch, nnue3_pstate
global nnue3_verify, nnue3_vcount, nnue3_vfail
extern board, side, position_hash, promo_pieces, moved_piece, captured_piece
extern undo_sp, undo_stack

; ============================================================
; nnue2_load - nacita net v2 do buffra
; Vstup: rdi = cesta ; Vystup: eax = 0 OK, 1 chyba
; ============================================================
nnue2_load:
    push rbx
    push r12
    mov rax, SYS_OPEN
    xor esi, esi
    xor edx, edx
    syscall
    test rax, rax
    js .fail
    mov r12, rax
    mov rax, SYS_READ
    mov rdi, r12
    lea rsi, [nnue2_buf]
    mov rdx, NNUE2_BUFSIZE
    syscall
    mov rbx, rax                 ; nacitane
    mov rax, SYS_CLOSE
    mov rdi, r12
    syscall
    cmp rbx, 20                  ; minimalne hlavicka
    jl .fail
    cmp dword [nnue2_buf], NNUE_MAGIC
    jne .fail
    cmp dword [nnue2_buf + 4], 2
    jne .fail
    mov eax, dword [nnue2_buf + 8]
    mov [nnue2_H], eax
    ; validacia velkosti voci H: expected = 24 + 1542*H
    ; (W1 768*H i16 = 1536H, b1 4H int32, W2 2H i16). Prilis maly subor =
    ; truncatovany/corruptny net.
    test eax, eax
    jz .fail
    cmp eax, 256                 ; relu_tmp/acc limit
    ja .fail
    imul eax, eax, 1542
    add eax, 24
    cmp rbx, rax
    jl .fail
    mov eax, dword [nnue2_buf + 12]
    mov [nnue2_shift1], eax
    mov eax, dword [nnue2_buf + 16]
    mov [nnue2_shift2], eax
    call nnue2_avx2_probe
    mov byte [nnue2_ready], 1
    xor eax, eax
    pop r12
    pop rbx
    ret
.fail:
    mov eax, 1
    pop r12
    pop rbx
    ret

; ============================================================
; nnue3_load - nacita net v3 (HalfKP) cez mmap
; Format (nnue_train3_halfkp.export_v3): 8x u32
;   [magic, ver=3, arch, flags, F, H, shift_acc, shift_out],
;   potom b1s[H] i16, b1o[H] i16, W1s[F*H] i8, W1o[F*H] i8,
;   b2 i32, W2s[H] i16, W2o[H] i16.
; Velkost = 36 + 8H + 2*F*H  (H=256, F=40960 -> 20 973 604 B)
; Vstup:  rdi = cesta
; Vystup: eax = 0 OK, 1 chyba alebo nie je to v3 subor (v2/v1 zostavaju
;         na nnue2_load/nnue_load; kazdy loader si overi verziu sám)
; ============================================================
nnue3_load:
    push rbx
    push r12
    push r13
    mov rbx, rdi                 ; cesta — munmap vetva nizsie clobbruje rdi
    ; re-load: uvolni stare mapovanie
    cmp byte [nnue3_ready], 1
    jne .open
    mov rax, SYS_MUNMAP
    mov rdi, [nnue3_base]
    mov rsi, [nnue3_size]
    syscall
    mov byte [nnue3_ready], 0
.open:
    mov rax, SYS_OPEN
    mov rdi, rbx                 ; cesta (rdi bolo prepisane v munmap vetve)
    xor esi, esi                 ; O_RDONLY
    xor edx, edx
    syscall
    test rax, rax
    js .fail
    mov r12, rax                 ; fd
    ; hlavicka 32 B do stacku
    sub rsp, 40
    mov rax, SYS_READ
    mov rdi, r12
    mov rsi, rsp
    mov rdx, 32
    syscall
    cmp rax, 32
    jne .fail_stack
    cmp dword [rsp], NNUE_MAGIC
    jne .fail_stack
    cmp dword [rsp + 4], 3       ; verzia 3 = HalfKP
    jne .fail_stack
    cmp dword [rsp + 16], NNUE3_F
    jne .fail_stack
    mov r13d, dword [rsp + 20]   ; H
    test r13d, r13d
    jz .fail_stack
    cmp r13d, NNUE3_MAXH
    ja .fail_stack
    ; ocakavana velkost = 36 + 8H + 2*F*H = 36 + 81928*H
    mov rax, r13
    imul rax, rax, 81928
    add rax, 36
    mov rbx, rax                 ; expected
    mov rax, SYS_LSEEK
    mov rdi, r12
    xor esi, esi
    mov edx, 2                   ; SEEK_END
    syscall
    test rax, rax
    js .fail_stack
    cmp rax, rbx
    jne .fail_stack              ; nesedí velkost = corruptny net
    ; mmap celeho suboru
    mov rax, SYS_MMAP
    xor edi, edi
    mov rsi, rbx
    mov edx, PROT_READ
    mov r10d, MAP_PRIVATE
    mov r8, r12
    xor r9d, r9d
    syscall
    test rax, rax
    js .fail_stack
    mov [nnue3_base], rax
    mov [nnue3_size], rbx
    mov [nnue3_H], r13d
    mov eax, dword [rsp + 24]
    mov [nnue3_shift_acc], eax
    mov eax, dword [rsp + 28]
    mov [nnue3_shift_out], eax
    add rsp, 40
    mov rax, SYS_CLOSE
    mov rdi, r12
    syscall
    mov byte [nnue3_ready], 1
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret
.fail_stack:
    add rsp, 40
    mov rax, SYS_CLOSE
    mov rdi, r12
    syscall
.fail:
    mov eax, 1
    pop r13
    pop r12
    pop rbx
    ret

; ============================================================
; nnue3_eval - forward pass HalfKP siete (E11 krok 3: lazy per-ply acc)
; nnue3_ensure zabezpeci platny akumulator pre aktualny ply (walk od
; predka + delta, pripadne full refresh) a vrati base 4-riadkoveho bloku.
; Vystup: eax = skore z pohladu strany na tahu (STM).
; ============================================================
nnue3_eval:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    call nnue3_ensure
    mov rbp, rax                 ; base 4-riadkoveho bloku pre aktualny ply
    ; fuzz verify rezim: over acc bit-exakt nezavislym recompute
    cmp byte [nnue3_verify], 0
    je .have_acc
    call nnue3_acc_check         ; rbp nemení (callee-saved mimo neho)
    inc qword [nnue3_vcount]
    test eax, eax
    jz .have_acc
    inc qword [nnue3_vfail]
.have_acc:
    ; r13d = H, r14 = base, r12 = F*H (bajty), rbx = total
    mov r13d, [nnue3_H]
    mov r14, [nnue3_base]
    mov eax, NNUE3_F
    mov r12, rax
    imul r12, r13                ; F*H (i8 riadky, bajty)
    ; total = b2 = *(base + 32 + 4H + 2*(F*H))
    mov rax, r13
    shl rax, 2                   ; 4H
    lea r15, [r14 + 32]
    add r15, rax
    add r15, r12
    add r15, r12                 ; &b2
    mov ebx, dword [r15]
    ; ---- vystupna faza S: acc_s = slot[rola s][persp=side] ----
    movzx eax, byte [side]
    shl eax, 11                  ; *2048
    lea rdi, [rbp]
    add rdi, rax                 ; acc_s riadok
    ; W2s = b2 + 4
    mov rax, r13
    shl rax, 2
    lea r15, [r14 + 32]
    add r15, rax
    add r15, r12
    add r15, r12
    add r15, 4                   ; &W2s
    mov ecx, [nnue3_shift_acc]
    ; K6: SSE4.1 vystupna faza — 8 prvkov naraz; rovnaka celociselna
    ; aritmetika (psrad = sar, clip 0..255, pmaddwd suma parov mod 2^32)
    movd xmm6, ecx               ; shift count
    pxor xmm7, xmm7              ; 0 (clip dolna hranica)
    mov eax, 255
    movd xmm8, eax
    pshufd xmm8, xmm8, 0         ; 255 (clip horna hranica)
    pxor xmm5, xmm5              ; akumulator 4x i32
    xor edx, edx
.out_s:
    mov eax, r13d
    sub eax, edx
    cmp eax, 8
    jl .out_s_t
    movdqu xmm0, [rdi + rdx*4]
    movdqu xmm1, [rdi + rdx*4 + 16]
    psrad xmm0, xmm6
    psrad xmm1, xmm6
    pmaxsd xmm0, xmm7
    pmaxsd xmm1, xmm7
    pminsd xmm0, xmm8
    pminsd xmm1, xmm8
    packssdw xmm0, xmm1          ; 8 x i16 (hodnoty 0..255)
    movdqu xmm2, [r15 + rdx*2]   ; W2s 8 x i16
    pmaddwd xmm2, xmm0
    paddd xmm5, xmm2
    add edx, 8
    jmp .out_s
.out_s_t:                        ; scalar zvysok (H % 8)
    cmp edx, r13d
    jae .out_s_h
    mov eax, dword [rdi + rdx*4]
    sar eax, cl
    jns .s_hi
    xor eax, eax
.s_hi:
    cmp eax, 255
    jle .s_mul
    mov eax, 255
.s_mul:
    movsx r8d, word [r15 + rdx*2]
    imul eax, r8d
    add ebx, eax
    inc edx
    jmp .out_s_t
.out_s_h:                        ; horizontálny súčet akumulátora
    movdqa xmm0, xmm5
    pshufd xmm1, xmm0, 0x4E
    paddd xmm0, xmm1
    pshufd xmm1, xmm0, 0xB1
    paddd xmm0, xmm1
    movd eax, xmm0
    add ebx, eax
    ; ---- vystupna faza O: acc_o = slot[rola o][persp=1-side] ----
.phase_o:
    movzx eax, byte [side]
    xor eax, 1
    shl eax, 11
    lea rdi, [rbp]
    add rdi, rax
    add rdi, 4096                ; rola o = +4096
    ; W2o = W2s + 2H
    mov rax, r13
    shl rax, 1
    add r15, rax                 ; &W2o
    pxor xmm5, xmm5
    xor edx, edx
.out_o:
    mov eax, r13d
    sub eax, edx
    cmp eax, 8
    jl .out_o_t
    movdqu xmm0, [rdi + rdx*4]
    movdqu xmm1, [rdi + rdx*4 + 16]
    psrad xmm0, xmm6
    psrad xmm1, xmm6
    pmaxsd xmm0, xmm7
    pmaxsd xmm1, xmm7
    pminsd xmm0, xmm8
    pminsd xmm1, xmm8
    packssdw xmm0, xmm1
    movdqu xmm2, [r15 + rdx*2]   ; W2o 8 x i16
    pmaddwd xmm2, xmm0
    paddd xmm5, xmm2
    add edx, 8
    jmp .out_o
.out_o_t:                        ; scalar zvysok (H % 8)
    cmp edx, r13d
    jae .out_o_h
    mov eax, dword [rdi + rdx*4]
    sar eax, cl
    jns .o_hi
    xor eax, eax
.o_hi:
    cmp eax, 255
    jle .o_mul
    mov eax, 255
.o_mul:
    movsx r8d, word [r15 + rdx*2]
    imul eax, r8d
    add ebx, eax
    inc edx
    jmp .out_o_t
.out_o_h:
    movdqa xmm0, xmm5
    pshufd xmm1, xmm0, 0x4E
    paddd xmm0, xmm1
    pshufd xmm1, xmm0, 0xB1
    paddd xmm0, xmm1
    movd eax, xmm0
    add ebx, eax
.done:
    mov ecx, [nnue3_shift_out]
    mov eax, ebx
    sar eax, cl
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; ============================================================
; nnue3_refresh_to - plny recompute vsetkych 4 riadkov do dest bloku
; (rola s/o x perspektiva 0/1) z board[64].
; Riadok (s,p) = b1s + sum W1s[idx(persp=p)],
; riadok (o,p) = b1o + sum W1o[idx(persp=p)].
; Vstup: rdi = dest (4 riadky x NNUE3_MAXH dword, stride 2048 B)
; ============================================================
nnue3_refresh_to:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 256                 ; idx buffer
    mov rbp, rdi                 ; dest base
    mov r13d, [nnue3_H]
    mov r14, [nnue3_base]
    mov eax, NNUE3_F
    mov r12, rax
    imul r12, r13                ; F*H bajtov
    ; W1s base = base + 32 + 4H
    mov rax, r13
    shl rax, 2
    lea rbx, [r14 + 32]
    add rbx, rax                 ; rbx = W1s
    ; ---- perspektiva 0 ----
    xor edx, edx
    mov rdi, rsp
    call nnue2_halfkp_collect
    mov r15d, eax                ; count
    ; riadok (s,0) = dest + 0
    mov rdi, rbp
    lea rsi, [r14 + 32]          ; b1s
    mov r8, rbx                  ; W1s
    mov r9d, r15d
    mov r10, rsp
    call nnue3_fill_row
    ; riadok (o,0) = dest + 4096
    lea rdi, [rbp + 4096]
    mov rax, r13
    shl rax, 1
    lea rsi, [r14 + 32]
    add rsi, rax                 ; b1o
    lea r8, [rbx + r12]          ; W1o
    mov r9d, r15d
    mov r10, rsp
    call nnue3_fill_row
    ; ---- perspektiva 1 ----
    mov edx, 1
    mov rdi, rsp
    call nnue2_halfkp_collect
    mov r15d, eax
    ; riadok (s,1) = dest + 2048
    lea rdi, [rbp + 2048]
    lea rsi, [r14 + 32]          ; b1s
    mov r8, rbx                  ; W1s
    mov r9d, r15d
    mov r10, rsp
    call nnue3_fill_row
    ; riadok (o,1) = dest + 2048 + 4096
    lea rdi, [rbp + 2048 + 4096]
    mov rax, r13
    shl rax, 1
    lea rsi, [r14 + 32]
    add rsi, rax                 ; b1o
    lea r8, [rbx + r12]          ; W1o
    mov r9d, r15d
    mov r10, rsp
    call nnue3_fill_row
    add rsp, 256
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ============================================================
; nnue3_refresh_persp - recompute 2 riadkov JEDNEJ perspektivy
; (rola s aj o) do dest bloku z board[64].
; Vstup: rdi = dest (4 riadky x NNUE3_MAXH dword), edx = perspektiva (0/1)
; ============================================================
nnue3_refresh_persp:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 264                 ; idx buffer + persp slot
    mov rbp, rdi                 ; dest base
    mov [rsp + 256], edx         ; perspektiva
    mov r13d, [nnue3_H]
    mov r14, [nnue3_base]
    mov eax, NNUE3_F
    mov r12, rax
    imul r12, r13                ; F*H bajtov
    ; W1s base = base + 32 + 4H
    mov rax, r13
    shl rax, 2
    lea rbx, [r14 + 32]
    add rbx, rax                 ; rbx = W1s
    ; zozbieraj idx danej perspektivy
    mov edx, [rsp + 256]
    mov rdi, rsp
    call nnue2_halfkp_collect
    mov r15d, eax                ; count
    ; riadok (s,p) = dest + p*2048
    mov eax, [rsp + 256]
    shl eax, 11
    lea rdi, [rbp + rax]
    lea rsi, [r14 + 32]          ; b1s
    mov r8, rbx                  ; W1s
    mov r9d, r15d
    mov r10, rsp
    call nnue3_fill_row
    ; riadok (o,p) = dest + 4096 + p*2048
    mov eax, [rsp + 256]
    shl eax, 11
    lea rdi, [rbp + rax + 4096]
    mov rax, r13
    shl rax, 1
    lea rsi, [r14 + 32]
    add rsi, rax                 ; b1o
    lea r8, [rbx + r12]          ; W1o
    mov r9d, r15d
    mov r10, rsp
    call nnue3_fill_row
    add rsp, 264
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ============================================================
; nnue3_fill_row - naplni jeden acc riadok: bias + sum W1[idx] riadkov
; Vstup: rdi = dest (H dword), rsi = bias i16[H], r8 = W1 base (i8),
;        r9d = count, r10 = idx buffer, r13d = H
; Clobbers: rax, rcx, rdx, rsi, rdi, r11
; ============================================================
nnue3_fill_row:
    mov r11, rdi                 ; dest base
    xor edx, edx                 ; i
    ; bias: SSE4.1, 4 prvky/iter (pmovsxwd i16 -> i32, dest slot je 16B align)
    xor ecx, ecx
.bias8:
    mov eax, r13d
    sub eax, ecx
    cmp eax, 8
    jl .bias4
    pmovsxwd xmm0, [rsi + rcx*2]
    pmovsxwd xmm1, [rsi + rcx*2 + 8]
    movdqa [rdi + rcx*4], xmm0
    movdqa [rdi + rcx*4 + 16], xmm1
    add ecx, 8
    jmp .bias8
.bias4:
    cmp eax, 4
    jl .bias_t
    pmovsxwd xmm0, [rsi + rcx*2]
    movdqa [rdi + rcx*4], xmm0
    add ecx, 4
    jmp .bias8
.bias_t:
    cmp ecx, r13d
    jae .rows
    movsx eax, word [rsi + rcx*2]
    mov [rdi + rcx*4], eax
    inc ecx
    jmp .bias_t
.rows:
    cmp edx, r9d
    jae .done
    mov eax, dword [r10 + rdx*4]
    imul rax, r13                ; idx*H
    lea rsi, [r8 + rax]
    xor ecx, ecx
.mac8:
    mov eax, r13d
    sub eax, ecx
    cmp eax, 8
    jl .mac4
    pmovsxbd xmm0, [rsi + rcx]
    pmovsxbd xmm1, [rsi + rcx + 4]
    paddd xmm0, [r11 + rcx*4]
    paddd xmm1, [r11 + rcx*4 + 16]
    movdqa [r11 + rcx*4], xmm0
    movdqa [r11 + rcx*4 + 16], xmm1
    add ecx, 8
    jmp .mac8
.mac4:
    cmp eax, 4
    jl .mac_t
    pmovsxbd xmm0, [rsi + rcx]
    paddd xmm0, [r11 + rcx*4]
    movdqa [r11 + rcx*4], xmm0
    add ecx, 4
    jmp .mac8
.mac_t:
    cmp ecx, r13d
    jae .mac_done
    movsx eax, byte [rsi + rcx]
    add dword [r11 + rcx*4], eax
    inc ecx
    jmp .mac_t
.mac_done:
    inc edx
    jmp .rows
.done:
    ret

; ============================================================
; nnue3_king_rel_scan - king_rel danej perspektivy (po xor 56 pre
; ciernu), 255 ak kral nenajdeny. Plny scan boardu; nnue3_ensure si
; vysledky cache-uje do nnue3_krel (v delte retazi su kralovia statici,
; lebo king tah = refresh).
; Vstup: edx = perspektiva (0/1); Vystup: eax = king_rel
; Clobbers: rcx, r10, r11
; ============================================================
nnue3_king_rel_scan:
    lea r11, [board]
    mov ecx, 255
    xor r10d, r10d
.find:
    cmp r10d, 64
    jae .done
    movzx eax, byte [r11 + r10]
    test eax, eax
    jz .next
    mov ecx, eax
    and ecx, PIECE_MASK
    cmp ecx, KING
    jne .next2
    mov ecx, eax
    and ecx, COLOR_MASK
    shr ecx, 3
    cmp ecx, edx
    jne .next2
    mov ecx, r10d
    jmp .done
.next2:
    mov ecx, 255
.next:
    inc r10d
    jmp .find
.done:
    cmp ecx, 255
    je .invalid
    test edx, edx
    jz .rel_ok
    xor ecx, 56
.rel_ok:
    mov eax, ecx
    ret
.invalid:
    mov eax, 255
    ret

; ============================================================
; nnue3_walk_step - K4: fused krok walku: dst 4 riadky = src riadky
; + delty undo zaznamu v JEDNOM prechode (ziadna medzikopia slotu).
; Vstup: rdi = undo entry, rsi = src slot base, rdx = dst slot base
; Predpoklady: moved != KING (ensure filtruje refresh pripady),
; king_rel cache platna (kc=1; v retazi sa kral nemoze hybat).
; ============================================================
nnue3_walk_step:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 104
    ; lokalne: 0 from, 4 to, 8 flags, 12 moved, 16 added, 20 captured,
    ; 24 idx_add[2], 32 idx_sub[2], 40 idx_cap[2], 48 src, 56 dst,
    ; 68 F*H, 72/84 per-p delta offsety (add/sub/cap, 12B per p)
    mov [rsp + 48], rsi
    mov [rsp + 56], rdx
    movzx eax, byte [rdi + 0]
    mov [rsp + 0], eax           ; from
    movzx eax, byte [rdi + 1]
    mov [rsp + 4], eax           ; to
    movzx eax, byte [rdi + 2]
    mov [rsp + 8], eax           ; flags
    movzx eax, byte [rdi + 3]
    mov [rsp + 12], eax          ; moved
    movzx eax, byte [rdi + 4]
    mov [rsp + 20], eax          ; captured
    ; added = promo ? promo_pieces[flags] | farba : moved
    mov ecx, [rsp + 8]
    mov eax, [rsp + 12]
    cmp ecx, FLAG_PROMO_Q
    jb .ws_np
    cmp ecx, FLAG_PROMO_N
    ja .ws_np
    lea rdx, [promo_pieces]
    movzx eax, byte [rdx + rcx]
    mov ecx, [rsp + 12]
    and ecx, COLOR_MASK
    or eax, ecx
.ws_np:
    mov [rsp + 16], eax          ; added
    ; --- idx delty pre obe perspektivy ---
    xor ebp, ebp                 ; p = 0,1
.ws_idx_loop:
    cmp ebp, 2
    jae .ws_prep
    ; idx_add = idx(to, added, p)
    lea rax, [nnue3_krel]
    mov r8d, [rax + rbp*4]
    mov eax, [rsp + 4]
    mov ecx, [rsp + 16]
    mov edx, ebp
    call nnue2_halfkp_idx
    mov [rsp + 24 + rbp*4], eax
    ; idx_sub = idx(from, moved, p)
    lea rax, [nnue3_krel]
    mov r8d, [rax + rbp*4]
    mov eax, [rsp + 0]
    mov ecx, [rsp + 12]
    mov edx, ebp
    call nnue2_halfkp_idx
    mov [rsp + 32 + rbp*4], eax
    ; idx_cap = captured ? idx(capsq, captured, p) : -1
    mov dword [rsp + 40 + rbp*4], -1
    mov ecx, [rsp + 20]
    test ecx, ecx
    jz .ws_idx_next
    mov eax, [rsp + 4]           ; capsq = to (EP: to -+8 podla farby)
    cmp dword [rsp + 8], FLAG_ENPASSANT
    jne .ws_capsq
    test dword [rsp + 12], COLOR_MASK
    jnz .ws_ep_b
    sub eax, 8
    jmp .ws_capsq
.ws_ep_b:
    add eax, 8
.ws_capsq:
    lea rdx, [nnue3_krel]
    mov r8d, [rdx + rbp*4]
    mov edx, ebp
    call nnue2_halfkp_idx
    mov [rsp + 40 + rbp*4], eax
.ws_idx_next:
    inc ebp
    jmp .ws_idx_loop
.ws_prep:
    mov r13d, [nnue3_H]          ; H v registri, nie v [rsp+64] kazdu iter
    mov ecx, r13d
    shl ecx, 2
    mov r14, [nnue3_base]
    lea r15, [r14 + 32]
    add r15, rcx                 ; r15 = W1s
    mov eax, NNUE3_F
    imul eax, r13d
    mov [rsp + 68], eax          ; F*H
    ; --- per-predpocet delta offsetov (idx * H) pre obe perspektivy ---
    ; layout: [rsp+72+p*12] = add_off, +4 = sub_off, +8 = cap_off (-1 = none)
    xor ebp, ebp
.ws_off_loop:
    cmp ebp, 2
    jae .ws_rows
    lea rdx, [rbp + rbp*2]       ; p*3 (12B polozky)
    mov ecx, [rsp + 24 + rbp*4]
    imul ecx, r13d
    mov [rsp + 72 + rdx*4], ecx
    mov ecx, [rsp + 32 + rbp*4]
    imul ecx, r13d
    mov [rsp + 76 + rdx*4], ecx
    mov ecx, [rsp + 40 + rbp*4]
    test ecx, ecx
    js .ws_cap_neg
    imul ecx, r13d
.ws_cap_neg:
    mov [rsp + 80 + rdx*4], ecx
    inc ebp
    jmp .ws_off_loop
    ; --- 4 riadky: dst = src + W1[add] - W1[sub] (- W1[cap]) ---
.ws_rows:
    xor ebx, ebx                 ; row 0..3
.ws_row_loop:
    cmp ebx, 4
    jae .ws_done
    mov eax, ebx
    and eax, 1                   ; p = row & 1
    mov edx, ebx
    shr edx, 1                   ; rola = row >> 1
    ; W1 roly = W1s + rola*F*H
    mov ecx, [rsp + 68]
    imul ecx, edx
    lea rbp, [r15 + rcx]
    ; delta riadky z predpocitanych offsetov
    lea rdx, [rax + rax*2]       ; p*3
    mov ecx, [rsp + 72 + rdx*4]
    lea r9, [rbp + rcx]          ; add riadok
    mov ecx, [rsp + 76 + rdx*4]
    lea r10, [rbp + rcx]         ; sub riadok
    xor r11d, r11d
    mov ecx, [rsp + 80 + rdx*4]
    test ecx, ecx
    js .ws_nocap
    lea r11, [rbp + rcx]         ; cap riadok
.ws_nocap:
    ; offset riadku v slote: p*2048 + rola*4096
    mov ecx, eax
    shl ecx, 11
    mov edx, ebx
    shr edx, 1
    shl edx, 12
    add ecx, edx
    mov rsi, [rsp + 48]
    add rsi, rcx                 ; src riadok (16B align: slot align 64)
    mov rdi, [rsp + 56]
    add rdi, rcx                 ; dst riadok
    xor ecx, ecx
    test r11, r11                ; 64-bit test! (32-bit by testoval bit 31 ptr)
    jz .ws_l0
.ws_l1:                          ; s cap: dst = src + add - sub - cap
    mov eax, r13d
    sub eax, ecx
    cmp eax, 8
    jl .ws_l1q
    ; 2 xmm bloky naraz = 8 prvkov na jednu kontrolu slucky
    movdqa xmm0, [rsi + rcx*4]
    movdqa xmm2, [rsi + rcx*4 + 16]
    pmovsxbd xmm1, [r9 + rcx]
    paddd xmm0, xmm1
    pmovsxbd xmm1, [r9 + rcx + 4]
    paddd xmm2, xmm1
    pmovsxbd xmm1, [r10 + rcx]
    psubd xmm0, xmm1
    pmovsxbd xmm1, [r10 + rcx + 4]
    psubd xmm2, xmm1
    pmovsxbd xmm1, [r11 + rcx]
    psubd xmm0, xmm1
    pmovsxbd xmm1, [r11 + rcx + 4]
    psubd xmm2, xmm1
    movdqa [rdi + rcx*4], xmm0
    movdqa [rdi + rcx*4 + 16], xmm2
    add ecx, 8
    jmp .ws_l1
.ws_l1q:                         ; 4-prvkovy blok
    cmp eax, 4
    jl .ws_l1t
    movdqa xmm0, [rsi + rcx*4]
    pmovsxbd xmm1, [r9 + rcx]
    paddd xmm0, xmm1
    pmovsxbd xmm1, [r10 + rcx]
    psubd xmm0, xmm1
    pmovsxbd xmm1, [r11 + rcx]
    psubd xmm0, xmm1
    movdqa [rdi + rcx*4], xmm0
    add ecx, 4
    jmp .ws_l1
.ws_l1t:                         ; scalar zvysok (H % 4)
    cmp ecx, r13d
    jae .ws_row_next
    mov eax, [rsi + rcx*4]
    movsx edx, byte [r9 + rcx]
    add eax, edx
    movsx edx, byte [r10 + rcx]
    sub eax, edx
    movsx edx, byte [r11 + rcx]
    sub eax, edx
    mov [rdi + rcx*4], eax
    inc ecx
    jmp .ws_l1t
.ws_l0:                          ; bez cap
    mov eax, r13d
    sub eax, ecx
    cmp eax, 8
    jl .ws_l0q
    movdqa xmm0, [rsi + rcx*4]
    movdqa xmm2, [rsi + rcx*4 + 16]
    pmovsxbd xmm1, [r9 + rcx]
    paddd xmm0, xmm1
    pmovsxbd xmm1, [r9 + rcx + 4]
    paddd xmm2, xmm1
    pmovsxbd xmm1, [r10 + rcx]
    psubd xmm0, xmm1
    pmovsxbd xmm1, [r10 + rcx + 4]
    psubd xmm2, xmm1
    movdqa [rdi + rcx*4], xmm0
    movdqa [rdi + rcx*4 + 16], xmm2
    add ecx, 8
    jmp .ws_l0
.ws_l0q:
    cmp eax, 4
    jl .ws_l0t
    movdqa xmm0, [rsi + rcx*4]
    pmovsxbd xmm1, [r9 + rcx]
    paddd xmm0, xmm1
    pmovsxbd xmm1, [r10 + rcx]
    psubd xmm0, xmm1
    movdqa [rdi + rcx*4], xmm0
    add ecx, 4
    jmp .ws_l0
.ws_l0t:                         ; scalar zvysok
    cmp ecx, r13d
    jae .ws_row_next
    mov eax, [rsi + rcx*4]
    movsx edx, byte [r9 + rcx]
    add eax, edx
    movsx edx, byte [r10 + rcx]
    sub eax, edx
    mov [rdi + rcx*4], eax
    inc ecx
    jmp .ws_l0t
.ws_row_next:
    inc ebx
    jmp .ws_row_loop
.ws_done:
    add rsp, 104
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ============================================================
; nnue3_ensure - lazy per-ply akumulator: zabezpeci platny 4-riadkovy
; blok pre aktualny ply (undo_sp/256). Ak slot nie je platny, najde
; najblizsieho platneho predka a postupne aplikuje delty tahov z undo
; zaznamov (fused walk: dst = src + delty v jednom prechode, SSE4.1).
; King tah ako posledny krok retaze = refresh len perspektivy krala
; (K3), inak plny refresh aktualnej pozicie.
; Vystup: rax = base bloku pre aktualny ply.
; ============================================================
nnue3_ensure:
    push rbx
    push r12
    push r13
    push r14
    push r15
    ; p = undo_sp/256, clamp 63
    mov rbx, [undo_sp]
    shr rbx, 4
    cmp rbx, 63
    jbe .p_ok
    mov rbx, 63
.p_ok:
    ; r12 = slot p base = nnue3_stack + p*8192
    mov r12, rbx
    shl r12, 13
    lea rax, [nnue3_stack]
    add r12, rax
    ; platnost: pstate[p]==1 && pepoch[p]==epoch
    lea rax, [nnue3_pstate]
    cmp byte [rax + rbx], 1
    jne .find_anc
    mov rax, [nnue3_epoch]
    lea rcx, [nnue3_pepoch]
    cmp [rcx + rbx*8], rax
    je .ready
.find_anc:
    ; king_rel cache pre delty (kralovia su v retazi statici — king tah
    ; konci retaz refreshom)
    xor edx, edx
    call nnue3_king_rel_scan
    mov [nnue3_krel], eax
    mov edx, 1
    call nnue3_king_rel_scan
    mov [nnue3_krel + 4], eax
    mov byte [nnue3_kc], 1
    ; najdi najblizsieho platneho predka q < p
    mov r13, rbx
.anc_loop:
    dec r13
    js .refresh_cur              ; ziaden predok -> full refresh
    lea rax, [nnue3_pstate]
    cmp byte [rax + r13], 1
    jne .anc_loop
    mov rax, [nnue3_epoch]
    lea rcx, [nnue3_pepoch]
    cmp [rcx + r13*8], rax
    jne .anc_loop
    ; walk k = q+1 .. p: copy slot k-1 -> k, aplikuj deltu entry k-1
.walk:
    cmp r13, rbx
    jae .mark
    ; entry k-1 (index r13): king tah -> refresh aktualnej pozicie
    mov rax, r13
    shl rax, 4
    lea r14, [undo_stack]
    add r14, rax                 ; r14 = undo entry
    movzx eax, byte [r14 + 3]    ; moved_piece
    and eax, PIECE_MASK
    cmp eax, KING
    je .king_step
    ; K4: fused krok — dst riadky = src riadky + delty v jednom prechode
    mov rax, r13
    shl rax, 13
    lea r15, [nnue3_stack]
    add r15, rax                 ; r15 = src slot base
    mov rdi, r14                 ; undo entry
    mov rsi, r15
    lea rdx, [r15 + 8192]        ; dst slot
    call nnue3_walk_step
    inc r13
    jmp .walk
.king_step:
    ; K3: king tah ako POSLEDNY krok retaze -> staci refresh perspektivy
    ; hybajuceho sa krala; druha perspektiva sa zmenila len pri brani.
    ; (HalfKP: kral nie je feature, len bucket -> cudzia perspektiva bez
    ; zmeny feature pri nebranom king tahu.)
    mov rax, r13
    inc rax
    cmp rax, rbx
    jne .refresh_cur             ; za king tahom pokracuje retaz -> full refresh
    cmp byte [r14 + 4], 0        ; captured != 0 -> druha persp. strata figury
    jne .refresh_cur
    cmp byte [r14 + 2], FLAG_CASTLE ; rosada hybe aj vezou (feature v oboch persp.)
    je .refresh_cur
    movzx edx, byte [r14 + 3]
    and edx, COLOR_MASK
    shr edx, 3                   ; edx = p (perspektiva hybajuceho sa krala)
    mov r8d, edx
    xor r8d, 1                   ; r8d = o (druha perspektiva, copy z parenta)
    ; copy riadok (s,o): offset o*2048 z parent slotu r13 do slotu p
    mov rax, r13
    shl rax, 13
    lea rsi, [nnue3_stack]
    add rsi, rax                 ; rsi = parent slot base
    mov eax, r8d
    shl eax, 11                  ; o*2048
    lea rdi, [r12 + rax]
    add rsi, rax
    mov ecx, [nnue3_H]
    rep movsd
    ; copy riadok (o,o): offset 4096 + o*2048
    mov rax, r13
    shl rax, 13
    lea rsi, [nnue3_stack]
    add rsi, rax
    mov eax, r8d
    shl eax, 11
    add rsi, rax
    add rsi, 4096
    lea rdi, [r12 + rax + 4096]
    mov ecx, [nnue3_H]
    rep movsd
    ; refresh perspektivy p z boardu (aktualna pozicia = child slotu)
    mov rdi, r12
    call nnue3_refresh_persp
    jmp .mark
.refresh_cur:
    mov rdi, r12
    call nnue3_refresh_to
.mark:
    lea rax, [nnue3_pstate]
    mov byte [rax + rbx], 1
    mov rax, [nnue3_epoch]
    lea rcx, [nnue3_pepoch]
    mov [rcx + rbx*8], rax
.ready:
    mov rax, r12
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ============================================================
; nnue3_acc_check - E11 debug hook: bit-exakt porovnanie lazy per-ply
; slotu (po nnue3_ensure) s nezavislym recompute z boardu. Overuje
; presne tie 2 riadky, ktore nnue3_eval cita pre AKTUALNU stranu na tahu:
;   (rola s, persp=side)  = b1s + sum W1s[idx(persp=side)]
;   (rola o, persp=1-side) = b1o + sum W1o[idx(persp=1-side)]
; Vystup: eax = 0 ak zhoda, inak 1 (edx = rola 0/1, ecx = index j).
; ============================================================
nnue3_acc_check:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 2048 + 256
    call nnue3_ensure
    mov rbx, rax                 ; slot base
    mov r13d, [nnue3_H]
    mov r14, [nnue3_base]
    mov eax, NNUE3_F
    mov r12, rax
    imul r12, r13                ; F*H bajtov
    ; ---- rola s: perspektiva = side, b1s = base+32, W1s ----
    movzx edx, byte [side]
    mov rdi, rsp
    call nnue2_halfkp_collect
    mov r15d, eax
    lea rsi, [r14 + 32]
    lea rdi, [rsp + 256]
    mov ecx, r13d
.chk0_bias:
    movsx eax, word [rsi]
    mov dword [rdi], eax
    add rsi, 2
    add rdi, 4
    dec ecx
    jnz .chk0_bias
    xor r11d, r11d
.chk0_rows:
    cmp r11d, r15d
    jae .chk0_cmp
    mov eax, dword [rsp + r11*4]
    imul rax, r13
    lea rsi, [r14 + 32]
    mov rcx, r13
    shl rcx, 2
    add rsi, rcx
    add rsi, rax
    lea rdi, [rsp + 256]
    xor edx, edx
.chk0_mac:
    cmp edx, r13d
    jae .chk0_mac_done
    movsx eax, byte [rsi + rdx]
    add dword [rdi + rdx*4], eax
    inc edx
    jmp .chk0_mac
.chk0_mac_done:
    inc r11d
    jmp .chk0_rows
.chk0_cmp:
    ; riadok (rola s, persp=side) = slot + side*2048
    movzx eax, byte [side]
    shl eax, 11
    lea rsi, [rbx]
    add rsi, rax
    lea rdi, [rsp + 256]
    xor ecx, ecx
.chk0_loop:
    cmp ecx, r13d
    jae .chk_p1
    mov eax, dword [rdi + rcx*4]
    cmp eax, dword [rsi + rcx*4]
    jne .chk_fail0
    inc ecx
    jmp .chk0_loop
.chk_fail0:
    mov eax, 1
    xor edx, edx
    jmp .chk_ret
.chk_p1:
    ; ---- rola o: perspektiva = 1-side, b1o = base+32+2H, W1o ----
    movzx edx, byte [side]
    xor edx, 1
    mov rdi, rsp
    call nnue2_halfkp_collect
    mov r15d, eax
    mov rax, r13
    shl rax, 1
    lea rsi, [r14 + 32]
    add rsi, rax                 ; b1o
    lea rdi, [rsp + 256]
    mov ecx, r13d
.chk1_bias:
    movsx eax, word [rsi]
    mov dword [rdi], eax
    add rsi, 2
    add rdi, 4
    dec ecx
    jnz .chk1_bias
    xor r11d, r11d
.chk1_rows:
    cmp r11d, r15d
    jae .chk1_cmp
    mov eax, dword [rsp + r11*4]
    imul rax, r13
    mov rcx, r13
    shl rcx, 2
    lea rsi, [r14 + 32]
    add rsi, rcx
    add rsi, r12                 ; W1o
    add rsi, rax
    lea rdi, [rsp + 256]
    xor edx, edx
.chk1_mac:
    cmp edx, r13d
    jae .chk1_mac_done
    movsx eax, byte [rsi + rdx]
    add dword [rdi + rdx*4], eax
    inc edx
    jmp .chk1_mac
.chk1_mac_done:
    inc r11d
    jmp .chk1_rows
.chk1_cmp:
    ; riadok (rola o, persp=1-side) = slot + 4096 + (1-side)*2048
    movzx eax, byte [side]
    xor eax, 1
    shl eax, 11
    lea rsi, [rbx]
    add rsi, rax
    add rsi, 4096
    lea rdi, [rsp + 256]
    xor ecx, ecx
.chk1_loop:
    cmp ecx, r13d
    jae .chk_ok
    mov eax, dword [rdi + rcx*4]
    cmp eax, dword [rsi + rcx*4]
    jne .chk_fail1
    inc ecx
    jmp .chk1_loop
.chk_fail1:
    mov eax, 1
    mov edx, 1
    jmp .chk_ret
.chk_ok:
    xor eax, eax
.chk_ret:
    add rsp, 2048 + 256
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ============================================================
; nnue2_avx2_probe - zisti, ci je CPU AVX2-ready a ulozi flag
; Vystup:  [nnue2_avx2_ok] = 1/0
; ============================================================
nnue2_avx2_probe:
    mov byte [nnue2_avx2_ok], 0
    mov eax, 7
    xor ecx, ecx
    cpuid
    test ebx, 1 << 5             ; AVX2 bit in EBX (leaf 7 subleaf 0)
    jz .ret
    mov eax, 1
    cpuid
    test ecx, 1 << 27            ; OSXSAVE
    jz .ret
    xor ecx, ecx
    xgetbv
    and eax, 6
    cmp eax, 6
    jne .ret
    mov byte [nnue2_avx2_ok], 1
.ret:
    ret

; ============================================================
; nnue2_feature_idx - feature index jednej figurky
; Vstup:  eax = sq (0..63), ecx = piece bajt (typ|farba), edx = strana
;         perspektivy (0 biela / 1 cierna)
; Vystup: eax = idx 0..767
;   non-king: (own*5 + typ-1)*64 + rel_sq ; king: 640 + own*64 + rel_sq
;   own = (farba figury == perspektiva) ? 0 : 1
;   rel_sq = sq ^ 56 ak je perspektiva cierna
; Clobbers: rax, rcx, rdx, rsi (iba caller-saved)
; ============================================================
nnue2_feature_idx:
    mov esi, eax                 ; rel_sq = sq
    test edx, edx
    jz .fidx_rsq_ok
    xor esi, 56
.fidx_rsq_ok:
    mov eax, ecx
    and eax, COLOR_MASK
    shr eax, 3                   ; farba figury 0/1
    xor eax, edx                 ; own
    and ecx, PIECE_MASK          ; typ 1..6
    cmp ecx, KING
    je .fidx_king
    dec ecx                      ; typ-1 0..4
    imul eax, eax, 5
    add eax, ecx                 ; own*5 + typ-1
    shl eax, 6                   ; *64
    add eax, esi
    ret

.fidx_king:
    shl eax, 6                   ; own*64
    add eax, 640
    add eax, esi
    ret

; ============================================================
; nnue2_halfkp_idx - HalfKP index non-king figurky
; Vstup:  eax = sq (0..63), ecx = piece bajt (typ|farba),
;         edx = perspektiva farby (0 biela / 1 cierna), r8d = king_rel (0..63)
; Vystup: eax = idx 0..40959
; Formula: (((own*64 + king_rel)*5 + (typ-1))*64 + rel_sq)
;   own = (farba figury == perspektiva) ? 0 : 1
;   rel_sq = sq ^ 56 ak je perspektiva cierna
; Poznamka: caller zabezpeci non-king typ (P..Q).
; ============================================================
nnue2_halfkp_idx:
    mov esi, eax                 ; rel_sq = sq
    test edx, edx
    jz .hk_rsq_ok
    xor esi, 56
.hk_rsq_ok:
    mov eax, ecx
    and eax, COLOR_MASK
    shr eax, 3                   ; farba figury 0/1
    xor eax, edx                 ; own
    and ecx, PIECE_MASK          ; typ 1..6
    dec ecx                      ; typ-1 0..4 (caller filtruje K)
    shl eax, 6                   ; own*64
    add eax, r8d                 ; own*64 + king_rel
    imul eax, eax, 5
    add eax, ecx                 ; (...)*5 + typ-1
    shl eax, 6                   ; *64
    add eax, esi                 ; + rel_sq
    ret

; ============================================================
; nnue2_halfkp_collect - zozbiera a zoradi HalfKP idx pre perspektivu
; Vstup:  edx = perspektiva farby (0 biela / 1 cierna)
;         rdi = cielovy buffer (dword idx[64])
; Vystup: eax = count, ecx = king_rel (0..63), alebo 255 ak king nenajdeny
; Poznamka: pouziva ten isty indexovac ako inference/debug dump.
; ============================================================
nnue2_halfkp_collect:
    push rbx
    push r12
    push r13
    push r14
    mov r12d, edx                ; perspektiva farby
    mov r13, rdi                 ; idx buffer
    lea rbx, [board]

    ; najdi krala danej perspektivy
    mov ecx, 255                 ; king_rel default = invalid
    xor r10d, r10d               ; sq
.find_king:
    cmp r10d, 64
    jae .king_done
    movzx eax, byte [rbx + r10]
    test eax, eax
    jz .find_king_next
    mov edx, eax
    and edx, PIECE_MASK
    cmp edx, KING
    jne .find_king_next
    mov edx, eax
    and edx, COLOR_MASK
    shr edx, 3
    cmp edx, r12d
    jne .find_king_next
    mov ecx, r10d                ; absolutne sq krala danej perspektivy
    jmp .king_done
.find_king_next:
    inc r10d
    jmp .find_king

.king_done:
    cmp ecx, 255
    jne .have_king
    xor eax, eax
    jmp .ret

.have_king:
    test r12d, r12d
    jz .king_rel_ok
    xor ecx, 56
.king_rel_ok:
    mov r9d, ecx                 ; king_rel

    ; scan non-king figur a vypocet idx
    xor r14d, r14d               ; count
    xor r10d, r10d               ; sq
.scan_loop:
    cmp r10d, 64
    jae .sort
    movzx esi, byte [rbx + r10]
    test esi, esi
    jz .scan_next
    mov edx, esi
    and edx, PIECE_MASK
    cmp edx, PAWN
    jb .scan_next
    cmp edx, QUEEN
    ja .scan_next                ; preskoc KING
    mov eax, r10d
    mov ecx, esi
    mov edx, r12d
    mov r8d, r9d
    call nnue2_halfkp_idx
    mov [r13 + r14*4], eax
    inc r14d
.scan_next:
    inc r10d
    jmp .scan_loop

    ; insertion sort (n <= 30)
.sort:
    mov r8d, 1
.outer:
    cmp r8d, r14d
    jae .done
    mov r10d, r8d
.inner:
    test r10d, r10d
    jz .outer_next
    mov eax, [r13 + r10*4 - 4]
    mov edx, [r13 + r10*4]
    cmp eax, edx
    jle .outer_next
    mov [r13 + r10*4 - 4], edx
    mov [r13 + r10*4], eax
    dec r10d
    jmp .inner
.outer_next:
    inc r8d
    jmp .outer

.done:
    mov eax, r14d
    mov ecx, r9d
.ret:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
; ============================================================
; nnue2_acc_delta - delta akumulatora pre jednu perspektivu
; Vstup:  eax = added idx (-1 = ziaden), ecx = removed idx (-1 = ziaden),
;         edx = perspektiva (0/1)
;   acc[edx][j] += W1[added*H+j] - W1[removed*H+j], j = 0..H-1
; Clobbers: rax, rcx, rdx, rsi, rdi, r8-r11 (rbx zachovane)
; ============================================================
nnue2_acc_delta:
    push rbx
    mov r8d, [nnue2_H]           ; H
    mov r9d, edx
    shl r9d, 10                  ; persp * (MAXH*4)
    lea rdi, [nnue_accum]
    add rdi, r9                  ; acc riadok perspektivy
    mov r10d, r8d
    shl r10d, 2
    lea r11, [nnue2_buf + 20]
    add r11, r10                 ; W1 base
    ; vyber variantu este pred imul (eax/ecx sa prepisu)
    test eax, eax
    js .chk_rem
    test ecx, ecx
    js .only_add
    ; obidva: priprav oba riadky
    imul eax, r8d
    lea rsi, [r11 + rax*2]       ; W1 riadok added
    imul ecx, r8d
    lea r10, [r11 + rcx*2]       ; W1 riadok removed
    xor edx, edx
.loop_both:
    cmp edx, r8d
    jae .done
    movsx eax, word [rsi + rdx*2]
    movsx ebx, word [r10 + rdx*2]
    sub eax, ebx
    add [rdi + rdx*4], eax
    inc edx
    jmp .loop_both
.chk_rem:
    test ecx, ecx
    jns .only_rem
    jmp .done                    ; oba -1: nic
.only_add:
    imul eax, r8d
    lea rsi, [r11 + rax*2]
    xor edx, edx
.loop_add:
    cmp edx, r8d
    jae .done
    movsx eax, word [rsi + rdx*2]
    add [rdi + rdx*4], eax
    inc edx
    jmp .loop_add
.only_rem:
    imul ecx, r8d
    lea r10, [r11 + rcx*2]
    xor edx, edx
.loop_rem:
    cmp edx, r8d
    jae .done
    movsx eax, word [r10 + rdx*2]
    sub [rdi + rdx*4], eax
    inc edx
    jmp .loop_rem
.done:
    pop rbx
    ret

; ============================================================
; nnue2_delta_both - delta pary figuriek pre OBE perspektivy
; Vstup:  esi = from sq, edi = to sq, ecx = removed piece, r8d = added piece
;   acc[p] += W1[idx(to,added,p)] - W1[idx(from,removed,p)] pre p=0,1
; Clobbers: caller-saved + rbx (pushuje si)
; ============================================================
nnue2_delta_both:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8                   ; [rsp] = docasny idx
    mov r12d, esi                ; from
    mov r13d, edi                ; to
    mov r14d, ecx                ; removed piece
    mov ebx, r8d                 ; added piece
    ; --- perspektiva 0 ---
    mov eax, r13d
    mov ecx, ebx
    xor edx, edx
    call nnue2_feature_idx
    mov [rsp], rax               ; added idx
    mov eax, r12d
    mov ecx, r14d
    xor edx, edx
    call nnue2_feature_idx       ; eax = removed idx
    mov ecx, eax
    mov eax, [rsp]
    xor edx, edx
    call nnue2_acc_delta
    ; --- perspektiva 1 ---
    mov eax, r13d
    mov ecx, ebx
    mov edx, 1
    call nnue2_feature_idx
    mov [rsp], rax
    mov eax, r12d
    mov ecx, r14d
    mov edx, 1
    call nnue2_feature_idx
    mov ecx, eax
    mov eax, [rsp]
    mov edx, 1
    call nnue2_acc_delta
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ============================================================
; nnue2_remove_both - odstranenie figurky z acc (OBE perspektivy)
; Vstup: esi = sq, ecx = piece
; ============================================================
nnue2_remove_both:
    push rbx
    push r12
    sub rsp, 8                   ; zarovnanie
    mov r12d, esi
    mov ebx, ecx
    mov eax, r12d
    mov ecx, ebx
    xor edx, edx
    call nnue2_feature_idx
    mov ecx, eax
    mov eax, -1
    xor edx, edx
    call nnue2_acc_delta
    mov eax, r12d
    mov ecx, ebx
    mov edx, 1
    call nnue2_feature_idx
    mov ecx, eax
    mov eax, -1
    mov edx, 1
    call nnue2_acc_delta
    add rsp, 8
    pop r12
    pop rbx
    ret

; ============================================================
; nnue2_add_both - pridanie figurky do acc (OBE perspektivy)
; Vstup: esi = sq, ecx = piece
; ============================================================
nnue2_add_both:
    push rbx
    push r12
    sub rsp, 8                   ; zarovnanie
    mov r12d, esi
    mov ebx, ecx
    mov eax, r12d
    mov ecx, ebx
    xor edx, edx
    call nnue2_feature_idx
    mov ecx, -1
    xor edx, edx
    call nnue2_acc_delta
    mov eax, r12d
    mov ecx, ebx
    mov edx, 1
    call nnue2_feature_idx
    mov ecx, -1
    mov edx, 1
    call nnue2_acc_delta
    add rsp, 8
    pop r12
    pop rbx
    ret

; ============================================================
; nnue2_refresh - plny recompute akumulatora z board[64] pre obe
; perspektivy; acc_hash = position_hash, valid = 1
; ============================================================
nnue2_refresh:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r15d, [nnue2_H]
    ; W1 base = buf + 20 + H*4
    mov eax, r15d
    shl eax, 2
    lea r14, [nnue2_buf + 20]
    add r14, rax                 ; r14 = W1q base
    xor ebx, ebx                 ; perspektiva 0/1
.persp_loop:
    cmp ebx, 2
    jae .fin
    ; acc riadok = nnue_accum + persp*MAXH*4
    mov eax, ebx
    shl eax, 10
    lea rdi, [nnue_accum]
    add rdi, rax
    ; acc = b1q
    mov rcx, r15
    lea rsi, [nnue2_buf + 20]
.copy_b1:
    mov eax, dword [rsi]
    mov dword [rdi], eax
    add rsi, 4
    add rdi, 4
    dec rcx
    jnz .copy_b1
    ; scan board
    lea r13, [board]
    xor r12, r12                 ; sq
.sq_loop:
    cmp r12, 64
    jae .persp_next
    movzx ecx, byte [r13 + r12]
    test ecx, ecx
    jz .sq_next
    mov eax, r12d
    mov edx, ebx                 ; perspektiva
    call nnue2_feature_idx       ; eax = idx
    imul eax, r15d               ; idx*H
    lea rsi, [r14 + rax*2]       ; W1 riadok
    mov r9d, ebx
    shl r9d, 10
    lea r8, [nnue_accum]
    add r8, r9                   ; acc riadok perspektivy
    xor edx, edx
.acc_loop:
    cmp edx, r15d
    jae .sq_next
    movsx ecx, word [rsi + rdx*2]
    add [r8 + rdx*4], ecx
    inc edx
    jmp .acc_loop
.sq_next:
    inc r12
    jmp .sq_loop
.persp_next:
    inc ebx
    jmp .persp_loop
.fin:
    mov byte [nnue_acc_valid], 1
    mov rax, [position_hash]
    mov [nnue_acc_hash], rax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ============================================================
; nnue2_eval - forward pass z akumulatora
; Vstup:  nnue_acc_valid + zhoda nnue_acc_hash s position_hash urcuju
;         platnost acc; inak sa spravi refresh
; Vystup: eax = eval cp (STM perspektiva) — identicky vystup ako doteraz
; ============================================================
nnue2_eval:
    cmp byte [nnue_acc_valid], 1
    jne .refresh
    mov rax, [nnue_acc_hash]
    cmp rax, [position_hash]
    je .have_acc
.refresh:
    call nnue2_refresh
.have_acc:
    jmp nnue2_fwd

; ============================================================
; nnue2_fwd - forward pass (CReLU -> W2 -> b2 -> shift2) z acc
; Vystup: eax = eval cp (STM perspektiva)
; ============================================================
nnue2_fwd:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r15d, [nnue2_H]
    ; acc riadok strany na tahu
    movzx eax, byte [side]
    shl eax, 10
    lea r13, [nnue_accum]
    add r13, rax                 ; r13 = acc[side]
    ; W1 base = buf + 20 + H*4
    mov eax, r15d
    shl eax, 2
    lea r14, [nnue2_buf + 20]
    add r14, rax
    ; W2 base = W1 + F*H*2 + 4 (za W1 nasleduje b2q i32, az potom W2q)
    mov eax, NNUE2_F
    imul eax, r15d               ; F*H
    lea rsi, [r14 + rax*2 + 4]   ; W2q
    mov ebx, eax
    shl ebx, 1
    lea rdi, [r14 + rbx]         ; b2q (int32)
    mov ebx, dword [rdi]         ; sum = b2q

    ; AVX2 fast-path: spusti sa len raz po load-probe a len pre H >= 8.
    cmp byte [nnue2_avx2_ok], 1
    jne .scalar_start
    cmp r15d, 8
    jl .scalar_start

    ; vyplnime scratch aktivacie (relu) a rozdelime na 8-lane AVX2 bloky
    mov ecx, [nnue2_shift1]
    lea r12, [nnue2_relu_tmp]
    xor r11d, r11d
.relu_fill:
    cmp r11d, r15d
    jae .avx2_block
    mov eax, dword [r13 + r11*4]
    sar eax, cl
    jns .relu_check_hi
    xor eax, eax
.relu_check_hi:
    cmp eax, 255
    jle .relu_store
    mov eax, 255
.relu_store:
    mov byte [r12 + r11], al
    inc r11d
    jmp .relu_fill

.avx2_block:
    vpxor ymm3, ymm3, ymm3
    xor r11d, r11d
.avx2_loop:
    mov eax, r11d
    add eax, 8
    cmp eax, r15d
    jg .avx2_tail
    vmovq xmm0, qword [nnue2_relu_tmp + r11]
    vpmovsxbd ymm0, xmm0
    vmovdqu xmm1, [rsi + r11*2]
    vpmovsxwd ymm1, xmm1
    vpmulld ymm2, ymm0, ymm1
    vpaddd ymm3, ymm3, ymm2
    add r11d, 8
    jmp .avx2_loop

.avx2_tail:
    cmp r11d, r15d
    jae .avx2_reduce
    mov r12d, r11d
.avx2_tail_loop:
    cmp r12d, r15d
    jae .avx2_reduce
    mov eax, dword [r13 + r12*4]
    mov ecx, [nnue2_shift1]
    sar eax, cl
    jns .avx2_tail_check_hi
    xor eax, eax
.avx2_tail_check_hi:
    cmp eax, 255
    jle .avx2_tail_store
    mov eax, 255
.avx2_tail_store:
    movsx edx, word [rsi + r12*2]
    imul eax, edx
    add ebx, eax
    inc r12d
    jmp .avx2_tail_loop

.avx2_reduce:
    vextracti128 xmm1, ymm3, 1
    vpaddd xmm0, xmm3, xmm1
    vpshufd xmm1, xmm0, 0x4e
    vpaddd xmm0, xmm0, xmm1
    vpshufd xmm1, xmm0, 0x11
    vpaddd xmm0, xmm0, xmm1
    vmovd eax, xmm0
    add ebx, eax
    vzeroupper
    jmp .finish

.scalar_start:
    mov ecx, [nnue2_shift1]
    xor r12, r12                 ; j
.out_loop:
    cmp r12, r15
    jae .finish
    mov eax, dword [r13 + r12*4]
    sar eax, cl                  ; acc >> shift1
    cmp eax, 0
    jge .clip_hi
    xor eax, eax
.clip_hi:
    cmp eax, 255
    jle .clip_ok
    mov eax, 255
.clip_ok:
    movsx edx, word [rsi + r12*2]
    imul eax, edx
    add ebx, eax
    inc r12
    jmp .out_loop
.finish:
    mov ecx, [nnue2_shift2]
    sar ebx, cl
    mov eax, ebx
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ============================================================
; nnue2_move_delta / nnue2_move_delta_inv - inkrementalny update
; akumulatora po tahu (make smer / inverzne pre unmake)
; Vstup:  ax = 16-bitovy tah, rdi = undo zaznam base
;   moved_piece / captured_piece musia byt nastavene:
;     make:  po apply_move
;     unmake: po nacitani z undo zaznamu (este pred board restore)
; Vystup: eax = 1 ak sa delta aplikovala, inak 0 (acc neplatny — search
;   nesmie synchronizovat acc_hash).
; Delta sa aplikuje len ak je acc platny pre aktualnu poziciu
; (nnue2_ready, valid, acc_hash == position_hash); inak sa acc necha
; stary — eval spravi refresh.
; Do undo zaznamu (+11..15) zapise removed/added idx (white-POV) + flags:
;   +11..12 removed_idx (word), +13..14 added_idx (word),
;   +15 flag bity (bit0 promo, bit1 capture, bit2 ep, bit3 castle)
; ============================================================
nnue2_move_delta:
    cmp byte [nnue2_ready], 1
    jne .skip
    cmp byte [nnue_acc_valid], 1
    jne .skip
    xor edx, edx                 ; smer 0 = make
    jmp nnue2_move_delta_core
.skip:
    xor eax, eax
    ret

nnue2_move_delta_inv:
    cmp byte [nnue2_ready], 1
    jne .skip
    cmp byte [nnue_acc_valid], 1
    jne .skip
    mov edx, 1                   ; smer 1 = unmake
    jmp nnue2_move_delta_core
.skip:
    xor eax, eax
    ret

; jadro: [rsp+8] = tah, [rsp+16] = smer, [rsp+24] = undo base
nnue2_move_delta_core:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rdi
    push rdx
    push rax
    sub rsp, 8                   ; zarovnanie (8 pushov + ret = misaligned)
    ; platnost acc voci aktualnej pozicii (hash este nebol zmeneny)
    mov rax, [nnue_acc_hash]
    cmp rax, [position_hash]
    jne .skip
    movzx eax, word [rsp + 8]    ; tah
    movzx r12d, ax
    and r12d, 0x3F               ; from
    mov r13d, eax
    shr r13d, 6
    and r13d, 0x3F               ; to
    mov r14d, eax
    shr r14d, 12                 ; flags
    ; undo +15: flag bity (bit0 promo, bit1 capture, bit2 ep, bit3 castle)
    xor ecx, ecx
    cmp r14d, FLAG_PROMO_Q
    jb .f1
    cmp r14d, FLAG_PROMO_N
    ja .f1
    or ecx, 1
.f1:
    movzx r15d, byte [captured_piece]
    test r15d, r15d
    jz .f2
    or ecx, 2
    cmp r14d, FLAG_ENPASSANT
    jne .f2
    or ecx, 4
.f2:
    cmp r14d, FLAG_CASTLE
    jne .f3
    or ecx, 8
.f3:
    mov rax, [rsp + 24]
    mov [rax + 15], cl
    ; removed = moved_piece (at from); added = promo ? nova figurka : moved (at to)
    movzx r15d, byte [moved_piece]
    mov ebx, r15d
    cmp r14d, FLAG_PROMO_Q
    jb .np
    cmp r14d, FLAG_PROMO_N
    ja .np
    lea rcx, [promo_pieces]
    movzx ebx, byte [rcx + r14]
    movzx ecx, byte [moved_piece]
    and ecx, COLOR_MASK
    or ebx, ecx
.np:
    ; undo +11..14: white-POV (perspektiva 0) idx
    mov eax, r12d
    mov ecx, r15d
    xor edx, edx
    call nnue2_feature_idx
    mov rcx, [rsp + 24]
    mov [rcx + 11], ax           ; removed idx
    mov eax, r13d
    mov ecx, ebx
    xor edx, edx
    call nnue2_feature_idx
    mov rcx, [rsp + 24]
    mov [rcx + 13], ax           ; added idx
    ; par hybanej figurky: make from->to, unmake to->from
    cmp qword [rsp + 16], 0
    jne .inv_pair
    mov esi, r12d
    mov edi, r13d
    mov ecx, r15d
    mov r8d, ebx
    call nnue2_delta_both
    jmp .cap
.inv_pair:
    mov esi, r13d
    mov edi, r12d
    mov ecx, ebx
    mov r8d, r15d
    call nnue2_delta_both
.cap:
    ; brana figurka (cap sq = to, pri EP to-+8 podla farby hybacej)
    movzx ecx, byte [captured_piece]
    test ecx, ecx
    jz .castle
    mov esi, r13d
    cmp r14d, FLAG_ENPASSANT
    jne .cap_go
    movzx eax, byte [moved_piece]
    test eax, COLOR_MASK
    jnz .ep_b
    sub esi, 8
    jmp .cap_go
.ep_b:
    add esi, 8
.cap_go:
    cmp qword [rsp + 16], 0
    jne .cap_inv
    call nnue2_remove_both
    jmp .castle
.cap_inv:
    call nnue2_add_both
.castle:
    cmp r14d, FLAG_CASTLE
    jne .done
    cmp r13d, 6
    je .rwk
    cmp r13d, 2
    je .rwq
    cmp r13d, 62
    je .rbk
    cmp r13d, 58
    je .rbq
    jmp .done
.rwk:
    mov esi, 7
    mov edi, 5
    jmp .rook
.rwq:
    mov esi, 0
    mov edi, 3
    jmp .rook
.rbk:
    mov esi, 63
    mov edi, 61
    jmp .rook
.rbq:
    mov esi, 56
    mov edi, 59
.rook:
    movzx ecx, byte [moved_piece]
    and ecx, COLOR_MASK
    or ecx, ROOK                 ; veza = removed aj added
    cmp qword [rsp + 16], 0
    jne .rook_inv
    mov r8d, ecx
    call nnue2_delta_both
    jmp .done
.rook_inv:
    mov r8d, ecx
    xchg esi, edi                ; inverzne poradie from/to
    call nnue2_delta_both
.done:
    mov eax, 1                   ; delta aplikovana
    jmp .out
.skip:
    xor eax, eax                 ; delta preskocena (acc neplatny)
.out:
    add rsp, 8                   ; pad
    add rsp, 8                   ; rax (vysledok sa neobnovuje)
    pop rdx
    pop rdi
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ============================================================
; Stockfish 12 HalfKP (41024 -> 256x2 -> 32 -> 32 -> 1) — EvalMode=3
; Loader nativneho .nnue formatu SF12 (ver 0x7AF32F16) cez mmap.
; Vystup sf_nnue_eval: skore z pohladu bieleho v centipawnoch (kontrakt evaluate).
; ============================================================
section .rodata
sf_proc_self_exe: db "/proc/self/exe", 0
align 16
sf_pw_ones: times 16 dw 1
sf_kpp_tab: dw 0, 1, 129, 257, 385, 513, 0, 0, 0, 65, 193, 321, 449, 577, 0, 0
            dw 0, 65, 193, 321, 449, 577, 0, 0, 0, 1, 129, 257, 385, 513, 0, 0

section .bss
align 8
sf_nnue_ready: resb 1
align 8
sf_nnue_base:  resq 1
sf_nnue_size:  resq 1
sf_ft_b:       resq 1
sf_ft_w:       resq 1
sf_b1:         resq 1
sf_w1:         resq 1
sf_b2:         resq 1
sf_w2:         resq 1
sf_b3:         resq 1
sf_w3:         resq 1
align 64
sf_eval_cache: resb 4194304
sf_wk_arr: resb 64
sf_bk_arr: resb 64
sf_w1_al_buf: resb 16400
sf_w2_al_buf: resb 1040
align 8
sf_w1_al_ptr: resq 1
sf_w2_al_ptr: resq 1
align 64
sf_acc_stack: resb 64*1024
sf_pstate:    resb 64
align 8
sf_pepoch:    resq 64
align 8

global sf_nnue_load, sf_nnue_eval, sf_nnue_ready, sf_pstate
section .text

%define SF_ACC   0
%define SF_X     1024
%define SF_R1    1536
%define SF_R2    1568
%define SF_KBASE 1600
%define SF_TABP  1608
%define SF_MASK  1616
%define SF_WKP   1624
%define SF_BKP   1632
%define SF_FRAME 1664

sf_nnue_load:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi                  ; cesta
    xor r12d, r12d                ; fd
    xor r13d, r13d                ; size
    xor r14d, r14d                ; map base

    cmp byte [sf_nnue_ready], 1
    jne .open
    mov rax, SYS_MUNMAP
    mov rdi, [sf_nnue_base]
    mov rsi, [sf_nnue_size]
    syscall
    mov byte [sf_nnue_ready], 0
.open:
    mov rax, SYS_OPEN
    mov rdi, rbx
    xor esi, esi
    xor edx, edx
    syscall
    test rax, rax
    jns .open_ok
    ; fallback: pri relativnej ceste skus <adresar /proc/self/exe>/<cesta>
    cmp byte [rbx], '/'
    je .fail
    sub rsp, 8192
    mov rax, SYS_READLINK
    lea rdi, [sf_proc_self_exe]
    mov rsi, rsp
    mov edx, 8191
    syscall
    test rax, rax
    js .fb_fail_stk
    cmp rax, 3600
    ja .fb_fail_stk
    lea rdi, [rsp + rax]
.fb_slash:
    dec rdi
    cmp byte [rdi], '/'
    je .fb_got_slash
    cmp rdi, rsp
    jne .fb_slash
    jmp .fb_fail_stk
.fb_got_slash:
    lea rsi, [rdi + 1]
    mov rdx, rbx
    xor ecx, ecx
.fb_copy:
    mov al, [rdx + rcx]
    mov [rsi + rcx], al
    test al, al
    jz .fb_open
    inc rcx
    cmp rcx, 4000
    jb .fb_copy
    jmp .fb_fail_stk
.fb_open:
    mov rax, SYS_OPEN
    mov rdi, rsp
    xor esi, esi
    xor edx, edx
    syscall
    add rsp, 8192
    test rax, rax
    js .fail
    jmp .open_ok
.fb_fail_stk:
    add rsp, 8192
    jmp .fail
.open_ok:
    mov r12, rax                  ; fd

    mov rax, SYS_LSEEK
    mov rdi, r12
    xor esi, esi
    mov edx, 2
    syscall
    cmp rax, 21000000
    jb .fail_close
    cmp rax, 22000000
    ja .fail_close
    mov r13, rax                  ; velkost suboru

    mov rax, SYS_MMAP
    xor edi, edi
    mov rsi, r13
    mov edx, PROT_READ
    mov r10d, MAP_PRIVATE
    mov r8, r12
    xor r9d, r9d
    syscall
    test rax, rax
    js .fail_close
    mov r14, rax                  ; mmap base

    ; subor zatvorit hned, mapovanie zije dalej
    mov rax, SYS_CLOSE
    mov rdi, r12
    syscall
    xor r12d, r12d

    cmp dword [r14], 0x7AF32F16
    jne .fail_unmap
    mov ecx, dword [r14 + 8]      ; dlzka arch stringu
    test ecx, ecx
    jz .fail_unmap
    cmp ecx, 512
    ja .fail_unmap

    lea rdx, [r14 + 12]
    add rdx, rcx                  ; ukazuje na FT hash (4B) pred biasami
    cmp dword [rdx], 0x5d69d7b8
    jne .fail_unmap

    lea rax, [rdx + 4]
    mov [sf_ft_b], rax
    lea rax, [rax + 512]
    mov [sf_ft_w], rax

    ; FT konci po 41024*256 i16 = 21004288 B; za tym net hash (4B)
    lea rax, [rdx + 4 + 512 + 21004288]
    cmp dword [rax], 0x63337156
    jne .fail_unmap
    lea rdx, [rax + 4]            ; za net hash -> b1
    mov [sf_b1], rdx
    lea rsi, [rdx + 128]
    mov [sf_w1], rsi
    lea rdi, [rsi + 16384]
    mov [sf_b2], rdi
    lea rsi, [rdi + 128]
    mov [sf_w2], rsi
    lea rdi, [rsi + 1024]
    mov [sf_b3], rdi
    lea rsi, [rdi + 4]
    mov [sf_w3], rsi

    lea rax, [rsi + 32]
    sub rax, r14
    cmp rax, r13
    jne .fail_unmap               ; presna zhoda konca s velkostou suboru

    mov [sf_nnue_base], r14
    mov [sf_nnue_size], r13
    lea rdi, [sf_eval_cache]
    xor eax, eax
    mov ecx, 524288
    rep stosq
    ; zarovnane kopie W1/W2 pre mem-operandove pmaddubsw (16B align)
    lea rax, [sf_w1_al_buf + 15]
    and rax, -16
    mov [sf_w1_al_ptr], rax
    mov rsi, [sf_w1]
    mov rdi, rax
    mov ecx, 16384
    cld
    rep movsb
    lea rax, [sf_w2_al_buf + 15]
    and rax, -16
    mov [sf_w2_al_ptr], rax
    mov rsi, [sf_w2]
    mov rdi, rax
    mov ecx, 1024
    rep movsb
    mov byte [sf_nnue_ready], 1
    xor eax, eax
    jmp .exit

.fail_unmap:
    mov rax, SYS_MUNMAP
    mov rdi, r14
    mov rsi, r13
    syscall
    mov byte [sf_nnue_ready], 0
    jmp .fail
.fail_close:
    mov rax, SYS_CLOSE
    mov rdi, r12
    syscall
.fail:
    mov byte [sf_nnue_ready], 0
    mov eax, 1
.exit:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

%define SF_S_WK    0
%define SF_S_BK    4
%define SF_S_P     8
%define SF_S_ADD   16
%define SF_S_CAPS  20
%define SF_S_DST   24
%define SF_S_WADD  32
%define SF_S_WSUB  40
%define SF_S_WCAP  48
%define SF_S_KB    56
%define SF_H_SIZE  72

%macro SF_INLINE_FTPTR 1
    mov ecx, esi
    and ecx, 15
    lea rdx, [sf_kpp_tab]
    mov eax, ebx
    shl eax, 5
    add rdx, rax
    movzx ecx, word [rdx + rcx*2]
    mov eax, edi
    xor eax, r12d
    add eax, r8d
    add eax, ecx
    shl rax, 9
    mov rcx, [sf_ft_w]
    add rax, rcx
    mov %1, rax
%endmacro

; , esi=pc(non-king), edx=persp(0/1), r8d=kbase(orient_ksq*641)
; vystup rax = ukazatel na FT riadok (256 x i16); zachovava rdi, rsi, r8, r11+
; sf_add_row: rdi(i16[256]) += rsi(i16[256]); clobruje rcx, xmm0, xmm1
sf_add_row:
    xor ecx, ecx
.sf_add_loop:
    movdqu xmm0, [rsi + rcx]
    movdqu xmm1, [rsi + rcx + 16]
    paddw xmm0, [rdi + rcx]
    paddw xmm1, [rdi + rcx + 16]
    movdqu [rdi + rcx], xmm0
    movdqu [rdi + rcx + 16], xmm1
    add ecx, 32
    cmp ecx, 512
    jb .sf_add_loop
    ret

; sf_ensure: lazy per-ply akumulator SF12 HalfKP. Slot p = undo_sp/16 ma riadok
; persp W na +0 a B na +512; platnost sf_pstate[p]=1 a sf_pepoch[p]=nnue3_epoch.
; make_move invaliduje child slot p+1, reset pozicie zvysuje nnue3_epoch.
; Null move board nemeni, takze obe perspektivne riadky ostavaju platne.
; Vystup: rax = zaklad slotu p.
sf_ensure:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, SF_H_SIZE

    mov rbx, [undo_sp]
    shr rbx, 4
    cmp rbx, 63
    jbe .se_p_ok
    mov rbx, 63
.se_p_ok:
    mov [rsp + SF_S_P], rbx
    mov rax, [nnue3_epoch]
    lea rcx, [sf_pstate]
    cmp byte [rcx + rbx], 1
    jne .se_find_anc
    lea rcx, [sf_pepoch]
    cmp [rcx + rbx*8], rax
    je .se_return_slot

.se_find_anc:
    mov r14, rbx
.se_anc_loop:
    dec r14
    js .se_refresh
    lea rax, [sf_pstate]
    cmp byte [rax + r14], 1
    jne .se_anc_loop
    mov rax, [nnue3_epoch]
    lea rcx, [sf_pepoch]
    cmp [rcx + r14*8], rax
    jne .se_anc_loop

    ; kralia pre non-king retaz su rovnaki ako u predka q (r14)
    lea rax, [sf_wk_arr]
    movzx ecx, byte [rax + r14]
    mov [rsp + SF_S_WK], ecx
    lea rax, [sf_bk_arr]
    movzx ecx, byte [rax + r14]
    mov [rsp + SF_S_BK], ecx

    ; walk k = q+1 .. p: r14 drzi k-1 (index predka aj undo zaznamu)
.se_walk:
    mov rax, r14
    inc rax                       ; rax = k
    mov rcx, [rsp + SF_S_P]
    cmp rax, rcx
    ja .se_mark_p
    mov rdx, rax
    shl rdx, 10
    lea r13, [sf_acc_stack]
    add r13, rdx                  ; r13 = dst slot (k) base

    mov rax, r14
    shl rax, 4
    lea rbp, [undo_stack]
    add rbp, rax                  ; rbp = undo entry k-1
    movzx eax, byte [rbp + 3]
    mov edx, eax
    and edx, 7
    cmp edx, 6
    je .se_king_step
    cmp byte [rbp + 2], FLAG_CASTLE
    je .se_refresh
    jmp .se_king_checked
.se_king_step:
    cmp byte [rbp + 2], FLAG_CASTLE
    je .se_refresh
    cmp byte [rbp + 4], 0         ; branie pri kráľovi mení aj cudziu perspektivu
    jne .se_refresh
    mov rax, r14                  ; je tento krok posledny (k == p)?
    inc rax
    cmp rax, [rsp + SF_S_P]
    jne .se_refresh
    jmp .se_king_last_rf          ; 1-riadkovy refresh + kopia druhej perspektivy
.se_king_checked:

    ; added piece
    movzx ecx, byte [rbp + 2]
    mov eax, ecx
    cmp eax, FLAG_PROMO_Q
    jb .se_no_promo
    cmp eax, FLAG_PROMO_N
    ja .se_no_promo
    lea rdx, [promo_pieces]
    movzx edx, byte [rdx + rax]
    mov eax, [rbp + 3]
    and eax, COLOR_MASK
    or edx, eax
    jmp .se_added_ok
.se_no_promo:
    movzx edx, byte [rbp + 3]
.se_added_ok:
    mov [rsp + SF_S_ADD], edx

    movzx eax, byte [rbp + 1]     ; capsq (EP korekcia)
    cmp ecx, FLAG_ENPASSANT
    jne .se_capsq_ok
    movzx edx, byte [rbp + 3]
    test edx, COLOR_MASK
    jnz .se_ep_b
    sub eax, 8
    jmp .se_capsq_ok
.se_ep_b:
    add eax, 8
.se_capsq_ok:
    mov [rsp + SF_S_CAPS], eax

    xor ebx, ebx                  ; persp r = 0,1
.se_persp_loop:
    cmp ebx, 2
    jae .se_walk_done_persp
    cmp ebx, 0
    jne .se_kb_b
    mov eax, [rsp + SF_S_WK]
    jmp .se_kb_have
.se_kb_b:
    mov eax, [rsp + SF_S_BK]
    xor eax, 63
.se_kb_have:
    imul eax, eax, 641
    mov [rsp + SF_S_KB], rax
    mov r8d, eax

    mov eax, ebx
    shl eax, 9
    lea rdx, [r13 + rax]
    mov [rsp + SF_S_DST], rdx     ; dst riadok

    mov r12d, ebx
    imul r12d, r12d, 63           ; mask = persp*63

    movzx edi, byte [rbp + 1]     ; to
    mov esi, [rsp + SF_S_ADD]
    SF_INLINE_FTPTR [rsp + SF_S_WADD]

    movzx edi, byte [rbp + 0]     ; from
    movzx esi, byte [rbp + 3]
    SF_INLINE_FTPTR [rsp + SF_S_WSUB]

    movzx esi, byte [rbp + 4]     ; captured
    test esi, esi
    jz .se_no_cap
    mov edi, [rsp + SF_S_CAPS]
    SF_INLINE_FTPTR [rsp + SF_S_WCAP]
    jmp .se_cap_ok
.se_no_cap:
    mov qword [rsp + SF_S_WCAP], 0
.se_cap_ok:

    ; riadok update: dst = src + add - sub [- cap] (src = dst - 1024)
    mov rdx, [rsp + SF_S_DST]
    lea rsi, [rdx - 1024]
    mov r9, [rsp + SF_S_WADD]
    mov r10, [rsp + SF_S_WSUB]
    mov r11, [rsp + SF_S_WCAP]
    xor ecx, ecx
.se_row_loop:
    movdqu xmm0, [rsi + rcx]
    movdqu xmm1, [rsi + rcx + 16]
    movdqu xmm2, [r9 + rcx]
    paddw xmm0, xmm2
    movdqu xmm3, [r9 + rcx + 16]
    paddw xmm1, xmm3
    movdqu xmm2, [r10 + rcx]
    psubw xmm0, xmm2
    movdqu xmm3, [r10 + rcx + 16]
    psubw xmm1, xmm3
    test r11, r11
    jz .se_row_nocap
    movdqu xmm2, [r11 + rcx]
    psubw xmm0, xmm2
    movdqu xmm3, [r11 + rcx + 16]
    psubw xmm1, xmm3
.se_row_nocap:
    movdqu [rdx + rcx], xmm0
    movdqu [rdx + rcx + 16], xmm1
    add ecx, 32
    cmp ecx, 512
    jb .se_row_loop

    inc ebx
    jmp .se_persp_loop
.se_walk_done_persp:
    inc r14
    jmp .se_walk

.se_king_last_rf:
    ; r13 = dst slot base (slot k=p); skopiruj oba riadky z predka (r13-1024)
    lea rsi, [r13 - 1024]
    mov rdi, r13
    mov ecx, 128
    cld
    rep movsq
    ; urci perspektivu hybajuceho sa krala a aktualizuj jeho ksq v lokalnych poliach
    movzx eax, byte [rbp + 3]
    and eax, COLOR_MASK
    shr eax, 3                    ; col 0=W, 1=B
    cmp eax, 0
    jne .se_k3_blk
    movzx edx, byte [rbp + 1]     ; nove pole krala = to
    mov [rsp + SF_S_WK], edx
    xor r12d, r12d                ; dst riadok offset 0, mask 0
    mov r14d, [rsp + SF_S_WK]
    xor r15d, r15d                ; tab offset bajty 0
    jmp .se_k3_go
.se_k3_blk:
    movzx edx, byte [rbp + 1]
    mov [rsp + SF_S_BK], edx
    mov r12d, 512
    mov r14d, edx
    mov r15d, 32
.se_k3_go:
    ; r14d = ksq_or pre danu perspektivu: pre B treba sq^63 orientovane pole
    test r15d, r15d
    jz .se_k3_ksq_ok
    xor r14d, 63
.se_k3_ksq_ok:
    imul r14d, r14d, 641          ; r14d = kbase pre tuto perspektivu
    ; r13 + r12 = dst riadok: init bias
    lea rdi, [r13 + r12]
    mov rsi, [sf_ft_b]
    xor ecx, ecx
.se_k3_bias:
    movdqu xmm0, [rsi + rcx]
    movdqu xmm1, [rsi + rcx + 16]
    movdqu [rdi + rcx], xmm0
    movdqu [rdi + rcx + 16], xmm1
    add ecx, 32
    cmp ecx, 512
    jb .se_k3_bias
    ; slucka po figurkach len pre tento jeden perspektivny riadok
    xor ecx, ecx                  ; sq v ecx? potrebujeme reg mimo rcx kvoli loopu -> pouzij ebx
    xor ebx, ebx                  ; sq = 0..63
.se_k3_sq:
    lea rax, [board]
    movzx esi, byte [rax + rbx]
    test esi, esi
    jz .se_k3_sq_next
    mov eax, esi
    and eax, 7
    cmp eax, 6
    je .se_k3_sq_next
    ; feature offset = (ksq_or*641 + tab_off + (sq^mask)) * 512
    mov eax, ebx
    test r15d, r15d
    jz .se_k3_sq_m0
    xor eax, 63
.se_k3_sq_m0:
    add eax, r14d
    mov edx, esi
    and edx, 15
    lea rsi, [sf_kpp_tab]
    add rsi, r15
    movzx edx, word [rsi + rdx*2]
    add eax, edx
    shl rax, 9
    add rax, [sf_ft_w]            ; rax = FT riadok vah
    ; dst riadok = r13 + r12 (offset v rcx po bytech)
    mov rsi, r12
    add rsi, r13
    xor ecx, ecx
.se_k3_add:
    movdqu xmm0, [rax + rcx]
    paddw xmm0, [rsi + rcx]
    movdqu [rsi + rcx], xmm0
    movdqu xmm0, [rax + rcx + 16]
    paddw xmm0, [rsi + rcx + 16]
    movdqu [rsi + rcx + 16], xmm0
    add ecx, 32
    cmp ecx, 512
    jb .se_k3_add
.se_k3_sq_next:
    inc ebx
    cmp ebx, 64
    jb .se_k3_sq
    jmp .se_mark_p

.se_refresh:
    lea rdx, [board]
    xor ecx, ecx
.se_kscan_rf:
    movzx eax, byte [rdx + rcx]
    cmp eax, 6
    jne .se_k_rf_b
    mov [rsp + SF_S_WK], ecx
    jmp .se_k_rf_next
.se_k_rf_b:
    cmp eax, 14
    jne .se_k_rf_next
    mov [rsp + SF_S_BK], ecx
.se_k_rf_next:
    inc ecx
    cmp ecx, 64
    jb .se_kscan_rf
    mov rbx, [rsp + SF_S_P]
    lea rax, [sf_wk_arr]
    mov edx, [rsp + SF_S_WK]
    mov [rax + rbx], dl
    lea rax, [sf_bk_arr]
    mov edx, [rsp + SF_S_BK]
    mov [rax + rbx], dl
    ; full refresh slotu p: najprv obe bias riadky, potom jedna slucka po figurkach
    ; pre obe perspektivy naraz (bez volani funkcii na figurku)
    mov rax, [rsp + SF_S_P]
    shl rax, 10
    lea r13, [sf_acc_stack]
    add r13, rax
    mov rsi, [sf_ft_b]
    xor ecx, ecx
.se_rf_bias2:
    movdqu xmm0, [rsi + rcx]
    movdqu xmm1, [rsi + rcx + 16]
    movdqu [r13 + rcx], xmm0
    movdqu [r13 + rcx + 16], xmm1
    movdqu [r13 + 512 + rcx], xmm0
    movdqu [r13 + 512 + rcx + 16], xmm1
    add ecx, 32
    cmp ecx, 512
    jb .se_rf_bias2

    xor r12d, r12d                ; sq = 0..63
.se_rf_sq2:
    lea rax, [board]
    movzx esi, byte [rax + r12]
    test esi, esi
    jz .se_rf_sq2_next
    mov eax, esi
    and eax, 7
    cmp eax, 6
    je .se_rf_sq2_next

    ; persp W riadok -> r9
    mov r8d, [rsp + SF_S_WK]
    imul r8d, r8d, 641
    add r8d, r12d
    mov ecx, esi
    and ecx, 15
    lea rdx, [sf_kpp_tab]
    movzx ecx, word [rdx + rcx*2]
    add r8d, ecx
    shl r8, 9
    mov r9, [sf_ft_w]
    add r9, r8

    ; persp B riadok -> r10 (mask=63, tab offset +32B)
    mov edi, [rsp + SF_S_BK]
    xor edi, 63
    imul edi, edi, 641
    mov r8d, r12d
    xor r8d, 63
    add r8d, edi
    mov ecx, esi
    and ecx, 15
    lea rdx, [sf_kpp_tab + 32]
    movzx ecx, word [rdx + rcx*2]
    add r8d, ecx
    shl r8, 9
    mov r10, [sf_ft_w]
    add r10, r8

    ; obe dst riadky v r13 a r13+512: pripocitaj r9 a r10 v jednom prechode
    xor ecx, ecx
.se_rf_add2:
    movdqu xmm0, [r9 + rcx]
    movdqu xmm1, [r9 + rcx + 16]
    paddw xmm0, [r13 + rcx]
    paddw xmm1, [r13 + rcx + 16]
    movdqu [r13 + rcx], xmm0
    movdqu [r13 + rcx + 16], xmm1
    movdqu xmm2, [r10 + rcx]
    movdqu xmm3, [r10 + rcx + 16]
    paddw xmm2, [r13 + 512 + rcx]
    paddw xmm3, [r13 + 512 + rcx + 16]
    movdqu [r13 + 512 + rcx], xmm2
    movdqu [r13 + 512 + rcx + 16], xmm3
    add ecx, 32
    cmp ecx, 512
    jb .se_rf_add2
.se_rf_sq2_next:
    inc r12d
    cmp r12d, 64
    jb .se_rf_sq2
    jmp .se_mark_p

.se_mark_p:
    mov rbx, [rsp + SF_S_P]
    lea rax, [sf_wk_arr]
    mov edx, [rsp + SF_S_WK]
    mov [rax + rbx], dl
    lea rax, [sf_bk_arr]
    mov edx, [rsp + SF_S_BK]
    mov [rax + rbx], dl
    lea rax, [sf_pstate]
    mov byte [rax + rbx], 1
    mov rax, [nnue3_epoch]
    lea rcx, [sf_pepoch]
    mov [rcx + rbx*8], rax
.se_return_slot:
    mov rax, [rsp + SF_S_P]
    shl rax, 10
    lea rax, [sf_acc_stack + rax]
    add rsp, SF_H_SIZE
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret


; sf_nnue_eval — leaf funkcia, bez volani, vracia eax = white-pov CP
sf_nnue_eval:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, SF_FRAME
    ; pozicna memoizacia vysledku (kluc = position_hash + side byte) -> bit-exakt
    mov r11, [position_hash]
    mov rax, r11
    mov rcx, 0x9E3779B97F4A7C15
    imul rax, rcx
    shr rax, 46
    and eax, 0x3ffff
    shl rax, 4
    lea r10, [sf_eval_cache]
    add r10, rax
    cmp qword [r10], r11
    jne .sf_cache_miss
    movzx ecx, byte [side]
    cmp byte [r10 + 12], cl
    jne .sf_cache_miss
    mov eax, dword [r10 + 8]
    jmp .sf_cache_hit
.sf_cache_miss:
    mov [rsp + 1648], r10

    ; inkrementalny akumulator: slot s riadkami persp W (+0) a B (+512)
    call sf_ensure
    lea r9, [rsp + SF_X]
    cmp byte [side], 0
    jne .sf_stm_b
    mov rsi, rax
    lea r13, [rax + 512]
    jmp .sf_pack_have
.sf_stm_b:
    lea rsi, [rax + 512]
    mov r13, rax
.sf_pack_have:
    pxor xmm5, xmm5
    xor ecx, ecx
.sf_pack0_loop:
    lea rax, [rsi + rcx*2]
    movdqu xmm0, [rax]
    movdqu xmm1, [rax + 16]
    packsswb xmm0, xmm1
    pmaxsb xmm0, xmm5
    movdqu [r9 + rcx], xmm0
    add ecx, 16
    cmp ecx, 256
    jb .sf_pack0_loop
    lea r9, [rsp + SF_X + 256]
    xor ecx, ecx
.sf_pack1_loop:
    lea rax, [r13 + rcx*2]
    movdqu xmm0, [rax]
    movdqu xmm1, [rax + 16]
    packsswb xmm0, xmm1
    pmaxsb xmm0, xmm5
    movdqu [r9 + rcx], xmm0
    add ecx, 16
    cmp ecx, 256
    jb .sf_pack1_loop

    ; FC1: 32 vystupov, 512 vstupov — 4 riadky naraz (bit-exaktne scitanie mod 2^32)
    movdqa xmm7, [rel sf_pw_ones]
    lea rsi, [rsp + SF_X]
    lea r14, [rsp + SF_R1]
    xor ebx, ebx
%macro SF_FC1_ACC 2
    movdqa xmm3, xmm0
    movdqa xmm5, xmm4
    pmaddubsw xmm3, [rdi + rcx + %1]
    pmaddubsw xmm5, [rdi + rcx + %1 + 16]
    pmaddwd xmm3, xmm7
    pmaddwd xmm5, xmm7
    paddd xmm3, xmm5
    paddd %2, xmm3
%endmacro
%macro SF_FC_STORE 2
    movdqa xmm0, %2
    psrldq xmm0, 8
    paddd %2, xmm0
    movdqa xmm0, %2
    psrldq xmm0, 4
    paddd %2, xmm0
    movd eax, %2
    add eax, dword [rdx + %1*4]
    sar eax, 6
    cmp eax, 0
    jge %%c0
    xor eax, eax
%%c0:
    cmp eax, 127
    jle %%c1
    mov eax, 127
%%c1:
    mov byte [r14 + rbx + %1], al
%endmacro
.sf_fc1_grp:
    mov rdx, [sf_w1_al_ptr]
    mov eax, ebx
    shl eax, 9
    lea rdi, [rdx + rax]
    pxor xmm8, xmm8
    pxor xmm9, xmm9
    pxor xmm10, xmm10
    pxor xmm11, xmm11
    xor ecx, ecx
.sf_fc1_in4:
    movdqu xmm0, [rsi + rcx]
    movdqu xmm4, [rsi + rcx + 16]
    SF_FC1_ACC 0,    xmm8
    SF_FC1_ACC 512,  xmm9
    SF_FC1_ACC 1024, xmm10
    SF_FC1_ACC 1536, xmm11
    add ecx, 32
    cmp ecx, 512
    jb .sf_fc1_in4
    mov rdx, [sf_b1]
    lea rdx, [rdx + rbx*4]
    SF_FC_STORE 0, xmm8
    SF_FC_STORE 1, xmm9
    SF_FC_STORE 2, xmm10
    SF_FC_STORE 3, xmm11
    add ebx, 4
    cmp ebx, 32
    jb .sf_fc1_grp
%unmacro SF_FC1_ACC 2

    ; FC2: 32 -> 32 — 4 riadky naraz, 32 vstupov v xmm0/xmm4
    lea rsi, [rsp + SF_R1]
    movdqu xmm0, [rsi]
    movdqu xmm4, [rsi + 16]
    lea r14, [rsp + SF_R2]
%macro SF_FC2_ACC 2
    movdqa xmm3, xmm0
    movdqa xmm5, xmm4
    pmaddubsw xmm3, [rdi + %1]
    pmaddubsw xmm5, [rdi + %1 + 16]
    pmaddwd xmm3, xmm7
    pmaddwd xmm5, xmm7
    paddd xmm3, xmm5
    movdqa %2, xmm3
%endmacro
    xor ebx, ebx
.sf_fc2_grp:
    lea rsi, [rsp + SF_R1]
    movdqu xmm0, [rsi]
    movdqu xmm4, [rsi + 16]
    mov rdx, [sf_w2_al_ptr]
    mov eax, ebx
    shl eax, 5
    lea rdi, [rdx + rax]
    SF_FC2_ACC 0,   xmm8
    SF_FC2_ACC 32,  xmm9
    SF_FC2_ACC 64,  xmm10
    SF_FC2_ACC 96,  xmm11
    mov rdx, [sf_b2]
    lea rdx, [rdx + rbx*4]
    SF_FC_STORE 0, xmm8
    SF_FC_STORE 1, xmm9
    SF_FC_STORE 2, xmm10
    SF_FC_STORE 3, xmm11
    add ebx, 4
    cmp ebx, 32
    jb .sf_fc2_grp
%unmacro SF_FC2_ACC 2
%undef SF_FC_STORE
    lea r15, [rsp + SF_R2]

    ; FC3: 32 -> 1
    lea r15, [rsp + SF_R2]
    mov rsi, r15
    mov rdi, [sf_w3]
    pxor xmm2, xmm2
    xor ecx, ecx
.sf_fc3_in:
    movdqu xmm0, [rsi + rcx]
    movdqu xmm1, [rdi + rcx]
    pmaddubsw xmm0, xmm1
    pmaddwd xmm0, xmm7
    paddd xmm2, xmm0
    add ecx, 16
    cmp ecx, 32
    jb .sf_fc3_in
    movdqa xmm0, xmm2
    psrldq xmm0, 8
    paddd xmm2, xmm0
    movdqa xmm0, xmm2
    psrldq xmm0, 4
    paddd xmm2, xmm0
    movd eax, xmm2
    mov rdx, [sf_b3]
    add eax, dword [rdx]

    ; v = trunc(y3 / 16)
    mov ecx, eax
    sar ecx, 31
    and ecx, 15
    add eax, ecx
    sar eax, 4

    ; v je STM pov -> prepocti na biely pohlad
    cmp byte [side], 0
    je .sf_white_pov
    neg eax
.sf_white_pov:
    ; cp = trunc(v * 100 / 208)
    imul eax, eax, 100
    cdq
    mov edx, eax
    sar edx, 31
    cdqe
    imul rax, rax, 1321528399
    sar rax, 38
    sub eax, edx
    mov rdx, [rsp + 1648]
    mov rcx, [position_hash]
    mov [rdx], rcx
    mov [rdx + 8], eax
    mov cl, byte [side]
    mov byte [rdx + 12], cl
.sf_cache_hit:

    add rsp, SF_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

%undef SF_ACC
%undef SF_X
%undef SF_R1
%undef SF_R2
%undef SF_KBASE
%undef SF_TABP
%undef SF_MASK
%undef SF_WKP
%undef SF_BKP
%undef SF_FRAME
