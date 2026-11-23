; ============================================================
; see_fuzz.asm - oracle fuzz harness pre bitboard SEE
; Build: python3 tests/tuning/see_oracle_fuzz.py [seed] [count]
;        nasm -f elf64 -I src/ tests/see_fuzz.asm -o /tmp/see_fuzz.o
;        ld /tmp/see_fuzz.o /tmp/see_new.o obj/position.o -o /tmp/see_fuzz
; Vystup: "FAIL i got expected" riadky + "fails=N" na konci; exit = N
; ============================================================

%include "chess.inc"

DEFAULT REL

extern see
extern pos_bb_init, pos_magics_init

global promo_pieces
promo_pieces: db 0, QUEEN, ROOK, BISHOP, KNIGHT

section .bss
global board, side
board:      resb 64
side:       resb 1
fail_count: resd 1

section .text
global _start

print_write:                ; rsi=buf, rdx=len
    mov rax, 1
    mov rdi, 1
    syscall
    ret

print_int:                  ; eax = cislo (signed)
    push rbx
    push r8
    xor r8d, r8d
    sub rsp, 32
    mov rbx, rsp
    add rbx, 31
    mov byte [rbx], 0
    test eax, eax
    jns .pos
    neg eax
    mov r8d, 1
.pos:
    mov ecx, 10
.digit:
    xor edx, edx
    div ecx
    add dl, '0'
    dec rbx
    mov [rbx], dl
    test eax, eax
    jnz .digit
    test r8d, r8d
    jz .nosign
    dec rbx
    mov byte [rbx], '-'
.nosign:
    mov rsi, rbx
    mov rdx, rsp
    add rdx, 31
    sub rdx, rbx
    call print_write
    add rsp, 32
    pop r8
    pop rbx
    ret

print_cstr:                 ; rdi = z-terminated
    push rsi
    push rdx
    mov rsi, rdi
    xor rdx, rdx
.len:
    cmp byte [rsi + rdx], 0
    je .go
    inc rdx
    jmp .len
.go:
    call print_write
    pop rdx
    pop rsi
    ret

_start:
    mov dword [fail_count], 0
    call pos_magics_init
    xor r12d, r12d
    lea r15, [case_ptrs]

.loop:
    cmp r12d, CASE_COUNT
    jge .done
    mov r13, [r15 + r12*8]      ; case ptr
    ; kopiruj board + side
    lea rdi, [board]
    mov rsi, r13
    mov ecx, 64
.copy:
    mov al, [rsi]
    mov [rdi], al
    inc rsi
    inc rdi
    dec ecx
    jnz .copy
    mov al, [r13 + 64]
    mov [side], al
    call pos_bb_init

    movzx eax, word [r13 + 65]
    call see
    mov r14d, eax
    cmp r14d, dword [r13 + 67]
    je .next

    inc dword [fail_count]
    lea rdi, [msg_fail]
    call print_cstr
    mov eax, r12d
    call print_int
    lea rdi, [msg_sp]
    call print_cstr
    mov eax, r14d
    call print_int
    lea rdi, [msg_sp]
    call print_cstr
    mov eax, dword [r13 + 67]
    call print_int
    lea rdi, [msg_nl]
    call print_cstr
.next:
    inc r12d
    jmp .loop

.done:
    lea rdi, [msg_fails]
    call print_cstr
    mov eax, [fail_count]
    call print_int
    lea rdi, [msg_nl]
    call print_cstr
    mov eax, SYS_EXIT
    mov edi, [fail_count]
    syscall

section .rodata
msg_fail:  db "FAIL ", 0
msg_sp:    db " ", 0
msg_nl:    db 10, 0
msg_fails: db "fails=", 0

; stuby pre position.o (pos_validate diagnostika sa nevola)
global write_cstr, print_number, print_newline
write_cstr:
print_number:
print_newline:
    ret

%include "/tmp/see_cases.inc"
