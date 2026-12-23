; Copyright (c) 2025 Vladimir Sadov
;
; Permission is hereby granted, free of charge, to any person
; obtaining a copy of this software and associated documentation
; files (the "Software"), to deal in the Software without
; restriction, including without limitation the rights to use,
; copy, modify, merge, publish, distribute, sublicense, and/or sell
; copies of the Software, and to permit persons to whom the
; Software is furnished to do so, subject to the following
; conditions:
;
; The above copyright notice and this permission notice shall be
; included in all copies or substantial portions of the Software.
;
; THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
; EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES
; OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
; NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
; HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
; WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
; FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR
; OTHER DEALINGS IN THE SOFTWARE.
;
; SatoriEscapeStub.asm
;

; NB: This is also built for the standalone GC, which has no assembler macros to include, other than what the SDK has.
#include "ksarm64.h"

    EXTERN SatoriEscapeWorker

    TEXTAREA

    MACRO
        STORE_VECTORS $Base

        stp     q0,  q1,  [$Base, #(16 * 0)]
        stp     q2,  q3,  [$Base, #(16 * 2)]
        stp     q4,  q5,  [$Base, #(16 * 4)]
        stp     q6,  q7,  [$Base, #(16 * 6)]
        stp     q8,  q9,  [$Base, #(16 * 8)]
        stp     q10, q11, [$Base, #(16 * 10)]
        stp     q12, q13, [$Base, #(16 * 12)]
        stp     q14, q15, [$Base, #(16 * 14)]
        stp     q16, q17, [$Base, #(16 * 16)]
        stp     q18, q19, [$Base, #(16 * 18)]
        stp     q20, q21, [$Base, #(16 * 20)]
        stp     q22, q23, [$Base, #(16 * 22)]
        stp     q24, q25, [$Base, #(16 * 24)]
        stp     q26, q27, [$Base, #(16 * 26)]
        stp     q28, q29, [$Base, #(16 * 28)]
        stp     q30, q31, [$Base, #(16 * 30)]
    MEND

    MACRO
        LOAD_VECTORS $Base

        ldp     q0,  q1,  [$Base, #(16 * 0)]
        ldp     q2,  q3,  [$Base, #(16 * 2)]
        ldp     q4,  q5,  [$Base, #(16 * 4)]
        ldp     q6,  q7,  [$Base, #(16 * 6)]
        ldp     q8,  q9,  [$Base, #(16 * 8)]
        ldp     q10, q11, [$Base, #(16 * 10)]
        ldp     q12, q13, [$Base, #(16 * 12)]
        ldp     q14, q15, [$Base, #(16 * 14)]
        ldp     q16, q17, [$Base, #(16 * 16)]
        ldp     q18, q19, [$Base, #(16 * 18)]
        ldp     q20, q21, [$Base, #(16 * 20)]
        ldp     q22, q23, [$Base, #(16 * 22)]
        ldp     q24, q25, [$Base, #(16 * 24)]
        ldp     q26, q27, [$Base, #(16 * 26)]
        ldp     q28, q29, [$Base, #(16 * 28)]
        ldp     q30, q31, [$Base, #(16 * 30)]
    MEND

;
; void SatoriEscapeStub(SatoriObject** dst, SatoriObject* src, SatoriRegion* region)
;
; The write barriers call this when a thread-local object escapes. (see SatoriRegion::m_escapeFunc)
; The JIT keeps values in the vector registers across a write barrier, and C++ code does not preserve all of them.
; The stub does, and it does the same for the integer registers that the barriers must not change, thus the barriers
; have nothing to save, other than lr. See SatoriEscapeWorker for what the stub relies on.
;
; The arguments are where the write barriers have them, this is not callable from C++.
;
; On entry:
;   x15 - src
;   x16 - region
;   (dst is not used and is not passed)
;
; On exit:
;   x0 - x11, x13 - x15 and all vector registers are preserved.
;   x12, x16, x17 and lr are trashed.
;
; NB: C++ code preserves only the lower halves of v8 - v15, and what is in there matters to the JIT in full.
; NB: Restoring a q register clears the rest of the SVE register, when SVE is wider than 128 bits. The JIT does not use SVE then,
;     unless DOTNET_JitUseScalableVectorT is set in a Checked or Debug build.
;
    NESTED_ENTRY SatoriEscapeStub
        PROLOG_SAVE_REG_PAIR fp, lr, #-144!

        stp     x0,  x1,  [fp, #16]
        stp     x2,  x3,  [fp, #32]
        stp     x4,  x5,  [fp, #48]
        stp     x6,  x7,  [fp, #64]
        stp     x8,  x9,  [fp, #80]
        stp     x10, x11, [fp, #96]
        stp     x13, x14, [fp, #112]
        str     x15,      [fp, #128]
        sub     sp, sp, #512
        STORE_VECTORS sp

        mov     x1, x15
        mov     x2, x16
        bl      SatoriEscapeWorker

        LOAD_VECTORS sp
        ldp     x0,  x1,  [fp, #16]
        ldp     x2,  x3,  [fp, #32]
        ldp     x4,  x5,  [fp, #48]
        ldp     x6,  x7,  [fp, #64]
        ldp     x8,  x9,  [fp, #80]
        ldp     x10, x11, [fp, #96]
        ldp     x13, x14, [fp, #112]
        ldr     x15,      [fp, #128]

        EPILOG_STACK_RESTORE
        EPILOG_RESTORE_REG_PAIR fp, lr, #144!
        EPILOG_RETURN
    NESTED_END SatoriEscapeStub

#ifdef _DEBUG

    EXTERN SatoriEscapeCheckFailed
    EXTERN g_satoriEscapeCheckPattern

; Trashes x16 and x17.
    MACRO
        CHECK_VECTOR $N

        ldr     x16, [x12, #($N * 16)]
        umov    x17, v$N..d[0]
        cmp     x16, x17
        ldr     x16, [x12, #($N * 16 + 8)]
        umov    x17, v$N..d[1]
        ccmpeq  x16, x17, #0
        mov     w16, #$N
        bne     Failed
    MEND

    MACRO
        CHECK_VECTORS $N0, $N1, $N2, $N3, $N4, $N5, $N6, $N7

        CHECK_VECTOR $N0
        CHECK_VECTOR $N1
        CHECK_VECTOR $N2
        CHECK_VECTOR $N3
        CHECK_VECTOR $N4
        CHECK_VECTOR $N5
        CHECK_VECTOR $N6
        CHECK_VECTOR $N7
    MEND

;
; void SatoriEscapeCheckStub128(SatoriObject** dst, SatoriObject* src, SatoriRegion* region)
;
; Used instead of SatoriEscapeStub in Checked and Debug builds, to verify that SatoriEscapeStub and the code that it calls
; preserve the vector registers. The registers are filled with a pattern (g_satoriEscapeCheckPattern) for the call,
; since a change of a register that the caller does not use would not be noticed otherwise.
; The entry and exit conditions are the same as for SatoriEscapeStub.
;
    NESTED_ENTRY SatoriEscapeCheckStub128
        PROLOG_SAVE_REG_PAIR fp, lr, #-16!

        sub     sp, sp, #512
        STORE_VECTORS sp
        adrp    x12, g_satoriEscapeCheckPattern
        add     x12, x12, g_satoriEscapeCheckPattern
        LOAD_VECTORS x12

        bl      SatoriEscapeStub

        adrp    x12, g_satoriEscapeCheckPattern
        add     x12, x12, g_satoriEscapeCheckPattern
        CHECK_VECTORS 0, 1, 2, 3, 4, 5, 6, 7
        CHECK_VECTORS 8, 9, 10, 11, 12, 13, 14, 15
        CHECK_VECTORS 16, 17, 18, 19, 20, 21, 22, 23
        CHECK_VECTORS 24, 25, 26, 27, 28, 29, 30, 31
        LOAD_VECTORS sp

        EPILOG_STACK_RESTORE
        EPILOG_RESTORE_REG_PAIR fp, lr, #16!
        EPILOG_RETURN

Failed
        mov     w0, w16
        bl      SatoriEscapeCheckFailed
        EMIT_BREAKPOINT
    NESTED_END SatoriEscapeCheckStub128

#endif ; _DEBUG

    END
