; ============================================================
; smp.asm - Perzistentny Lazy SMP pool helper procesov
; Helperi su vytvoreni cez clone(SIGCHLD) bez CLONE_VM (vlastny COW BSS)
; a ziju napriec searchmi ('go'), kym ich nezrusi zmena Threads alebo quit.
; Zdielaju len TT (MAP_SHARED) a tuto 4 KB kontrolnu stranku (MAP_SHARED):
;   +0   byte  stop flag
;   +8   qword agregovane helper uzly
;   +16  dword job_gen (futex slovo, 4B zarovnane)
;   +24  qword cmd (0 = idle, 1 = job ready, 2 = pool shutdown)
;   +64..+71 byte sloty 1..7: 1 = helper idle, 0 = busy/nestartovany
;   +256 board[64], +320 dword side/castle/ep/halfmove, +324 word fullmove
;   +336 qword hash_count, +344 hash_history (256x qword)
;   +2400 search_limits (9x qword = 72 B)
; Worker sa pred jobom synchronizuje na vsetky sloty == 1 (idle), potom
; zapise payload, zvysi job_gen a futex-wake-ne helperov. Helper sam
; skopiruje payload do svojho BSS, posyncuje bitboardy/NNUE/hash a bezi ID.
; Koniec searchu hlavneho vlakna len nastavi stop=1 (bez wait4 na bestmove).
; ============================================================

%include "chess.inc"

DEFAULT REL

%define SYS_MMAP        9
%define SYS_MUNMAP      11
%define SYS_PRCTL       157
%define SYS_FUTEX       202
%define PROT_RW         3        ; PROT_READ|PROT_WRITE
%define MAP_SH_ANON     0x21     ; MAP_SHARED|MAP_ANONYMOUS
%define MAP_ANON        0x22     ; MAP_PRIVATE(0x02)|MAP_ANONYMOUS(0x20) = 34
%define SIGCHLD         17
%define PR_SET_PDEATHSIG 1
%define SIGKILL_NUM     9
%define FUTEX_WAIT      0
%define FUTEX_WAKE      1

%define CMD_JOB         1
%define CMD_SHUTDOWN    2

%define SMP_MAX_WORKERS 7
%define SMP_STACK_SIZE  (8*1024*1024)

section .bss
smp_status: resd 1
smp_timespec: resq 2
smp_stack_tops: resq SMP_MAX_WORKERS   ; topy mmap stackov pre shutdown/unmap

section .text

global smp_init, smp_clear_stop, smp_check_stop, smp_signal_stop
global smp_spawn_helpers, smp_stop_and_reap, smp_worker_main, smp_pool_shutdown
extern smp_shared, smp_child_count
extern uci_threads, uci_stop_flag
extern search_best_move, search_last_score, nodes_searched, asp_use
extern smp_worker_mode, smp_child_pids, search_limits
extern board, fullmove, hash_history, hash_count
extern pos_sync_from_board, compute_hash

; ============================================================
; smp_init - vytvor (alebo zrecykluj) MAP_SHARED stranku
; ============================================================
smp_init:
    cmp qword [smp_shared], 0
    jne .clear
    mov rax, SYS_MMAP
    xor rdi, rdi
    mov rsi, 4096
    mov rdx, PROT_RW
    mov r10, MAP_SH_ANON
    mov r8, -1
    xor r9, r9
    syscall
    cmp rax, -4096
    ja .fail            ; chyba: shared stop nepojde, SMP sa vypne
    mov [smp_shared], rax
.clear:
    mov rax, [smp_shared]
    mov byte [rax], 0
.fail:
    ret

; ============================================================
; smp_clear_stop - vynuluj stop flag pre novy search
; ============================================================
smp_clear_stop:
    mov rax, [smp_shared]
    test rax, rax
    jz .done
    mov byte [rax], 0
    mov qword [rax + 8], 0      ; vynuluj agregovane helper uzly z predch. searchu
.done:
    ret

; ============================================================
; smp_check_stop - eax=1 ak helperi/hlavny proces signalizoval stop
; ============================================================
smp_check_stop:
    mov rax, [smp_shared]
    test rax, rax
    jz .no
    cmp byte [rax], 0
    je .no
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; ============================================================
; smp_signal_stop - nastav stop pre vsetky helper procesy
; ============================================================
smp_signal_stop:
    mov rax, [smp_shared]
    test rax, rax
    jz .done
    mov byte [rax], 1
.done:
    ret

; ============================================================
; pool_wait_idle - caka kym vsetky bezne sloty 1..child_count budu == 1
; Vystup: eax=1 ak idle, eax=0 pri timeout guardu. Clobber: rax,rcx,rdx,r9.
; ============================================================
pool_wait_idle:
    mov r9, 2000000000          ; bezpecnostny strop proti nekonecnemu spinu
.scan:
    mov rcx, [smp_shared]
    mov edx, 1
.inner:
    cmp edx, [smp_child_count]
    jg .all_ok
    cmp byte [rcx + rdx + 64], 1
    jne .not_yet
    inc edx
    jmp .inner
.not_yet:
    pause
    dec r9
    jnz .scan
    xor eax, eax
    ret
.all_ok:
    mov eax, 1
    ret

; ============================================================
; smp_spawn_helpers - ensure pool velkosti (uci_threads-1) + dispatch jobu
; Zachovava povodne meno volane z uci_go. Pri Threads=1 nic nerobi.
; ============================================================
smp_spawn_helpers:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8                  ; 16B alignment pred call
    cmp qword [smp_shared], 0
    je .done
    mov eax, [uci_threads]
    cmp eax, 8
    jle .t_ok
    mov eax, 8
.t_ok:
    dec eax                     ; pozadovany pocet workerov (0..7)
    mov r13d, eax
    cmp [smp_child_count], r13d
    je .size_ok
    call smp_pool_shutdown      ; pocet sa zmenil (okno 'go threads') -> novy pool
    mov rcx, [smp_shared]
    mov qword [rcx + 64], 0
    mov qword [rcx + 24], 0
    mov dword [rcx + 16], 0
.size_ok:
    test r13d, r13d
    jz .done
    cmp dword [smp_child_count], 0
    jne .pool_ready
    mov r12d, 1
.spawn_loop:
    cmp r12d, r13d
    jg .pool_ready
    mov rax, SYS_MMAP
    xor rdi, rdi
    mov rsi, SMP_STACK_SIZE
    mov rdx, PROT_RW
    mov r10, MAP_ANON
    mov r8, -1
    xor r9, r9
    syscall
    cmp rax, -4096
    ja .pool_ready              ; mmap zlyhal: pokracujeme s menej helpermi
    lea rbx, [rax + SMP_STACK_SIZE]
    mov [smp_stack_tops + r12*8 - 8], rbx
    mov rax, SYS_CLONE
    mov rdi, SIGCHLD
    mov rsi, rbx
    xor rdx, rdx
    xor r10, r10
    xor r8, r8
    syscall
    test rax, rax
    js .pool_ready              ; clone zlyhal: menej helperov
    jz .child_spawned
    mov [smp_child_pids + r12*8], rax
    inc dword [smp_child_count]
    inc r12d
    jmp .spawn_loop
.child_spawned:
    mov edi, r12d               ; worker index do rdi pre smp_worker_main
    jmp smp_worker_main         ; worker nikdy nevracia

.pool_ready:
    call pool_wait_idle         ; vsetky predch. joby doverchane, ziadne cudzie zapisy
    test eax, eax
    jz .done
    mov r14, [smp_shared]
    mfence
    mov byte [r14], 0           ; stop=0 az ked vsetci helperi spia na futexe
    mov qword [r14 + 8], 0      ; agregovane uzly od zaciatku tohto jobu
    lea rsi, [board]
    lea rdi, [r14 + 256]
    mov ecx, 8
    rep movsq
    mov eax, [board + 64]       ; side, castle, enpassant, halfmove
    mov [r14 + 320], eax
    movzx eax, word [fullmove]
    mov [r14 + 324], ax
    mov rax, [hash_count]
    mov [r14 + 336], rax
    lea rsi, [hash_history]
    lea rdi, [r14 + 344]
    mov ecx, 256
    rep movsq
    lea rsi, [search_limits]
    lea rdi, [r14 + 2400]
    mov ecx, 9
    rep movsq
    mov qword [r14 + 24], CMD_JOB
    mfence
    lock inc dword [r14 + 16]   ; job_gen++ (publikuje payload atomicky)
    mov eax, SYS_FUTEX
    lea rdi, [r14 + 16]
    mov esi, FUTEX_WAKE
    mov edx, 0x7fffffff         ; zobud vsetkych cakajucich
    xor r10d, r10d
    xor r8d, r8d
    xor r9d, r9d
    syscall
.done:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ============================================================
; smp_worker_main - perzistentny helper (vlastny BSS, vlastny stack)
; rdi = worker index 1..7. Caka na futexe na job_gen, po kazdom jobe
; sa vracia do idle slucky a zaspava (0 CPU v idle, 0 blokovania v rodičovi).
; ============================================================
smp_worker_main:
    mov r12, rdi                ; worker index (uloz pred prctl syscallom)
    mov eax, SYS_PRCTL          ; ak rodic zomrie, kernel posle SIGKILL aj helperom
    mov edi, PR_SET_PDEATHSIG
    mov esi, SIGKILL_NUM
    xor edx, edx
    xor r10d, r10d
    xor r8d, r8d
    syscall
    mov ebx, r12d               ; rbx = worker index (1..7)
    xor r13d, r13d              ; r13d = local_gen (pool pri spawne ma job_gen=0)
    mov dword [smp_worker_mode], 1
    and rsp, -16                ; 16B alignment pred vsetkymi call (rsp z mmap topu)

.idle_loop:
    mov rcx, [smp_shared]
    cmp qword [rcx + 24], CMD_SHUTDOWN
    je .exit_clean
    mov eax, [rcx + 16]         ; aktualny job_gen
    cmp eax, r13d
    jne .start_job
    ; rovnaka generacia = cakame na novy job; oznac slot idle az teraz
    mov byte [rcx + rbx + 64], 1
    mov eax, SYS_FUTEX
    lea rdi, [rcx + 16]
    xor esi, esi                ; FUTEX_WAIT
    mov edx, r13d               ; ocakavana hodnota local_gen (ziadny lost wakeup)
    xor r10d, r10d              ; bez timeoutu
    xor r8d, r8d
    xor r9d, r9d
    syscall                     ; EINTR/EAGAIN su v poriadku, loop re-readne gen
    jmp .idle_loop

.start_job:
    mov r13d, eax               ; local_gen = nova generacia
    cmp qword [rcx + 24], CMD_JOB
    jne .idle_loop
    mov byte [rcx + rbx + 64], 0
    ; prenos pozicie a limitov do privatneho BSS helpera (r14 = shared base)
    mov r14, rcx
    lea rsi, [r14 + 256]
    lea rdi, [board]
    mov ecx, 8
    rep movsq
    mov eax, [r14 + 320]
    mov [board + 64], eax       ; side, castle, enpassant, halfmove
    movzx eax, word [r14 + 324]
    mov [fullmove], ax
    mov rax, [r14 + 336]
    mov [hash_count], rax
    lea rsi, [r14 + 344]
    lea rdi, [hash_history]
    mov ecx, 256
    rep movsq
    lea rsi, [r14 + 2400]
    lea rdi, [search_limits]
    mov ecx, 9
    rep movsq
    call pos_sync_from_board    ; pos_bb_init + inc nnue3_epoch (invalidacia NNUE acc)
    call compute_hash           ; position_hash
    ; KRITICKE pre perzistentny BSS: search pri stop/limite nastavuje privatny
    ; uci_stop_flag=1 (v starych COW helperoch z clonu bol vzdy 0). Bez vynulovania
    ; by kazdy dalsi job okamzite abortol na 0 uzlov.
    mov byte [uci_stop_flag], 0
    mov r12, 1                  ; hlbka pre ID slucku
.id_loop:
    call smp_check_stop
    test eax, eax
    jnz .job_done
    ; hard time limit (vlastna kopia search_limits; r13=local_gen sa NESMIE prepisat)
    movzx eax, byte [search_limits + 0]
    cmp eax, 3                  ; infinite
    je .no_limit
    cmp eax, 4                  ; ponder
    je .no_limit
    mov rax, [search_limits + 64]   ; hard_limit ms
    test rax, rax
    jz .no_limit
    mov rax, SYS_CLOCK_GETTIME
    mov rdi, CLOCK_MONOTONIC
    lea rsi, [smp_timespec]
    syscall
    test rax, rax
    js .no_limit
    mov rax, [smp_timespec]
    imul rax, 1000
    mov r15, rax
    mov rax, [smp_timespec + 8]
    mov rcx, 1000000
    xor rdx, rdx
    div rcx
    add rax, r15
    sub rax, [search_limits + 48]   ; elapsed ms
    cmp rax, [search_limits + 64]
    jge .job_done
.no_limit:
    mov dword [asp_use], 0          ; helper bez aspiration window
    mov qword [nodes_searched], 0
    mov rdi, r12
    call search_best_move
    ; agreguj uzly dokoncenej iteracie do zdielanej stranky (+8)
    mov rcx, [smp_shared]
    test rcx, rcx
    jz .no_agg
    mov rax, [nodes_searched]
    lock add [rcx + 8], rax
.no_agg:
    inc r12
    cmp r12, 64
    jle .id_loop
.job_done:
    mfence                      ; agregacia uzlov viditelna pred slot=1 v idle_loop
    jmp .idle_loop
.exit_clean:
    mov eax, SYS_EXIT
    xor edi, edi
    syscall

; ============================================================
; smp_stop_and_reap - teraz NE BLOKUJUCE ukoncenie jobu pre hlavny thread:
; len nastavi shared stop=1. Helperi dohruju/bezpecne ukoncia search a sami
; zaspia na futexe; ziaden wait4/munmap pred bestmove. Skutocny reap len
; v smp_pool_shutdown (zmena Threads / quit / resize poolu).
; ============================================================
smp_stop_and_reap:
    jmp smp_signal_stop

; ============================================================
; smp_pool_shutdown - korektne zastavi, pocka (wait4) a uvolni vsetkych
; workerov poolu + ich stacky. Bezpecne volatelne aj pri prazdnom pooli.
; ============================================================
smp_pool_shutdown:
    push rbx
    push r12
    push r13
    cmp qword [smp_shared], 0
    je .done
    cmp dword [smp_child_count], 0
    jle .done
    call smp_signal_stop        ; zastav aj pripadne bezuce searchy helperov
    mov rcx, [smp_shared]
    mov qword [rcx + 24], CMD_SHUTDOWN
    mfence
    mov eax, SYS_FUTEX
    lea rdi, [rcx + 16]
    mov esi, FUTEX_WAKE
    mov edx, 0x7fffffff
    xor r10d, r10d
    xor r8d, r8d
    xor r9d, r9d
    syscall
    mov ebx, 1
.reap_loop:
    cmp ebx, SMP_MAX_WORKERS
    jg .cleanup
    mov r12, [smp_child_pids + rbx*8]
    test r12, r12
    jz .next
.wait_again:
    mov eax, SYS_WAIT4
    mov rdi, r12
    lea rsi, [smp_status]
    xor edx, edx
    xor r10d, r10d
    syscall
    cmp rax, -4                 ; EINTR -> skus znova ten isty pid
    je .wait_again
    mov qword [smp_child_pids + rbx*8], 0
    mov rsi, [smp_stack_tops + rbx*8 - 8]
    test rsi, rsi
    jz .next
    mov rax, SYS_MUNMAP
    lea rdi, [rsi - SMP_STACK_SIZE]
    mov esi, SMP_STACK_SIZE
    syscall
    mov qword [smp_stack_tops + rbx*8 - 8], 0
.next:
    inc ebx
    jmp .reap_loop
.cleanup:
    mov dword [smp_child_count], 0
    mov rcx, [smp_shared]
    mov qword [rcx + 24], 0
    mov dword [rcx + 16], 0
    mov qword [rcx + 64], 0
    mov qword [rcx + 8], 0
.done:
    pop r13
    pop r12
    pop rbx
    ret
