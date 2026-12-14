; ============================================================
; Copyright (c) 2026 Marek Suchy <marek.suchy@gmail.com>
; Vsetky prava vyhradene / All rights reserved.
; ============================================================
; tt_unit.asm - standalone unit test konverzie skore v TT

%include "chess.inc"

DEFAULT REL

extern tt_init, tt_store, tt_probe

global _start
global tt_base, tt_bytes, tt_mask, uci_threads, search_ply, lmr_table

section .data
lmr_table: times 256 db 0

section .bss
tt_base: resq 1
tt_bytes: resq 1
tt_mask: resq 1
uci_threads: resd 1
search_ply: resq 1

section .text
_start:
    mov edi, 1
    call tt_init
    mov dword [uci_threads], 1

    mov qword [search_ply], 2
    mov rdi, 0x123456789abcdef0
    mov esi, 10
    mov edx, MATE_SCORE - 5
    xor ecx, ecx
    mov r8w, 0x1234
    call tt_store

    mov qword [search_ply], 6
    mov rdi, 0x123456789abcdef0
    mov esi, 1
    mov rdx, -INF
    mov ecx, INF
    call tt_probe
    cmp edx, 1
    jne .fail_positive
    cmp eax, MATE_SCORE - 9
    jne .fail_positive

    mov qword [search_ply], 2
    mov rdi, 0x0fedcba987654321
    mov esi, 10
    mov edx, -MATE_SCORE + 5
    xor ecx, ecx
    xor r8d, r8d
    call tt_store

    mov qword [search_ply], 6
    mov rdi, 0x0fedcba987654321
    mov esi, 1
    mov rdx, -INF
    mov ecx, INF
    call tt_probe
    cmp edx, 1
    jne .fail_negative
    cmp eax, -MATE_SCORE + 9
    jne .fail_negative

    mov qword [search_ply], 2
    mov rdi, 0x1122334455667788
    mov esi, 10
    mov edx, 123
    xor ecx, ecx
    xor r8d, r8d
    call tt_store

    mov qword [search_ply], 6
    mov rdi, 0x1122334455667788
    mov esi, 1
    mov rdx, -INF
    mov ecx, INF
    call tt_probe
    cmp edx, 1
    jne .fail_regular
    cmp eax, 123
    jne .fail_regular

    xor edi, edi
    jmp .exit
.fail_positive:
    mov edi, 1
    jmp .exit
.fail_negative:
    mov edi, 2
    jmp .exit
.fail_regular:
    mov edi, 3
.exit:
    mov eax, 60
    syscall
