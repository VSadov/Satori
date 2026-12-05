// Licensed to the .NET Foundation under one or more agreements.
// The .NET Foundation licenses this file to you under the MIT license.

#include "asmconstants.h"
#include "unixasmmacros.inc"
#include "patchedcodeconstants.h"
#include "satoriconstants.h"

// On Apple platforms we emit the whole patched region as single function
// with .alt_entry labels for individual write barrier helpers. This ensures
// the linker doesn't relocate or split the code and treats it as single
// atom. We also need to be careful to produce the correct unwinding
// information.

//-----------------------------------------------------------------------------
// The following Macros help in WRITE_BARRIER Implementations
// WRITE_BARRIER_ENTRY
//
// Declare the start of a write barrier function. Use similarly to NESTED_ENTRY. This is the only legal way
// to declare a write barrier function.
//
.macro WRITE_BARRIER_ENTRY name
#if defined(__APPLE__)
    // .cfi_startproc/.cfi_endproc is workaround for https://github.com/dotnet/runtime/issues/119005
    .cfi_endproc
    .p2align        2
    .alt_entry C_FUNC(\name)
    .private_extern C_FUNC(\name)
C_FUNC(\name):
    .cfi_startproc
#else
    LEAF_ENTRY \name, _TEXT
#endif
.endm

// WRITE_BARRIER_END
//
// The partner to WRITE_BARRIER_ENTRY, used like NESTED_END.
//
.macro WRITE_BARRIER_END name
#if defined(__APPLE__)
    // .cfi_startproc/.cfi_endproc is workaround for https://github.com/dotnet/runtime/issues/119005
    .cfi_endproc
    .alt_entry C_FUNC(\name\()_End)
    .private_extern C_FUNC(\name\()_End)
C_FUNC(\name\()_End):
    .cfi_startproc
    // make sure this symbol gets its own address
    nop
#else
    LEAF_END_MARKED \name, _TEXT
#endif
.endm

.balign 64  // Align to power of two at least as big as patchable literal pool so that it fits optimally in cache line
//------------------------------------------
// Start of the writeable code region
#if defined(__APPLE__)
    .global C_FUNC(JIT_PatchedCodeStart)
C_FUNC(JIT_PatchedCodeStart):
    .cfi_startproc
    ret  lr
#else
LEAF_ENTRY JIT_PatchedCodeStart, _TEXT
    ret  lr
LEAF_END JIT_PatchedCodeStart, _TEXT
#endif

//-----------------------------------------------------------------------------
#ifndef FEATURE_SATORI_GC

//-----------------------------------------------------------------------------
// Simple WriteBarriers
// void JIT_CheckedWriteBarrier(Object** dst, Object* src)
// On entry:
//   x14  : the destination address (LHS of the assignment)
//   x15  : the object reference (RHS of the assignment)
//
// On exit:
//   x12  : trashed
//   x14  : preserved (the destination address is not modified)
//   x15  : trashed
//   x17  : trashed (ip1)
//
WRITE_BARRIER_ENTRY JIT_CheckedWriteBarrier
    ldr  x12,  LOCAL_LABEL(wbs_lowest_address)
    ldr  x17,  LOCAL_LABEL(wbs_highest_address)
    cmp  x14,  x12
    ccmp x14,  x17, #0x2, hs
    bhs  LOCAL_LABEL(NotInHeap)

    b C_FUNC(JIT_WriteBarrier)

LOCAL_LABEL(NotInHeap):
    str  x15, [x14]
    ret  lr
WRITE_BARRIER_END JIT_CheckedWriteBarrier

//-----------------------------------------------------------------------------
// void JIT_WriteBarrier(Object** dst, Object* src)
//
// Empty function which at runtime is patched with one of the JIT_WriteBarrier_
// functions below.
//
// On entry:
//   x14  : the destination address (LHS of the assignment)
//   x15  : the object reference (RHS of the assignment)
//
// On exit:
//   x12  : trashed
//   x14  : preserved (the destination address is not modified)
//   x15  : trashed
//   x17  : trashed (ip1)
//
WRITE_BARRIER_ENTRY JIT_WriteBarrier
    // This must be greater than the largest JIT_WriteBarrier_ function.
    .space JIT_WriteBarrier_Size, 0
WRITE_BARRIER_END JIT_WriteBarrier

//-----------------------------------------------------------------------------
// JIT_WriteBarrier_Table
// 
// Patchable literal pool
//
    .balign 64  // Align to power of two at least as big as patchable literal pool so that it fits optimally in cache line
WRITE_BARRIER_ENTRY JIT_WriteBarrier_Table
PATCH_LABEL JIT_WriteBarrier_Patch_Label_CardTable
    .quad 0
PATCH_LABEL JIT_WriteBarrier_Patch_Label_CardBundleTable
    .quad 0
PATCH_LABEL JIT_WriteBarrier_Patch_Label_WriteWatchTable
    .quad 0
PATCH_LABEL JIT_WriteBarrier_Patch_Label_Lower
    .quad 0
PATCH_LABEL JIT_WriteBarrier_Patch_Label_Upper
    .quad 0
LOCAL_LABEL(wbs_lowest_address):
PATCH_LABEL JIT_WriteBarrier_Patch_Label_LowestAddress
    .quad 0
LOCAL_LABEL(wbs_highest_address):
PATCH_LABEL JIT_WriteBarrier_Patch_Label_HighestAddress
    .quad 0
PATCH_LABEL JIT_WriteBarrier_Patch_Label_RegionToGeneration
    .quad 0
PATCH_LABEL JIT_WriteBarrier_Patch_Label_RegionShr
    .quad 0
#ifdef WRITE_BARRIER_CHECK
PATCH_LABEL JIT_WriteBarrier_Patch_Label_GCShadow
    .quad 0
PATCH_LABEL JIT_WriteBarrier_Patch_Label_GCShadowEnd
    .quad 0
#endif
WRITE_BARRIER_END JIT_WriteBarrier_Table

// ------------------------------------------------------------------
// End of the writeable code region
#if defined(__APPLE__)
    .private_extern C_FUNC(JIT_PatchedCodeLast)
    .alt_entry C_FUNC(JIT_PatchedCodeLast)
C_FUNC(JIT_PatchedCodeLast):
    .cfi_endproc
    ret  lr
#else
LEAF_ENTRY JIT_PatchedCodeLast, _TEXT
    ret  lr
LEAF_END JIT_PatchedCodeLast, _TEXT
#endif


//-----------------------------------------------------------------------------
// The following Macros are used by the different JIT_WriteBarrier_ functions.
//
//

.macro WRITE_BARRIER_ENTRY_STUB start
FIXUP_LABEL(\start):
    stlr  x15, [x14]
.endm


.macro WRITE_BARRIER_SHADOW_UPDATE_STUB start
 #ifdef WRITE_BARRIER_CHECK
    // Update GC Shadow Heap

    // Do not perform the work if g_GCShadow is 0
    ldr  x12, JIT_WriteBarrier_Offset_GCShadow + FIXUP_LABEL(\start)
    cbz  x12, LOCAL_LABEL(ShadowUpdateEnd\@)

    // Compute address of shadow heap location:
    //   pShadow = g_GCShadow + (x14 - g_lowest_address)
    ldr  x17, JIT_WriteBarrier_Offset_LowestAddress + FIXUP_LABEL(\start)
    sub  x17, x14, x17
    add  x12, x17, x12

    // if (pShadow >= g_GCShadowEnd) goto end
    ldr  x17, JIT_WriteBarrier_Offset_GCShadowEnd + FIXUP_LABEL(\start)
    cmp  x12, x17
    bhs  LOCAL_LABEL(ShadowUpdateEnd\@)

    // *pShadow = x15
    str  x15, [x12]

    // Ensure that the write to the shadow heap occurs before the read from the GC heap so that race
    // conditions are caught by INVALIDGCVALUE.
    dmb  ish

    // if ([x14] == x15) goto end
    ldr  x17, [x14]
    cmp  x17, x15
    beq LOCAL_LABEL(ShadowUpdateEnd\@)

    // *pShadow = INVALIDGCVALUE (0xcccccccd)
    movz x17, #0xcccd
    movk x17, #0xcccc, LSL #16
    str  x17, [x12]
#endif
LOCAL_LABEL(ShadowUpdateEnd\@):
.endm


.macro WRITE_BARRIER_WRITE_WATCH_FOR_GC_HEAP_STUB start, exit
#ifdef FEATURE_USE_SOFTWARE_WRITE_WATCH_FOR_GC_HEAP
    // Update the write watch table if necessary
    ldr  x12, JIT_WriteBarrier_Offset_WriteWatchTable + FIXUP_LABEL(\start)
    add  x12, x12, x14, lsr #0xc  // SoftwareWriteWatch::AddressToTableByteIndexShift
    ldrb w17, [x12]
    cbnz x17, LOCAL_LABEL(WriteWatchForGCHeapEnd\@)
    mov  w17, #0xFF
    strb w17, [x12]
LOCAL_LABEL(WriteWatchForGCHeapEnd\@):
#endif
.endm


.macro WRITE_BARRIER_CHECK_EPHEMERAL_LOW_STUB start, exit
    // Branch to Exit if the reference is not in the ephemeral generations.
    ldr  x12, JIT_WriteBarrier_Offset_Lower + FIXUP_LABEL(\start)
    cmp  x15, x12
    blo  LOCAL_LABEL(\exit)
.endm


.macro WRITE_BARRIER_CHECK_EPHEMERAL_LOW_AND_HIGH_STUB start, exit
    // Branch to Exit if the reference is not in the ephemeral generations.
    ldr  x12, JIT_WriteBarrier_Offset_Lower + FIXUP_LABEL(\start)
    ldr  x17, JIT_WriteBarrier_Offset_Upper + FIXUP_LABEL(\start)
    cmp  x15, x12
    ccmp x15, x17, #0x2, hs
    bhs  LOCAL_LABEL(\exit)
.endm


.macro WRITE_BARRIER_REGION_CHECK_STUB start, exit
    // Calculate region generations
    ldr  x17, JIT_WriteBarrier_Offset_RegionToGeneration + FIXUP_LABEL(\start)
    ldr  w12, JIT_WriteBarrier_Offset_RegionShr + FIXUP_LABEL(\start)
    lsr  x15, x15, x12
    add  x15, x15, x17 // x15 = (RHS >> wbs_region_shr) + wbs_region_to_generation_table
    lsr  x12, x14, x12
    add  x12, x12, x17 // x12 = (LHS >> wbs_region_shr) + wbs_region_to_generation_table

    // Check whether the region we are storing into is gen 0 - nothing to do in this case
    ldrb w12, [x12]
    cbz  w12, LOCAL_LABEL(\exit)

    // Return if the new reference is not from old to young
    ldrb w15, [x15]
    cmp  w15, w12
    bhs  LOCAL_LABEL(\exit)
.endm


.macro WRITE_BARRIER_CHECK_BIT_REGIONS_CARD_TABLE_STUB start, exit
    // Check if we need to update the card table
    lsr w17, w14, 8
    and w17, w17, 7
    movz w15, 1
    lsl w17, w15, w17  // w17 = 1 << (LHS >> 8 && 7)
    ldr  x12, JIT_WriteBarrier_Offset_CardTable + FIXUP_LABEL(\start)
    add  x15, x12, x14, lsr #11
    ldrb w12, [x15]  // w12 = [(LHS >> 11) + g_card_table]
    tst  w12, w17
    bne  LOCAL_LABEL(\exit)

    // Atomically update the card table
    // Requires LSE, but the code is only compiled for 8.0
    .word 0x383131FF // stsetb w17, [x15]
.endm


.macro WRITE_BARRIER_CHECK_CARD_TABLE_STUB start, exit
    // Check if we need to update the card table
    ldr  x12, JIT_WriteBarrier_Offset_CardTable + FIXUP_LABEL(\start)
    add  x15, x12, x14, lsr #11
    ldrb w12, [x15]  // w12 = [(RHS >> 11) + g_card_table]
    cmp  x12, 0xFF
    beq  LOCAL_LABEL(\exit)

    // Update the card table
    mov  x12, 0xFF
    strb w12, [x15]
.endm


.macro WRITE_BARRIER_CHECK_CARD_BUNDLE_TABLE_STUB start, exit
#ifdef FEATURE_MANUALLY_MANAGED_CARD_BUNDLES
    // Check if we need to update the card bundle table
    ldr  x12, JIT_WriteBarrier_Offset_CardBundleTable + FIXUP_LABEL(\start)
    add  x15, x12, x14, lsr #21
    ldrb w12, [x15]
    cmp  x12, 0xFF
    beq  LOCAL_LABEL(\exit)

    // Update the card bundle
    mov  x12, 0xFF
    strb w12, [x15]
#endif
.endm


.macro WRITE_BARRIER_RETURN_STUB exit
LOCAL_LABEL(\exit):
    ret  lr
.endm

//-----------------------------------------------------------------------------
// void JIT_WriteBarrier_PreGrow64(Object** dst, Object* src)
//
// Skipped functionality:
//      Does not update the write watch table
//      Does not check wbs_ephemeral_high
//      No region checks
//
LEAF_ENTRY JIT_WriteBarrier_PreGrow64, _TEXT
    WRITE_BARRIER_ENTRY_STUB Start_PreGrow64
    WRITE_BARRIER_SHADOW_UPDATE_STUB Start_PreGrow64
    WRITE_BARRIER_CHECK_EPHEMERAL_LOW_STUB Start_PreGrow64, Exit_PreGrow64
    WRITE_BARRIER_CHECK_CARD_TABLE_STUB Start_PreGrow64, Exit_PreGrow64
    WRITE_BARRIER_CHECK_CARD_BUNDLE_TABLE_STUB Start_PreGrow64, Exit_PreGrow64
    WRITE_BARRIER_RETURN_STUB Exit_PreGrow64
LEAF_END_MARKED JIT_WriteBarrier_PreGrow64, _TEXT


//-----------------------------------------------------------------------------
// void JIT_WriteBarrier_PostGrow64(Object** dst, Object* src)
// 
// Skipped functionality:
//      Does not update the write watch table
//      No region checks
//
LEAF_ENTRY JIT_WriteBarrier_PostGrow64, _TEXT
    WRITE_BARRIER_ENTRY_STUB Start_PostGrow64
    WRITE_BARRIER_SHADOW_UPDATE_STUB Start_PostGrow64
    WRITE_BARRIER_CHECK_EPHEMERAL_LOW_AND_HIGH_STUB Start_PostGrow64, Exit_PostGrow64
    WRITE_BARRIER_CHECK_CARD_TABLE_STUB Start_PostGrow64, Exit_PostGrow64
    WRITE_BARRIER_CHECK_CARD_BUNDLE_TABLE_STUB Start_PostGrow64, Exit_PostGrow64
    WRITE_BARRIER_RETURN_STUB Exit_PostGrow64
LEAF_END_MARKED JIT_WriteBarrier_PostGrow64, _TEXT


//-----------------------------------------------------------------------------
// void JIT_WriteBarrier_SVR64(Object** dst, Object* src)
//
// SVR GC has multiple heaps, so it cannot provide one single ephemeral region to bounds check
// against, so we just skip the bounds checking all together and do our card table update unconditionally.
//
// Skipped functionality:
//      Does not update the write watch table
//      Does not check wbs_ephemeral_high or wbs_ephemeral_low
//      No region checks
//
LEAF_ENTRY JIT_WriteBarrier_SVR64, _TEXT
    WRITE_BARRIER_ENTRY_STUB Start_SVR64
    WRITE_BARRIER_SHADOW_UPDATE_STUB Start_SVR64
    WRITE_BARRIER_CHECK_CARD_TABLE_STUB Start_SVR64, Exit_SVR64
    WRITE_BARRIER_CHECK_CARD_BUNDLE_TABLE_STUB Start_SVR64, Exit_SVR64
    WRITE_BARRIER_RETURN_STUB Exit_SVR64
LEAF_END_MARKED JIT_WriteBarrier_SVR64, _TEXT


//-----------------------------------------------------------------------------
// void JIT_WriteBarrier_Byte_Region64(Object** dst, Object* src)
//
// Skipped functionality:
//      Does not update the write watch table
//      Bitwise updates for region checks
//
LEAF_ENTRY JIT_WriteBarrier_Byte_Region64, _TEXT
    WRITE_BARRIER_ENTRY_STUB Start_Byte_Region64
    WRITE_BARRIER_SHADOW_UPDATE_STUB Start_Byte_Region64
    WRITE_BARRIER_CHECK_EPHEMERAL_LOW_AND_HIGH_STUB Start_Byte_Region64, Exit_Byte_Region64
    WRITE_BARRIER_REGION_CHECK_STUB Start_Byte_Region64, Exit_Byte_Region64
    WRITE_BARRIER_CHECK_CARD_TABLE_STUB Start_Byte_Region64, Exit_Byte_Region64
    WRITE_BARRIER_CHECK_CARD_BUNDLE_TABLE_STUB Start_Byte_Region64, Exit_Byte_Region64
    WRITE_BARRIER_RETURN_STUB Exit_Byte_Region64
LEAF_END_MARKED JIT_WriteBarrier_Byte_Region64, _TEXT


//-----------------------------------------------------------------------------
// void JIT_WriteBarrier_Bit_Region64(Object** dst, Object* src)
//
// Skipped functionality:
//      Does not update the write watch table
//      Does not call check card table stub
//
LEAF_ENTRY JIT_WriteBarrier_Bit_Region64, _TEXT
    WRITE_BARRIER_ENTRY_STUB Start_Bit_Region64
    WRITE_BARRIER_SHADOW_UPDATE_STUB Start_Bit_Region64
    WRITE_BARRIER_CHECK_EPHEMERAL_LOW_AND_HIGH_STUB Start_Bit_Region64, Exit_Bit_Region64
    WRITE_BARRIER_REGION_CHECK_STUB Start_Bit_Region64, Exit_Bit_Region64
    WRITE_BARRIER_CHECK_BIT_REGIONS_CARD_TABLE_STUB Start_Bit_Region64, Exit_Bit_Region64
    WRITE_BARRIER_CHECK_CARD_BUNDLE_TABLE_STUB Start_Bit_Region64, Exit_Bit_Region64
    WRITE_BARRIER_RETURN_STUB Exit_Bit_Region64
LEAF_END_MARKED JIT_WriteBarrier_Bit_Region64, _TEXT


//-----------------------------------------------------------------------------
// void JIT_WriteBarrier_WriteWatch_PreGrow64(Object** dst, Object* src)
//
// Skipped functionality:
//      Does not check wbs_ephemeral_high
//      No region checks
//
LEAF_ENTRY JIT_WriteBarrier_WriteWatch_PreGrow64, _TEXT
    WRITE_BARRIER_ENTRY_STUB Start_WriteWatch_PreGrow64
    WRITE_BARRIER_SHADOW_UPDATE_STUB Start_WriteWatch_PreGrow64
    WRITE_BARRIER_WRITE_WATCH_FOR_GC_HEAP_STUB Start_WriteWatch_PreGrow64, Exit_WriteWatch_PreGrow64
    WRITE_BARRIER_CHECK_EPHEMERAL_LOW_STUB Start_WriteWatch_PreGrow64, Exit_WriteWatch_PreGrow64
    WRITE_BARRIER_CHECK_CARD_TABLE_STUB Start_WriteWatch_PreGrow64, Exit_WriteWatch_PreGrow64
    WRITE_BARRIER_CHECK_CARD_BUNDLE_TABLE_STUB Start_WriteWatch_PreGrow64, Exit_WriteWatch_PreGrow64
    WRITE_BARRIER_RETURN_STUB Exit_WriteWatch_PreGrow64
LEAF_END_MARKED JIT_WriteBarrier_WriteWatch_PreGrow64, _TEXT


//-----------------------------------------------------------------------------
// void JIT_WriteBarrier_WriteWatch_PostGrow64(Object** dst, Object* src)
// 
// Skipped functionality:
//      No region checks
//
LEAF_ENTRY JIT_WriteBarrier_WriteWatch_PostGrow64, _TEXT
    WRITE_BARRIER_ENTRY_STUB Start_WriteWatch_PostGrow64
    WRITE_BARRIER_SHADOW_UPDATE_STUB Start_WriteWatch_PostGrow64
    WRITE_BARRIER_WRITE_WATCH_FOR_GC_HEAP_STUB Start_WriteWatch_PostGrow64, Exit_WriteWatch_PostGrow64
    WRITE_BARRIER_CHECK_EPHEMERAL_LOW_AND_HIGH_STUB Start_WriteWatch_PostGrow64, Exit_WriteWatch_PostGrow64
    WRITE_BARRIER_CHECK_CARD_TABLE_STUB Start_WriteWatch_PostGrow64, Exit_WriteWatch_PostGrow64
    WRITE_BARRIER_CHECK_CARD_BUNDLE_TABLE_STUB Start_WriteWatch_PostGrow64, Exit_WriteWatch_PostGrow64
    WRITE_BARRIER_RETURN_STUB Exit_WriteWatch_PostGrow64
LEAF_END_MARKED JIT_WriteBarrier_WriteWatch_PostGrow64, _TEXT


//-----------------------------------------------------------------------------
// void JIT_WriteBarrier_WriteWatch_SVR64(Object** dst, Object* src)
//
// SVR GC has multiple heaps, so it cannot provide one single ephemeral region to bounds check
// against, so we just skip the bounds checking all together and do our card table update unconditionally.
//
// Skipped functionality:
//      Does not check wbs_ephemeral_high or wbs_ephemeral_low
//      No region checks
//
LEAF_ENTRY JIT_WriteBarrier_WriteWatch_SVR64, _TEXT
    WRITE_BARRIER_ENTRY_STUB Start_WriteWatch_SVR64
    WRITE_BARRIER_SHADOW_UPDATE_STUB Start_WriteWatch_SVR64
    WRITE_BARRIER_WRITE_WATCH_FOR_GC_HEAP_STUB Start_WriteWatch_SVR64, Exit_WriteWatch_SVR64
    WRITE_BARRIER_CHECK_CARD_TABLE_STUB Start_WriteWatch_SVR64, Exit_WriteWatch_SVR64
    WRITE_BARRIER_CHECK_CARD_BUNDLE_TABLE_STUB Start_WriteWatch_SVR64, Exit_WriteWatch_SVR64
    WRITE_BARRIER_RETURN_STUB Exit_WriteWatch_SVR64
LEAF_END_MARKED JIT_WriteBarrier_WriteWatch_SVR64, _TEXT


//-----------------------------------------------------------------------------
// void JIT_WriteBarrier_WriteWatch_Byte_Region64(Object** dst, Object* src)
//
// Skipped functionality:
//      Bitwise updates for region checks
//
LEAF_ENTRY JIT_WriteBarrier_WriteWatch_Byte_Region64, _TEXT
    WRITE_BARRIER_ENTRY_STUB Start_WriteWatch_Byte_Region64
    WRITE_BARRIER_SHADOW_UPDATE_STUB Start_WriteWatch_Byte_Region64
    WRITE_BARRIER_WRITE_WATCH_FOR_GC_HEAP_STUB Start_WriteWatch_Byte_Region64, Exit_WriteWatch_Byte_Region64
    WRITE_BARRIER_CHECK_EPHEMERAL_LOW_AND_HIGH_STUB Start_WriteWatch_Byte_Region64, Exit_WriteWatch_Byte_Region64
    WRITE_BARRIER_REGION_CHECK_STUB Start_WriteWatch_Byte_Region64, Exit_WriteWatch_Byte_Region64
    WRITE_BARRIER_CHECK_CARD_TABLE_STUB Start_WriteWatch_Byte_Region64, Exit_WriteWatch_Byte_Region64
    WRITE_BARRIER_CHECK_CARD_BUNDLE_TABLE_STUB Start_WriteWatch_Byte_Region64, Exit_WriteWatch_Byte_Region64
    WRITE_BARRIER_RETURN_STUB Exit_WriteWatch_Byte_Region64
LEAF_END_MARKED JIT_WriteBarrier_WriteWatch_Byte_Region64, _TEXT


//-----------------------------------------------------------------------------
// void JIT_WriteBarrier_WriteWatch_Bit_Region64(Object** dst, Object* src)
//
// Skipped functionality:
//      Does not call check card table stub
//
LEAF_ENTRY JIT_WriteBarrier_WriteWatch_Bit_Region64, _TEXT
    WRITE_BARRIER_ENTRY_STUB Start_WriteWatch_Bit_Region64
    WRITE_BARRIER_SHADOW_UPDATE_STUB Start_WriteWatch_Bit_Region64
    WRITE_BARRIER_WRITE_WATCH_FOR_GC_HEAP_STUB Start_WriteWatch_Bit_Region64, Exit_WriteWatch_Bit_Region64
    WRITE_BARRIER_CHECK_EPHEMERAL_LOW_AND_HIGH_STUB Start_WriteWatch_Bit_Region64, Exit_WriteWatch_Bit_Region64
    WRITE_BARRIER_REGION_CHECK_STUB Start_WriteWatch_Bit_Region64, Exit_WriteWatch_Bit_Region64
    WRITE_BARRIER_CHECK_BIT_REGIONS_CARD_TABLE_STUB Start_WriteWatch_Bit_Region64, Exit_WriteWatch_Bit_Region64
    WRITE_BARRIER_CHECK_CARD_BUNDLE_TABLE_STUB Start_WriteWatch_Bit_Region64, Exit_WriteWatch_Bit_Region64
    WRITE_BARRIER_RETURN_STUB Exit_WriteWatch_Bit_Region64
LEAF_END_MARKED JIT_WriteBarrier_WriteWatch_Bit_Region64, _TEXT

#else  // FEATURE_SATORI_GC

//-----------------------------------------------------------------------------
// Simple WriteBarriers
// void JIT_CheckedWriteBarrier(Object** dst, Object* src)
// On entry:
//   x14  : the destination address (LHS of the assignment)
//   x15  : the object reference (RHS of the assignment)
//
// On exit:
//   x12  : trashed
//   x14  : preserved (the destination address is not modified)
//   x15  : trashed
//   x16  : trashed (ip0)
//   x17  : trashed (ip1)
//
// It starts on a cache line boundary, as JIT_PatchedCodeStart and JIT_WriteBarrier do, so that it is
// cache line aligned also where the patched code region is copied.
//
    .balign 64
WRITE_BARRIER_ENTRY JIT_CheckedWriteBarrier
    // Ignore native pointer tags only for the page-map lookup.
        ldr     x16, LOCAL_LABEL(wbs_card_bundle_table)
        ubfx    x17, x14, #SATORI_PAGE_BITS, #SATORI_PAGE_MAP_BITS
        ldrb    w12, [x16, x17]
        cbz     x12 , LOCAL_LABEL(NotInHeap)
        b       LOCAL_LABEL(CheckedEntryLocal)

    LOCAL_LABEL(NotInHeap):
        str  x15, [x14]
        ret  lr
WRITE_BARRIER_END JIT_CheckedWriteBarrier

// void JIT_WriteBarrier(Object** dst, Object* src)
//
// Space for one of the Satori barriers (see JIT_WriteBarrier_SATORI_DYNAMIC below), which WriteBarrierManager copies here
// when the GC initializes the write barrier and when the GC switches barriers.
// The barriers find the literal pool at a fixed offset from their start (JIT_WriteBarrier_Offset_*), thus
// JIT_WriteBarrier is aligned and has a fixed size, so that the offset does not depend on the code ahead of it.
// The barriers have the same code ahead of CheckedEntry, so JIT_CheckedWriteBarrier can jump there in any of them.
// It jumps to a local label, which the assembler resolves, because the linker could route a jump to the global
// symbol outside the region (e.g. through the PLT), and then the jump would be wrong in the copy.
//
// On entry:
//   x14  : the destination address (LHS of the assignment)
//   x15  : the object reference (RHS of the assignment)
//
// On exit:
//   x12  : trashed
//   x14  : preserved (the destination address is not modified)
//   x15  : trashed
//   x16  : trashed (ip0)
//   x17  : trashed (ip1)
//
    .balign 64
WRITE_BARRIER_ENTRY JIT_WriteBarrier
#ifdef FEATURE_SATORI_EXTERNAL_OBJECTS
        ldr     x16, LOCAL_LABEL(wbs_card_bundle_table)
LOCAL_LABEL(CheckedEntryLocal):
ALTERNATE_ENTRY CheckedEntry
    // This must be greater than the largest JIT_WriteBarrier_SATORI* function.
    .space JIT_WriteBarrier_Size - 4, 0
#else
LOCAL_LABEL(CheckedEntryLocal):
ALTERNATE_ENTRY CheckedEntry
    // This must be greater than the largest JIT_WriteBarrier_SATORI* function.
    .space JIT_WriteBarrier_Size, 0
#endif
WRITE_BARRIER_END JIT_WriteBarrier

//-----------------------------------------------------------------------------
// JIT_WriteBarrier_Table
//
// Patchable literal pool
//
// The Satori barriers use the page map (g_card_table) and the page byte map (g_card_bundle_table),
// which do not change after the GC initializes the write barrier, and the barrier state word
// (wbs_sw_ww_table), which WriteBarrierManager updates directly when the state changes.
//
    .balign 64  // Align to power of two at least as big as patchable literal pool so that it fits optimally in cache line
WRITE_BARRIER_ENTRY JIT_WriteBarrier_Table
LOCAL_LABEL(wbs_card_table):
PATCH_LABEL JIT_WriteBarrier_Patch_Label_CardTable
    .quad 0
LOCAL_LABEL(wbs_card_bundle_table):
PATCH_LABEL JIT_WriteBarrier_Patch_Label_CardBundleTable
    .quad 0
LOCAL_LABEL(wbs_sw_ww_table):
PATCH_LABEL JIT_WriteBarrier_Patch_Label_WriteWatchTable
    .quad 0
PATCH_LABEL JIT_WriteBarrier_Patch_Label_Lower
    .quad 0
PATCH_LABEL JIT_WriteBarrier_Patch_Label_Upper
    .quad 0
PATCH_LABEL JIT_WriteBarrier_Patch_Label_LowestAddress
    .quad 0
PATCH_LABEL JIT_WriteBarrier_Patch_Label_HighestAddress
    .quad 0
PATCH_LABEL JIT_WriteBarrier_Patch_Label_RegionToGeneration
    .quad 0
PATCH_LABEL JIT_WriteBarrier_Patch_Label_RegionShr
    .quad 0
#ifdef WRITE_BARRIER_CHECK
PATCH_LABEL JIT_WriteBarrier_Patch_Label_GCShadow
    .quad 0
PATCH_LABEL JIT_WriteBarrier_Patch_Label_GCShadowEnd
    .quad 0
#endif
WRITE_BARRIER_END JIT_WriteBarrier_Table

// ------------------------------------------------------------------
// End of the writeable code region
#if defined(__APPLE__)
    .private_extern C_FUNC(JIT_PatchedCodeLast)
    .alt_entry C_FUNC(JIT_PatchedCodeLast)
C_FUNC(JIT_PatchedCodeLast):
    .cfi_endproc
    ret  lr
#else
LEAF_ENTRY JIT_PatchedCodeLast, _TEXT
    ret  lr
LEAF_END JIT_PatchedCodeLast, _TEXT
#endif

//-----------------------------------------------------------------------------
// The Satori barriers. WriteBarrierManager copies one of them into the JIT_WriteBarrier buffer:
// - JIT_WriteBarrier_SATORI             - the GC does not mark concurrently and the next GC is not necessarily a full GC.
//                                         Used only when concurrent GC is disabled.
// - JIT_WriteBarrier_SATORI2            - the GC does not mark concurrently and the next GC is a full GC.
//                                         Used only when concurrent GC is disabled.
// - JIT_WriteBarrier_SATORI_CONCURRENT  - while the GC marks concurrently and the next GC is not a full GC.
// - JIT_WriteBarrier_SATORI_CONCURRENT2 - while the GC marks concurrently and the next GC is a full GC.
// - JIT_WriteBarrier_SATORI_DYNAMIC     - the next GC is not a full GC (state is 0 or 1, never 2), it reads the
//                                         barrier state word in JIT_WriteBarrier_Table.
// - JIT_WriteBarrier_SATORI_DYNAMIC2    - the next GC is a full GC (state is 2 or 1), it reads the barrier state.
//
// The concurrent barriers do not check the barrier state, they assume that the GC marks concurrently.
// The GC switches barriers only when EE is suspended anyway: to a concurrent barrier at the start of
// the concurrent marking and back to a nonconcurrent barrier in the blocking collection that follows.
// SATORI and SATORI2 do not check the barrier state either. Without concurrent GC the barrier state changes only
// while EE is suspended. Otherwise the dynamic barriers are used between GCs, since a concurrent GC switches
// the barrier state to concurrent while EE runs.
//
// The barriers find the patchable literal pool at a fixed offset from where they are copied (JIT_WriteBarrier_Offset_*).
// The offsets are relative to a local label at the start of each barrier. It must be a temporary label: on Apple
// platforms a literal load relative to a symbol that the linker sees, like FIXUP_LABEL there, cannot be resolved
// across the <Name>_CheckedEntry label, and there is no relocation for it.
// They have the same code ahead of the <Name>_CheckedEntry label, so that JIT_CheckedWriteBarrier can jump to
// CheckedEntry in the buffer, whichever barrier is there.
//
// void JIT_WriteBarrier_SATORI_DYNAMIC(Object** dst, Object* src)
//
// On entry:
//   x14  : the destination address (LHS of the assignment)
//   x15  : the object reference (RHS of the assignment)
//
// On exit:
//   x12  : trashed
//   x14  : preserved (the destination address is not modified)
//   x15  : trashed
//   x16  : trashed (ip0)
//   x17  : trashed (ip1)
//
// It starts on a cache line boundary, as the copy does, so that the blocks aligned below are aligned in the copy.
//
    .balign 64
LEAF_ENTRY JIT_WriteBarrier_SATORI_DYNAMIC, _TEXT
LOCAL_LABEL(Start_SATORI_DYNAMIC):
    // check for escaping assignment
    // 1) check if we own the source region
#ifdef FEATURE_SATORI_EXTERNAL_OBJECTS
        ldr     x16, JIT_WriteBarrier_Offset_CardBundleTable + LOCAL_LABEL(Start_SATORI_DYNAMIC)
PATCH_LABEL JIT_WriteBarrier_SATORI_DYNAMIC_CheckedEntry
        lsr     x17, x15, #30                   // src page index
        ldrb    w12, [x16, x17]
        cbz     x12, LOCAL_LABEL(Assign_SATORI_DYNAMIC)        // null or external (immutable) object
#else
PATCH_LABEL JIT_WriteBarrier_SATORI_DYNAMIC_CheckedEntry
        cbz     x15, LOCAL_LABEL(Assign_SATORI_DYNAMIC)        // assigning null
#endif
        and     x16,  x15, #0xFFFFFFFFFFE00000  // source region
        ldr     x12, [x16]                      // region tag
#ifdef TARGET_APPLE
        mrs     x17, TPIDRRO_EL0
        and     x17, x17, #-8                   // thread tag on OSX
#else
        mrs     x17, TPIDR_EL0                  // thread tag on other Unix
#endif
        cmp     x12, x17
        bne     LOCAL_LABEL(AssignAndMarkCards_SATORI_DYNAMIC) // not local to this thread

    // 2) check if the src and dst are from the same region
        and     x12, x14, #0xFFFFFFFFFFE00000   // target aligned to region
        cmp     x12, x16
        bne     LOCAL_LABEL(RecordEscape_SATORI_DYNAMIC)       // cross region assignment. definitely escaping

    // 3) check if the target is exposed
        ubfx        x17, x14,#9,#12             // word index = (dst >> 9) & 0x1FFFFF
        ldr         x17, [x16, x17, lsl #3]     // mark word = [region + index * 8]
        lsr         x12, x14, #3                // bit = (dst >> 3) [& 63]
        lsr         x17, x17, x12
        tbnz        x17, #0, LOCAL_LABEL(RecordEscape_SATORI_DYNAMIC) // target is exposed. record an escape.

    // UNORDERED! the assignment is completely threadlocal
    LOCAL_LABEL(JustAssign_SATORI_DYNAMIC):
        str  x15, [x14]
        ret  lr

    // src is external/null, no cards needed
    LOCAL_LABEL(Assign_SATORI_DYNAMIC):
        stlr    x15, [x14]
        ret     lr

    // Not executed. Places the block below within one cache line.
        .balign 64
    LOCAL_LABEL(AssignAndMarkCards_SATORI_DYNAMIC):
        stlr    x15, [x14]

    // The barrier state may become concurrent while EE runs, thus this barrier reads it.
    // This must be done after the assignment (in program order).
    // State 2 uses SATORI_DYNAMIC2, so only states 0 and 1 are possible here.
        ldr     x17, JIT_WriteBarrier_Offset_WriteWatchTable + LOCAL_LABEL(Start_SATORI_DYNAMIC)    // the barrier state
        cbnz    x17, LOCAL_LABEL(MarkCards_SATORI_DYNAMIC)

    // if src and dst are in the same region, cards are not needed
        and     x12, x14, #0xFFFFFFFFFFE00000   // target aligned to region
        cmp     x12, x16
        bne     LOCAL_LABEL(CrossRegion_SATORI_DYNAMIC)
        ret     lr

    LOCAL_LABEL(CrossRegion_SATORI_DYNAMIC):
    // dst is in another region - cards are needed if src is ephemeral (gen < 2)
        ldr     w12, [x16, 16]                  // source region + 16 -> generation
        tbz     x12, #1, LOCAL_LABEL(MarkCards_SATORI_DYNAMIC)
        ret     lr

    // Not executed. Places the card marking below within one cache line.
        .balign 64
    LOCAL_LABEL(MarkCards_SATORI_DYNAMIC):
    // only x12, x15, x16 and x17 may be trashed here, so we keep the card offset in x12,
    // the group address in x15, the page in x16, and reuse x17 for both the loaded byte
    // and the value being stored. That avoids needing any extra temps.

    // fetch card location for x14
        ldr     x12, JIT_WriteBarrier_Offset_CardTable + LOCAL_LABEL(Start_SATORI_DYNAMIC)     // fetch the page map
        lsr     x16, x14, #30
        ldr     x16, [x12, x16, lsl #3]              // page
        sub     x12, x14, x16   // offset in page
        lsr     x15, x12, #20   // group index
        lsr     x12, x12, #9    // card offset
        add     x15, x16, x15, lsl #1   // group address (page + index * 2)

    // check if concurrent marking is in progress
        cbnz    x17, LOCAL_LABEL(DirtyCard_SATORI_DYNAMIC)

    // SETTING CARD FOR X14
    LOCAL_LABEL(SetCard_SATORI_DYNAMIC):
        ldrb    w17, [x16, x12]
        cbz     w17, LOCAL_LABEL(DoSetCard_SATORI_DYNAMIC)
        ret     lr
    LOCAL_LABEL(DoSetCard_SATORI_DYNAMIC):
        mov     w17, #1
        strb    w17, [x16, x12]
    LOCAL_LABEL(SetGroup_SATORI_DYNAMIC):
        ldrb    w17, [x15, #0x80]
        cbnz    w17, LOCAL_LABEL(CardSet_SATORI_DYNAMIC)
        mov     w17, #1
        strb    w17, [x15, #0x80]
    LOCAL_LABEL(SetPage_SATORI_DYNAMIC):
        ldrb    w17, [x16]
        cbnz    w17, LOCAL_LABEL(CardSet_SATORI_DYNAMIC)
        // DIRTY on purpose: a racing REMEMBERED store could overwrite another thread's DIRTY.
        mov     w17, #4
        strb    w17, [x16]

    LOCAL_LABEL(CardSet_SATORI_DYNAMIC):
    // check if concurrent marking is still not in progress
    // (uses x17 so that the card offset in x12 stays live for DirtyCard)
        ldr     x17, JIT_WriteBarrier_Offset_WriteWatchTable + LOCAL_LABEL(Start_SATORI_DYNAMIC)    // the barrier state
        cbnz    x17, LOCAL_LABEL(DirtyCard_SATORI_DYNAMIC)

    LOCAL_LABEL(Exit_SATORI_DYNAMIC):
        ret  lr

    // DIRTYING CARD FOR X14
    LOCAL_LABEL(DirtyCard_SATORI_DYNAMIC):
        add     x12, x16, x12   // card address
        mov     w17, #4
        // must be after the field write to allow concurrent clean
        stlrb   w17, [x12]
    LOCAL_LABEL(DirtyGroup_SATORI_DYNAMIC):
        ldrb    w12, [x15, #0x80]
        tbz     w12, #2, LOCAL_LABEL(DoDirtyGroup_SATORI_DYNAMIC)
        ret     lr
    LOCAL_LABEL(DoDirtyGroup_SATORI_DYNAMIC):
        strb    w17, [x15, #0x80]
    LOCAL_LABEL(DirtyPage_SATORI_DYNAMIC):
        ldrb    w12, [x16]
        tbnz    w12, #2, LOCAL_LABEL(Exit_SATORI_DYNAMIC)
        strb    w17, [x16]
        ret  lr

    // this is expected to be rare.
    LOCAL_LABEL(RecordEscape_SATORI_DYNAMIC):

    // 4) check if the source is escaped (x16 has source region)
        add         x12, x15, #8                   // escape bit is MT + 1
        ubfx        x17, x12, #9,#12               // word index = (dst >> 9) & 0x1FFFFF
        ldr         x17, [x16, x17, lsl #3]        // mark word = [region + index * 8]
        lsr         x12, x12, #3                   // bit = (dst >> 3) [& 63]
        lsr         x17, x17, x12
        tbnz        x17, #0, LOCAL_LABEL(AssignAndMarkCards_SATORI_DYNAMIC)        // source is already escaped.

        // because of the barrier call convention we need to preserve x0-x11, x13, x14, x15 and x30.
        // x12, x16 and x17 are trashable per the barrier contract, and x12 is rewritten before
        // being read again. x29 is callee-saved, so EscapeFn preserves it for us.
        // also save q0, in case it is used for stack clearing.
        // Hopefully EscapeFn cannot corrupt other vector regs, since there is no float math or vectorizable code in there.

        stp     x30, x0, [sp, -16 * 9]!
        stp     x1,  x2, [sp, 16 * 1]
        stp     x3,  x4, [sp, 16 * 2]
        stp     x5,  x6, [sp, 16 * 3]
        stp     x7,  x8, [sp, 16 * 4]
        stp     x9,  x10,[sp, 16 * 5]
        stp     x11, x13,[sp, 16 * 6]
        stp     x14, x15,[sp, 16 * 7]
        str     q0,      [sp, 16 * 8]

        // void SatoriRegion::EscapeFn(SatoriObject** dst, SatoriObject* src, SatoriRegion* region)
        // mov  x0, x14  EscapeFn does not use dst, it is just to avoid arg shuffle on x64
        mov  x1, x15
        mov  x2, x16                       // source region
        ldr  x12, [x16, #8]                 // EscapeFn address
        blr  x12

        ldr     q0,      [sp, 16 * 8]
        ldp     x14, x15,[sp, 16 * 7]
        ldp     x11, x13,[sp, 16 * 6]
        ldp     x9,  x10,[sp, 16 * 5]
        ldp     x7,  x8, [sp, 16 * 4]
        ldp     x5,  x6, [sp, 16 * 3]
        ldp     x3,  x4, [sp, 16 * 2]
        ldp     x1,  x2, [sp, 16 * 1]
        ldp     x30, x0, [sp], 16 * 9

        and     x16, x15, #0xFFFFFFFFFFE00000  // source region
        b       LOCAL_LABEL(AssignAndMarkCards_SATORI_DYNAMIC)
LEAF_END_MARKED JIT_WriteBarrier_SATORI_DYNAMIC, _TEXT

//-----------------------------------------------------------------------------
// void JIT_WriteBarrier_SATORI_DYNAMIC2(Object** dst, Object* src)
//
// The GC does not mark concurrently yet and the next GC is a full GC, thus cards are not needed until it does.
// The barrier state may become concurrent while EE runs, thus this barrier reads it. Once it is concurrent, the cards
// are dirtied for any src, since a full GC marks through objects of any generation.
//
// On entry:
//   x14  : the destination address (LHS of the assignment)
//   x15  : the object reference (RHS of the assignment)
//
// On exit:
//   x12  : trashed
//   x14  : preserved (the destination address is not modified)
//   x15  : trashed
//   x16  : trashed (ip0)
//   x17  : trashed (ip1)
//
LEAF_ENTRY JIT_WriteBarrier_SATORI_DYNAMIC2, _TEXT
LOCAL_LABEL(Start_SATORI_DYNAMIC2):
    // check for escaping assignment
    // 1) check if we own the source region
#ifdef FEATURE_SATORI_EXTERNAL_OBJECTS
        ldr     x16, JIT_WriteBarrier_Offset_CardBundleTable + LOCAL_LABEL(Start_SATORI_DYNAMIC2)
PATCH_LABEL JIT_WriteBarrier_SATORI_DYNAMIC2_CheckedEntry
        lsr     x17, x15, #30                   // src page index
        ldrb    w12, [x16, x17]
        cbz     x12, LOCAL_LABEL(Assign_SATORI_DYNAMIC2)        // null or external (immutable) object
#else
PATCH_LABEL JIT_WriteBarrier_SATORI_DYNAMIC2_CheckedEntry
        cbz     x15, LOCAL_LABEL(Assign_SATORI_DYNAMIC2)        // assigning null
#endif
        and     x16,  x15, #0xFFFFFFFFFFE00000  // source region
        ldr     x12, [x16]                      // region tag
#ifdef TARGET_APPLE
        mrs     x17, TPIDRRO_EL0
        and     x17, x17, #-8                   // thread tag on OSX
#else
        mrs     x17, TPIDR_EL0                  // thread tag on other Unix
#endif
        cmp     x12, x17
        bne     LOCAL_LABEL(AssignAndMarkCards_SATORI_DYNAMIC2) // not local to this thread

    // 2) check if the src and dst are from the same region
        and     x12, x14, #0xFFFFFFFFFFE00000   // target aligned to region
        cmp     x12, x16
        bne     LOCAL_LABEL(RecordEscape_SATORI_DYNAMIC2)       // cross region assignment. definitely escaping

    // 3) check if the target is exposed
        ubfx        x17, x14,#9,#12             // word index = (dst >> 9) & 0x1FFFFF
        ldr         x17, [x16, x17, lsl #3]     // mark word = [region + index * 8]
        lsr         x12, x14, #3                // bit = (dst >> 3) [& 63]
        lsr         x17, x17, x12
        tbnz        x17, #0, LOCAL_LABEL(RecordEscape_SATORI_DYNAMIC2) // target is exposed. record an escape.

    // UNORDERED! the assignment is completely threadlocal
    LOCAL_LABEL(JustAssign_SATORI_DYNAMIC2):
        str  x15, [x14]
        ret  lr

    // src is external/null, no cards needed
    LOCAL_LABEL(Assign_SATORI_DYNAMIC2):
        stlr    x15, [x14]
        ret     lr

    LOCAL_LABEL(AssignAndMarkCards_SATORI_DYNAMIC2):
        stlr    x15, [x14]

    // The barrier state may become concurrent while EE runs, thus this barrier reads it.
    // This must be done after the assignment (in program order).
        ldr     x17, JIT_WriteBarrier_Offset_WriteWatchTable + LOCAL_LABEL(Start_SATORI_DYNAMIC2)    // the barrier state

    // if state == 2 we do not set or dirty cards.
        tbnz    x17, #1, LOCAL_LABEL(Exit_SATORI_DYNAMIC2)

    // only x12, x15, x16 and x17 may be trashed here, so we keep the card offset in x12,
    // the group address in x15, the page in x16, and reuse x17 for the value being stored.

    // fetch card location for x14
        ldr     x12, JIT_WriteBarrier_Offset_CardTable + LOCAL_LABEL(Start_SATORI_DYNAMIC2) // fetch the page map
        lsr     x16, x14, #30
        ldr     x16, [x12, x16, lsl #3]              // page
        sub     x12, x14, x16   // offset in page
        lsr     x15, x12, #20   // group index
        lsr     x12, x12, #9    // card offset
        add     x15, x16, x15, lsl #1   // group address (page + index * 2)

    // DIRTYING CARD FOR X14
    LOCAL_LABEL(DirtyCard_SATORI_DYNAMIC2):
        add     x12, x16, x12   // card address
        mov     w17, #4
        // must be after the field write to allow concurrent clean
        stlrb   w17, [x12]
    LOCAL_LABEL(DirtyGroup_SATORI_DYNAMIC2):
        ldrb    w12, [x15, #0x80]
        tbz     w12, #2, LOCAL_LABEL(DoDirtyGroup_SATORI_DYNAMIC2)
        ret     lr
    LOCAL_LABEL(DoDirtyGroup_SATORI_DYNAMIC2):
        strb    w17, [x15, #0x80]
    LOCAL_LABEL(DirtyPage_SATORI_DYNAMIC2):
        ldrb    w12, [x16]
        tbnz    w12, #2, LOCAL_LABEL(Exit_SATORI_DYNAMIC2)
        strb    w17, [x16]
    LOCAL_LABEL(Exit_SATORI_DYNAMIC2):
        ret  lr

    // this is expected to be rare.
    LOCAL_LABEL(RecordEscape_SATORI_DYNAMIC2):

    // 4) check if the source is escaped (x16 has source region)
        add         x12, x15, #8                   // escape bit is MT + 1
        ubfx        x17, x12, #9,#12               // word index = (dst >> 9) & 0x1FFFFF
        ldr         x17, [x16, x17, lsl #3]        // mark word = [region + index * 8]
        lsr         x12, x12, #3                   // bit = (dst >> 3) [& 63]
        lsr         x17, x17, x12
        tbnz        x17, #0, LOCAL_LABEL(AssignAndMarkCards_SATORI_DYNAMIC2)        // source is already escaped.

        // because of the barrier call convention we need to preserve x0-x11, x13, x14, x15 and x30.
        // x12, x16 and x17 are trashable per the barrier contract, and x12 is rewritten before
        // being read again. x29 is callee-saved, so EscapeFn preserves it for us.
        // also save q0, in case it is used for stack clearing.
        // Hopefully EscapeFn cannot corrupt other vector regs, since there is no float math or vectorizable code in there.

        stp     x30, x0, [sp, -16 * 9]!
        stp     x1,  x2, [sp, 16 * 1]
        stp     x3,  x4, [sp, 16 * 2]
        stp     x5,  x6, [sp, 16 * 3]
        stp     x7,  x8, [sp, 16 * 4]
        stp     x9,  x10,[sp, 16 * 5]
        stp     x11, x13,[sp, 16 * 6]
        stp     x14, x15,[sp, 16 * 7]
        str     q0,      [sp, 16 * 8]

        // void SatoriRegion::EscapeFn(SatoriObject** dst, SatoriObject* src, SatoriRegion* region)
        // mov  x0, x14  EscapeFn does not use dst, it is just to avoid arg shuffle on x64
        mov  x1, x15
        mov  x2, x16                       // source region
        ldr  x12, [x16, #8]                 // EscapeFn address
        blr  x12

        ldr     q0,      [sp, 16 * 8]
        ldp     x14, x15,[sp, 16 * 7]
        ldp     x11, x13,[sp, 16 * 6]
        ldp     x9,  x10,[sp, 16 * 5]
        ldp     x7,  x8, [sp, 16 * 4]
        ldp     x5,  x6, [sp, 16 * 3]
        ldp     x3,  x4, [sp, 16 * 2]
        ldp     x1,  x2, [sp, 16 * 1]
        ldp     x30, x0, [sp], 16 * 9

        and     x16, x15, #0xFFFFFFFFFFE00000  // source region
        b       LOCAL_LABEL(AssignAndMarkCards_SATORI_DYNAMIC2)
LEAF_END_MARKED JIT_WriteBarrier_SATORI_DYNAMIC2, _TEXT

//-----------------------------------------------------------------------------
// void JIT_WriteBarrier_SATORI(Object** dst, Object* src)
//
// The GC does not mark concurrently and the next GC is not necessarily a full GC, thus cards are needed.
// Used only when concurrent GC is disabled. Then the barrier state changes only while EE is suspended, when the GC
// also switches the barrier, thus this barrier does not check the state.
//
// On entry:
//   x14  : the destination address (LHS of the assignment)
//   x15  : the object reference (RHS of the assignment)
//
// On exit:
//   x12  : trashed
//   x14  : preserved (the destination address is not modified)
//   x15  : trashed
//   x16  : trashed (ip0)
//   x17  : trashed (ip1)
//
// It starts on a cache line boundary, as the copy does, so that the blocks aligned below are aligned in the copy.
//
    .balign 64
LEAF_ENTRY JIT_WriteBarrier_SATORI, _TEXT
LOCAL_LABEL(Start_SATORI):
    // check for escaping assignment
    // 1) check if we own the source region
#ifdef FEATURE_SATORI_EXTERNAL_OBJECTS
        ldr     x16, JIT_WriteBarrier_Offset_CardBundleTable + LOCAL_LABEL(Start_SATORI)
PATCH_LABEL JIT_WriteBarrier_SATORI_CheckedEntry
        lsr     x17, x15, #30                   // src page index
        ldrb    w12, [x16, x17]
        cbz     x12, LOCAL_LABEL(Assign_SATORI)        // null or external (immutable) object
#else
PATCH_LABEL JIT_WriteBarrier_SATORI_CheckedEntry
        cbz     x15, LOCAL_LABEL(Assign_SATORI)        // assigning null
#endif
        and     x16,  x15, #0xFFFFFFFFFFE00000  // source region
        ldr     x12, [x16]                      // region tag
#ifdef TARGET_APPLE
        mrs     x17, TPIDRRO_EL0
        and     x17, x17, #-8                   // thread tag on OSX
#else
        mrs     x17, TPIDR_EL0                  // thread tag on other Unix
#endif
        cmp     x12, x17
        bne     LOCAL_LABEL(AssignAndMarkCards_SATORI) // not local to this thread

    // 2) check if the src and dst are from the same region
        and     x12, x14, #0xFFFFFFFFFFE00000   // target aligned to region
        cmp     x12, x16
        bne     LOCAL_LABEL(RecordEscape_SATORI)       // cross region assignment. definitely escaping

    // 3) check if the target is exposed
        ubfx        x17, x14,#9,#12             // word index = (dst >> 9) & 0x1FFFFF
        ldr         x17, [x16, x17, lsl #3]     // mark word = [region + index * 8]
        lsr         x12, x14, #3                // bit = (dst >> 3) [& 63]
        lsr         x17, x17, x12
        tbnz        x17, #0, LOCAL_LABEL(RecordEscape_SATORI) // target is exposed. record an escape.

    // UNORDERED! the assignment is completely threadlocal
    LOCAL_LABEL(JustAssign_SATORI):
        str  x15, [x14]
        ret  lr

    // src is external/null, no cards needed
    LOCAL_LABEL(Assign_SATORI):
        stlr    x15, [x14]
        ret     lr

    // Not executed. Places the block below at the start of a cache line.
        .balign 64
    LOCAL_LABEL(AssignAndMarkCards_SATORI):
        stlr    x15, [x14]

    // if src and dst are in the same region, cards are not needed
        and     x12, x14, #0xFFFFFFFFFFE00000   // target aligned to region
        cmp     x12, x16
        bne     LOCAL_LABEL(CrossRegion_SATORI)
        ret     lr

    LOCAL_LABEL(CrossRegion_SATORI):
    // dst is in another region - cards are needed if src is ephemeral (gen < 2)
        ldr     w12, [x16, 16]                  // source region + 16 -> generation
        tbz     x12, #1, LOCAL_LABEL(MarkCards_SATORI)
    LOCAL_LABEL(Exit_SATORI):
        ret     lr

    // Not executed. Places the card marking below within one cache line.
        .balign 64
    LOCAL_LABEL(MarkCards_SATORI):
    // only x12, x15, x16 and x17 may be trashed here, so we keep the card offset in x12,
    // the group address in x15, the page in x16, and reuse x17 for both the loaded byte
    // and the value being stored. That avoids needing any extra temps.

    // fetch card location for x14
        ldr     x12, JIT_WriteBarrier_Offset_CardTable + LOCAL_LABEL(Start_SATORI)     // fetch the page map
        lsr     x16, x14, #30
        ldr     x16, [x12, x16, lsl #3]              // page
        sub     x12, x14, x16   // offset in page
        lsr     x15, x12, #20   // group index
        lsr     x12, x12, #9    // card offset
        add     x15, x16, x15, lsl #1   // group address (page + index * 2)

    // SETTING CARD FOR X14
    LOCAL_LABEL(SetCard_SATORI):
        ldrb    w17, [x16, x12]
        cbz     w17, LOCAL_LABEL(DoSetCard_SATORI)
        ret     lr
    LOCAL_LABEL(DoSetCard_SATORI):
        mov     w17, #1
        strb    w17, [x16, x12]
    LOCAL_LABEL(SetGroup_SATORI):
        ldrb    w17, [x15, #0x80]
        cbnz    w17, LOCAL_LABEL(Exit_SATORI)
        mov     w17, #1
        strb    w17, [x15, #0x80]
    LOCAL_LABEL(SetPage_SATORI):
        ldrb    w17, [x16]
        cbnz    w17, LOCAL_LABEL(Exit_SATORI)
        // DIRTY on purpose: a racing REMEMBERED store could overwrite another thread's DIRTY. That is possible
        // without concurrent GC too, cards are also dirtied regardless of it (see SatoriGC::PublishObject).
        mov     w17, #4
        strb    w17, [x16]
        ret     lr

    // this is expected to be rare.
    LOCAL_LABEL(RecordEscape_SATORI):

    // 4) check if the source is escaped (x16 has source region)
        add         x12, x15, #8                   // escape bit is MT + 1
        ubfx        x17, x12, #9,#12               // word index = (dst >> 9) & 0x1FFFFF
        ldr         x17, [x16, x17, lsl #3]        // mark word = [region + index * 8]
        lsr         x12, x12, #3                   // bit = (dst >> 3) [& 63]
        lsr         x17, x17, x12
        tbnz        x17, #0, LOCAL_LABEL(AssignAndMarkCards_SATORI)        // source is already escaped.

        // because of the barrier call convention we need to preserve x0-x11, x13, x14, x15 and x30.
        // x12, x16 and x17 are trashable per the barrier contract, and x12 is rewritten before
        // being read again. x29 is callee-saved, so EscapeFn preserves it for us.
        // also save q0, in case it is used for stack clearing.
        // Hopefully EscapeFn cannot corrupt other vector regs, since there is no float math or vectorizable code in there.

        stp     x30, x0, [sp, -16 * 9]!
        stp     x1,  x2, [sp, 16 * 1]
        stp     x3,  x4, [sp, 16 * 2]
        stp     x5,  x6, [sp, 16 * 3]
        stp     x7,  x8, [sp, 16 * 4]
        stp     x9,  x10,[sp, 16 * 5]
        stp     x11, x13,[sp, 16 * 6]
        stp     x14, x15,[sp, 16 * 7]
        str     q0,      [sp, 16 * 8]

        // void SatoriRegion::EscapeFn(SatoriObject** dst, SatoriObject* src, SatoriRegion* region)
        // mov  x0, x14  EscapeFn does not use dst, it is just to avoid arg shuffle on x64
        mov  x1, x15
        mov  x2, x16                       // source region
        ldr  x12, [x16, #8]                 // EscapeFn address
        blr  x12

        ldr     q0,      [sp, 16 * 8]
        ldp     x14, x15,[sp, 16 * 7]
        ldp     x11, x13,[sp, 16 * 6]
        ldp     x9,  x10,[sp, 16 * 5]
        ldp     x7,  x8, [sp, 16 * 4]
        ldp     x5,  x6, [sp, 16 * 3]
        ldp     x3,  x4, [sp, 16 * 2]
        ldp     x1,  x2, [sp, 16 * 1]
        ldp     x30, x0, [sp], 16 * 9

        and     x16, x15, #0xFFFFFFFFFFE00000  // source region
        b       LOCAL_LABEL(AssignAndMarkCards_SATORI)
LEAF_END_MARKED JIT_WriteBarrier_SATORI, _TEXT

//-----------------------------------------------------------------------------
// void JIT_WriteBarrier_SATORI2(Object** dst, Object* src)
//
// The GC does not mark concurrently and the next GC is a full GC, thus cards are not needed.
// Used only when concurrent GC is disabled. Then the barrier state changes only while EE is suspended, when the GC
// also switches the barrier, thus this barrier does not check the state.
//
// On entry:
//   x14  : the destination address (LHS of the assignment)
//   x15  : the object reference (RHS of the assignment)
//
// On exit:
//   x12  : trashed
//   x14  : preserved (the destination address is not modified)
//   x15  : trashed
//   x16  : trashed (ip0)
//   x17  : trashed (ip1)
//
LEAF_ENTRY JIT_WriteBarrier_SATORI2, _TEXT
LOCAL_LABEL(Start_SATORI2):
    // check for escaping assignment
    // 1) check if we own the source region
#ifdef FEATURE_SATORI_EXTERNAL_OBJECTS
        ldr     x16, JIT_WriteBarrier_Offset_CardBundleTable + LOCAL_LABEL(Start_SATORI2)
PATCH_LABEL JIT_WriteBarrier_SATORI2_CheckedEntry
        lsr     x17, x15, #30                   // src page index
        ldrb    w12, [x16, x17]
        cbz     x12, LOCAL_LABEL(Assign_SATORI2)        // null or external (immutable) object
#else
PATCH_LABEL JIT_WriteBarrier_SATORI2_CheckedEntry
        cbz     x15, LOCAL_LABEL(Assign_SATORI2)        // assigning null
#endif
        and     x16,  x15, #0xFFFFFFFFFFE00000  // source region
        ldr     x12, [x16]                      // region tag
#ifdef TARGET_APPLE
        mrs     x17, TPIDRRO_EL0
        and     x17, x17, #-8                   // thread tag on OSX
#else
        mrs     x17, TPIDR_EL0                  // thread tag on other Unix
#endif
        cmp     x12, x17
        bne     LOCAL_LABEL(Assign_SATORI2) // not local to this thread, no cards needed

    // 2) check if the src and dst are from the same region
        and     x12, x14, #0xFFFFFFFFFFE00000   // target aligned to region
        cmp     x12, x16
        bne     LOCAL_LABEL(RecordEscape_SATORI2)       // cross region assignment. definitely escaping

    // 3) check if the target is exposed
        ubfx        x17, x14,#9,#12             // word index = (dst >> 9) & 0x1FFFFF
        ldr         x17, [x16, x17, lsl #3]     // mark word = [region + index * 8]
        lsr         x12, x14, #3                // bit = (dst >> 3) [& 63]
        lsr         x17, x17, x12
        tbnz        x17, #0, LOCAL_LABEL(RecordEscape_SATORI2) // target is exposed. record an escape.

    // UNORDERED! the assignment is completely threadlocal
    LOCAL_LABEL(JustAssign_SATORI2):
        str  x15, [x14]
        ret  lr

    // ordered, as in the barriers that mark cards, but no cards are needed
    LOCAL_LABEL(Assign_SATORI2):
        stlr    x15, [x14]
        ret  lr

    // this is expected to be rare.
    LOCAL_LABEL(RecordEscape_SATORI2):

    // 4) check if the source is escaped (x16 has source region)
        add         x12, x15, #8                   // escape bit is MT + 1
        ubfx        x17, x12, #9,#12               // word index = (dst >> 9) & 0x1FFFFF
        ldr         x17, [x16, x17, lsl #3]        // mark word = [region + index * 8]
        lsr         x12, x12, #3                   // bit = (dst >> 3) [& 63]
        lsr         x17, x17, x12
        tbnz        x17, #0, LOCAL_LABEL(Assign_SATORI2)        // source is already escaped.

        // because of the barrier call convention we need to preserve x0-x11, x13, x14, x15 and x30.
        // x12, x16 and x17 are trashable per the barrier contract, and x12 is rewritten before
        // being read again. x29 is callee-saved, so EscapeFn preserves it for us.
        // also save q0, in case it is used for stack clearing.
        // Hopefully EscapeFn cannot corrupt other vector regs, since there is no float math or vectorizable code in there.

        stp     x30, x0, [sp, -16 * 9]!
        stp     x1,  x2, [sp, 16 * 1]
        stp     x3,  x4, [sp, 16 * 2]
        stp     x5,  x6, [sp, 16 * 3]
        stp     x7,  x8, [sp, 16 * 4]
        stp     x9,  x10,[sp, 16 * 5]
        stp     x11, x13,[sp, 16 * 6]
        stp     x14, x15,[sp, 16 * 7]
        str     q0,      [sp, 16 * 8]

        // void SatoriRegion::EscapeFn(SatoriObject** dst, SatoriObject* src, SatoriRegion* region)
        // mov  x0, x14  EscapeFn does not use dst, it is just to avoid arg shuffle on x64
        mov  x1, x15
        mov  x2, x16                       // source region
        ldr  x12, [x16, #8]                 // EscapeFn address
        blr  x12

        ldr     q0,      [sp, 16 * 8]
        ldp     x14, x15,[sp, 16 * 7]
        ldp     x11, x13,[sp, 16 * 6]
        ldp     x9,  x10,[sp, 16 * 5]
        ldp     x7,  x8, [sp, 16 * 4]
        ldp     x5,  x6, [sp, 16 * 3]
        ldp     x3,  x4, [sp, 16 * 2]
        ldp     x1,  x2, [sp, 16 * 1]
        ldp     x30, x0, [sp], 16 * 9

        b       LOCAL_LABEL(Assign_SATORI2)
LEAF_END_MARKED JIT_WriteBarrier_SATORI2, _TEXT

//-----------------------------------------------------------------------------
// void JIT_WriteBarrier_SATORI_CONCURRENT(Object** dst, Object* src)
//
// The GC marks concurrently and the next GC is not a full GC.
// The cards are dirtied, but only if src is ephemeral (gen < 2). A gen1 GC does not mark through tenured
// objects and references to them do not need to be remembered.
//
// On entry:
//   x14  : the destination address (LHS of the assignment)
//   x15  : the object reference (RHS of the assignment)
//
// On exit:
//   x12  : trashed
//   x14  : preserved (the destination address is not modified)
//   x15  : trashed
//   x16  : trashed (ip0)
//   x17  : trashed (ip1)
//
LEAF_ENTRY JIT_WriteBarrier_SATORI_CONCURRENT, _TEXT
LOCAL_LABEL(Start_SATORI_CONCURRENT):
    // check for escaping assignment
    // 1) check if we own the source region
#ifdef FEATURE_SATORI_EXTERNAL_OBJECTS
        ldr     x16, JIT_WriteBarrier_Offset_CardBundleTable + LOCAL_LABEL(Start_SATORI_CONCURRENT)
PATCH_LABEL JIT_WriteBarrier_SATORI_CONCURRENT_CheckedEntry
        lsr     x17, x15, #30                   // src page index
        ldrb    w12, [x16, x17]
        cbz     x12, LOCAL_LABEL(Assign_SATORI_CONCURRENT)        // null or external (immutable) object
#else
PATCH_LABEL JIT_WriteBarrier_SATORI_CONCURRENT_CheckedEntry
        cbz     x15, LOCAL_LABEL(Assign_SATORI_CONCURRENT)        // assigning null
#endif
        and     x16,  x15, #0xFFFFFFFFFFE00000  // source region
        ldr     x12, [x16]                      // region tag
#ifdef TARGET_APPLE
        mrs     x17, TPIDRRO_EL0
        and     x17, x17, #-8                   // thread tag on OSX
#else
        mrs     x17, TPIDR_EL0                  // thread tag on other Unix
#endif
        cmp     x12, x17
        bne     LOCAL_LABEL(AssignAndMarkCards_SATORI_CONCURRENT) // not local to this thread

    // 2) check if the src and dst are from the same region
        and     x12, x14, #0xFFFFFFFFFFE00000   // target aligned to region
        cmp     x12, x16
        bne     LOCAL_LABEL(RecordEscape_SATORI_CONCURRENT)       // cross region assignment. definitely escaping

    // 3) check if the target is exposed
        ubfx        x17, x14,#9,#12             // word index = (dst >> 9) & 0x1FFFFF
        ldr         x17, [x16, x17, lsl #3]     // mark word = [region + index * 8]
        lsr         x12, x14, #3                // bit = (dst >> 3) [& 63]
        lsr         x17, x17, x12
        tbnz        x17, #0, LOCAL_LABEL(RecordEscape_SATORI_CONCURRENT) // target is exposed. record an escape.

    // UNORDERED! the assignment is completely threadlocal
    LOCAL_LABEL(JustAssign_SATORI_CONCURRENT):
        str  x15, [x14]
        ret  lr

    // src is external/null, no cards needed
    LOCAL_LABEL(Assign_SATORI_CONCURRENT):
        stlr    x15, [x14]
        ret     lr

    LOCAL_LABEL(AssignAndMarkCards_SATORI_CONCURRENT):
        stlr    x15, [x14]

    // if src is tenured (gen >= 2), cards are not needed
        ldr     w12, [x16, 16]                  // source region + 16 -> generation
        tbnz    x12, #1, LOCAL_LABEL(Exit_SATORI_CONCURRENT)

    // only x12, x15, x16 and x17 may be trashed here, so we keep the card offset in x12,
    // the group address in x15, the page in x16, and reuse x17 for the value being stored.

    // fetch card location for x14
        ldr     x12, JIT_WriteBarrier_Offset_CardTable + LOCAL_LABEL(Start_SATORI_CONCURRENT) // fetch the page map
        lsr     x16, x14, #30
        ldr     x16, [x12, x16, lsl #3]              // page
        sub     x12, x14, x16   // offset in page
        lsr     x15, x12, #20   // group index
        lsr     x12, x12, #9    // card offset
        add     x15, x16, x15, lsl #1   // group address (page + index * 2)

    // DIRTYING CARD FOR X14
    LOCAL_LABEL(DirtyCard_SATORI_CONCURRENT):
        add     x12, x16, x12   // card address
        mov     w17, #4
        // must be after the field write to allow concurrent clean
        stlrb   w17, [x12]
    LOCAL_LABEL(DirtyGroup_SATORI_CONCURRENT):
        ldrb    w12, [x15, #0x80]
        tbz     w12, #2, LOCAL_LABEL(DoDirtyGroup_SATORI_CONCURRENT)
        ret     lr
    LOCAL_LABEL(DoDirtyGroup_SATORI_CONCURRENT):
        strb    w17, [x15, #0x80]
    LOCAL_LABEL(DirtyPage_SATORI_CONCURRENT):
        ldrb    w12, [x16]
        tbnz    w12, #2, LOCAL_LABEL(Exit_SATORI_CONCURRENT)
        strb    w17, [x16]
    LOCAL_LABEL(Exit_SATORI_CONCURRENT):
        ret  lr

    // this is expected to be rare.
    LOCAL_LABEL(RecordEscape_SATORI_CONCURRENT):

    // 4) check if the source is escaped (x16 has source region)
        add         x12, x15, #8                   // escape bit is MT + 1
        ubfx        x17, x12, #9,#12               // word index = (dst >> 9) & 0x1FFFFF
        ldr         x17, [x16, x17, lsl #3]        // mark word = [region + index * 8]
        lsr         x12, x12, #3                   // bit = (dst >> 3) [& 63]
        lsr         x17, x17, x12
        tbnz        x17, #0, LOCAL_LABEL(AssignAndMarkCards_SATORI_CONCURRENT)        // source is already escaped.

        // because of the barrier call convention we need to preserve x0-x11, x13, x14, x15 and x30.
        // x12, x16 and x17 are trashable per the barrier contract, and x12 is rewritten before
        // being read again. x29 is callee-saved, so EscapeFn preserves it for us.
        // also save q0, in case it is used for stack clearing.
        // Hopefully EscapeFn cannot corrupt other vector regs, since there is no float math or vectorizable code in there.

        stp     x30, x0, [sp, -16 * 9]!
        stp     x1,  x2, [sp, 16 * 1]
        stp     x3,  x4, [sp, 16 * 2]
        stp     x5,  x6, [sp, 16 * 3]
        stp     x7,  x8, [sp, 16 * 4]
        stp     x9,  x10,[sp, 16 * 5]
        stp     x11, x13,[sp, 16 * 6]
        stp     x14, x15,[sp, 16 * 7]
        str     q0,      [sp, 16 * 8]

        // void SatoriRegion::EscapeFn(SatoriObject** dst, SatoriObject* src, SatoriRegion* region)
        // mov  x0, x14  EscapeFn does not use dst, it is just to avoid arg shuffle on x64
        mov  x1, x15
        mov  x2, x16                       // source region
        ldr  x12, [x16, #8]                 // EscapeFn address
        blr  x12

        ldr     q0,      [sp, 16 * 8]
        ldp     x14, x15,[sp, 16 * 7]
        ldp     x11, x13,[sp, 16 * 6]
        ldp     x9,  x10,[sp, 16 * 5]
        ldp     x7,  x8, [sp, 16 * 4]
        ldp     x5,  x6, [sp, 16 * 3]
        ldp     x3,  x4, [sp, 16 * 2]
        ldp     x1,  x2, [sp, 16 * 1]
        ldp     x30, x0, [sp], 16 * 9

        and     x16, x15, #0xFFFFFFFFFFE00000  // source region
        b       LOCAL_LABEL(AssignAndMarkCards_SATORI_CONCURRENT)
LEAF_END_MARKED JIT_WriteBarrier_SATORI_CONCURRENT, _TEXT

//-----------------------------------------------------------------------------
// void JIT_WriteBarrier_SATORI_CONCURRENT2(Object** dst, Object* src)
//
// The GC marks concurrently and the next GC is a full GC.
// The cards are dirtied for any src, since a full GC marks through objects of any generation.
//
// On entry:
//   x14  : the destination address (LHS of the assignment)
//   x15  : the object reference (RHS of the assignment)
//
// On exit:
//   x12  : trashed
//   x14  : preserved (the destination address is not modified)
//   x15  : trashed
//   x16  : trashed (ip0)
//   x17  : trashed (ip1)
//
LEAF_ENTRY JIT_WriteBarrier_SATORI_CONCURRENT2, _TEXT
LOCAL_LABEL(Start_SATORI_CONCURRENT2):
    // check for escaping assignment
    // 1) check if we own the source region
#ifdef FEATURE_SATORI_EXTERNAL_OBJECTS
        ldr     x16, JIT_WriteBarrier_Offset_CardBundleTable + LOCAL_LABEL(Start_SATORI_CONCURRENT2)
PATCH_LABEL JIT_WriteBarrier_SATORI_CONCURRENT2_CheckedEntry
        lsr     x17, x15, #30                   // src page index
        ldrb    w12, [x16, x17]
        cbz     x12, LOCAL_LABEL(Assign_SATORI_CONCURRENT2)        // null or external (immutable) object
#else
PATCH_LABEL JIT_WriteBarrier_SATORI_CONCURRENT2_CheckedEntry
        cbz     x15, LOCAL_LABEL(Assign_SATORI_CONCURRENT2)        // assigning null
#endif
        and     x16,  x15, #0xFFFFFFFFFFE00000  // source region
        ldr     x12, [x16]                      // region tag
#ifdef TARGET_APPLE
        mrs     x17, TPIDRRO_EL0
        and     x17, x17, #-8                   // thread tag on OSX
#else
        mrs     x17, TPIDR_EL0                  // thread tag on other Unix
#endif
        cmp     x12, x17
        bne     LOCAL_LABEL(AssignAndMarkCards_SATORI_CONCURRENT2) // not local to this thread

    // 2) check if the src and dst are from the same region
        and     x12, x14, #0xFFFFFFFFFFE00000   // target aligned to region
        cmp     x12, x16
        bne     LOCAL_LABEL(RecordEscape_SATORI_CONCURRENT2)       // cross region assignment. definitely escaping

    // 3) check if the target is exposed
        ubfx        x17, x14,#9,#12             // word index = (dst >> 9) & 0x1FFFFF
        ldr         x17, [x16, x17, lsl #3]     // mark word = [region + index * 8]
        lsr         x12, x14, #3                // bit = (dst >> 3) [& 63]
        lsr         x17, x17, x12
        tbnz        x17, #0, LOCAL_LABEL(RecordEscape_SATORI_CONCURRENT2) // target is exposed. record an escape.

    // UNORDERED! the assignment is completely threadlocal
    LOCAL_LABEL(JustAssign_SATORI_CONCURRENT2):
        str  x15, [x14]
        ret  lr

    // src is external/null, no cards needed
    LOCAL_LABEL(Assign_SATORI_CONCURRENT2):
        stlr    x15, [x14]
        ret     lr

    LOCAL_LABEL(AssignAndMarkCards_SATORI_CONCURRENT2):
        stlr    x15, [x14]

    // only x12, x15, x16 and x17 may be trashed here, so we keep the card offset in x12,
    // the group address in x15, the page in x16, and reuse x17 for the value being stored.

    // fetch card location for x14
        ldr     x12, JIT_WriteBarrier_Offset_CardTable + LOCAL_LABEL(Start_SATORI_CONCURRENT2) // fetch the page map
        lsr     x16, x14, #30
        ldr     x16, [x12, x16, lsl #3]              // page
        sub     x12, x14, x16   // offset in page
        lsr     x15, x12, #20   // group index
        lsr     x12, x12, #9    // card offset
        add     x15, x16, x15, lsl #1   // group address (page + index * 2)

    // DIRTYING CARD FOR X14
    LOCAL_LABEL(DirtyCard_SATORI_CONCURRENT2):
        add     x12, x16, x12   // card address
        mov     w17, #4
        // must be after the field write to allow concurrent clean
        stlrb   w17, [x12]
    LOCAL_LABEL(DirtyGroup_SATORI_CONCURRENT2):
        ldrb    w12, [x15, #0x80]
        tbz     w12, #2, LOCAL_LABEL(DoDirtyGroup_SATORI_CONCURRENT2)
        ret     lr
    LOCAL_LABEL(DoDirtyGroup_SATORI_CONCURRENT2):
        strb    w17, [x15, #0x80]
    LOCAL_LABEL(DirtyPage_SATORI_CONCURRENT2):
        ldrb    w12, [x16]
        tbnz    w12, #2, LOCAL_LABEL(Exit_SATORI_CONCURRENT2)
        strb    w17, [x16]
    LOCAL_LABEL(Exit_SATORI_CONCURRENT2):
        ret  lr

    // this is expected to be rare.
    LOCAL_LABEL(RecordEscape_SATORI_CONCURRENT2):

    // 4) check if the source is escaped (x16 has source region)
        add         x12, x15, #8                   // escape bit is MT + 1
        ubfx        x17, x12, #9,#12               // word index = (dst >> 9) & 0x1FFFFF
        ldr         x17, [x16, x17, lsl #3]        // mark word = [region + index * 8]
        lsr         x12, x12, #3                   // bit = (dst >> 3) [& 63]
        lsr         x17, x17, x12
        tbnz        x17, #0, LOCAL_LABEL(AssignAndMarkCards_SATORI_CONCURRENT2)        // source is already escaped.

        // because of the barrier call convention we need to preserve x0-x11, x13, x14, x15 and x30.
        // x12, x16 and x17 are trashable per the barrier contract, and x12 is rewritten before
        // being read again. x29 is callee-saved, so EscapeFn preserves it for us.
        // also save q0, in case it is used for stack clearing.
        // Hopefully EscapeFn cannot corrupt other vector regs, since there is no float math or vectorizable code in there.

        stp     x30, x0, [sp, -16 * 9]!
        stp     x1,  x2, [sp, 16 * 1]
        stp     x3,  x4, [sp, 16 * 2]
        stp     x5,  x6, [sp, 16 * 3]
        stp     x7,  x8, [sp, 16 * 4]
        stp     x9,  x10,[sp, 16 * 5]
        stp     x11, x13,[sp, 16 * 6]
        stp     x14, x15,[sp, 16 * 7]
        str     q0,      [sp, 16 * 8]

        // void SatoriRegion::EscapeFn(SatoriObject** dst, SatoriObject* src, SatoriRegion* region)
        // mov  x0, x14  EscapeFn does not use dst, it is just to avoid arg shuffle on x64
        mov  x1, x15
        mov  x2, x16                       // source region
        ldr  x12, [x16, #8]                 // EscapeFn address
        blr  x12

        ldr     q0,      [sp, 16 * 8]
        ldp     x14, x15,[sp, 16 * 7]
        ldp     x11, x13,[sp, 16 * 6]
        ldp     x9,  x10,[sp, 16 * 5]
        ldp     x7,  x8, [sp, 16 * 4]
        ldp     x5,  x6, [sp, 16 * 3]
        ldp     x3,  x4, [sp, 16 * 2]
        ldp     x1,  x2, [sp, 16 * 1]
        ldp     x30, x0, [sp], 16 * 9

        and     x16, x15, #0xFFFFFFFFFFE00000  // source region
        b       LOCAL_LABEL(AssignAndMarkCards_SATORI_CONCURRENT2)
LEAF_END_MARKED JIT_WriteBarrier_SATORI_CONCURRENT2, _TEXT

#endif  // FEATURE_SATORI_GC

