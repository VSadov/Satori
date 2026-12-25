// Copyright (c) 2025 Vladimir Sadov
//
// Permission is hereby granted, free of charge, to any person
// obtaining a copy of this software and associated documentation
// files (the "Software"), to deal in the Software without
// restriction, including without limitation the rights to use,
// copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the
// Software is furnished to do so, subject to the following
// conditions:
//
// The above copyright notice and this permission notice shall be
// included in all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
// EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES
// OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
// NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
// HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
// WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
// FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR
// OTHER DEALINGS IN THE SOFTWARE.
//
// SatoriEscape.cpp
//

// What the write barriers run when an object escapes. It must not change vector registers, see SatoriEscapeWorker.

// This file must compile to the same code in Checked and Release builds. Only Checked and Debug builds check the registers at
// run time, and that says nothing about Release if the code there is different.
// Asserts would make it different. An assert is a call, and compilers do not vectorize a loop that has calls.
// Thus Checked builds have no asserts here, unless they are enabled below. Debug builds are not optimized and keep the asserts.
//#define SATORI_ESCAPE_ASSERTS
#if defined(BUILDENV_CHECKED) && !defined(SATORI_ESCAPE_ASSERTS)
#define _ASSERTE(expr) ((void)0)
#endif

// When an inline function is not inlined, the linker keeps one copy of it, which may come from a file that is compiled in
// another way. Thus always inline the member functions that come from the headers.
// (other functions are not a concern, those that are used here just compute an integer or access one)
#if defined(__clang__)
#pragma clang attribute push(__attribute__((always_inline)), apply_to = function(is_member))
#define INLINE_ALL_CALLS
#elif defined(__GNUC__)
#define INLINE_ALL_CALLS __attribute__((flatten))
#else
// NB: this must be the first thing in the declaration. MSVC ignores it otherwise, without a warning.
//     It has no effect in Debug builds, but there all files are compiled in the same way.
#define INLINE_ALL_CALLS [[msvc::flatten]]
#endif

#include "common.h"

#include "gcenv.h"
#include "../env/gcenv.os.h"
#include "../env/gcenv.ee.h"

#include "SatoriUtil.h"
#include "SatoriObject.h"
#include "SatoriObject.inl"
#include "SatoriRegion.h"
#include "SatoriRegion.inl"
#include "SatoriPrefetchQueue.h"

#if defined(__clang__)
#pragma clang attribute pop
#endif

// Escapes everything reachable from an escaped object.
// NB: not inlined, so that the queue (and the stack protection that comes with a local array)
//     is not on the more common paths in EscapeRecursively.
INLINE_ALL_CALLS NOINLINE void SatoriRegion::EscapeReachable(SatoriObject* o)
{
    // now recursively mark all the objects reachable from escaped object.
    ThreadLocalPrefetchQueue queue;
    while (true)
    {
        _ASSERTE(IsEscaped(o));
        // NB: The overload without the size also removes the tag of the Java bridge from the method table.
        //     Release builds typically do not have that code, and there are no tags when mutators run.
        // NB: Computing the size in the argument list would make Debug builds copy the lambda, on arm64 via a vector register.
        size_t objSize = o->Size();
        o->ForEachObjectRef(
            [&](SatoriObject** ref)
            {
                // recursively escape all currently reachable objects
                SatoriObject* child = *ref;
                if (child->SameRegion(this) && !IsEscaped(child))
                {
                    // This is enough to know that the child is escaped. The other bits are set when the size is known.
                    // (not reading the object here is the point of the queue)
                    SetEscaped(child);
                    if (SatoriObject* oldest = queue.Push(child))
                    {
                        size_t size = oldest->Size();
                        SetEscapedExtent(oldest, size);
                        m_escapedSize += (int32_t)size;
                        PushToMarkStackIfHasPointers(oldest);
                    }
                }
            },
            objSize
        );

        o = PopFromMarkStack();
        while (o == nullptr)
        {
            // the mark stack is empty, take the oldest queued object.
            SatoriObject* queued = queue.Pop();
            if (queued == nullptr)
            {
                // everything reachable is escaped.
                return;
            }

            size_t size = queued->Size();
            SetEscapedExtent(queued, size);
            m_escapedSize += (int32_t)size;
            PushToMarkStackIfHasPointers(queued);
            o = PopFromMarkStack();
        }
    }
}

// NB: dst is not used. On x64 it is here to avoid argument shuffle in the barriers, and on arm64 it is not even passed.
inline void SatoriRegion::EscapeFn(SatoriObject** dst, SatoriObject* src, SatoriRegion* region)
{
    region->EscapeRecursively(src);
    if (region->m_escapedSize > Satori::MAX_ESCAPE_SIZE)
    {
        // the owner thread clears the marks and updates the history on its next allocation slow path.
        // NB: no TLS here, see SatoriEscapeWorker.
        region->StopEscapeTrackingFromBarrier();
    }
}

// The write barriers get here through SatoriEscapeStub.
// RhpCheckedLockCmpXchg and RhpCheckedXchg have the standard ABI and call this directly.
//
// The JIT assumes that a write barrier preserves all vector registers at their full width, and may keep live values in them.
// The stub does NOT save them. Thus the code that is reachable from here must not change them:
//  - It must not use vector registers. On Unix the options that this file is compiled with make sure of that, see
//    set_satori_escape_properties in CMakeLists.txt. MSVC has no such option, but it does not need vector registers for
//    integer math and for accessing memory word by word, so there must be nothing else here.
//    (no floating point, no copying or clearing of structures, no loops that can be vectorized)
//  - It must not call anything outside of this file, such as memset, memcpy, TLS access or logging. The callee may use vector
//    registers, or vzeroupper, and that would silently corrupt the live values.
//    This is why the stores in SetEscaped and SetEscapedExtent are volatile, the compiler may turn ordinary stores
//    into a call to memset.
//
// What checks this:
//  - With MSVC the build fails if the code here does not follow these rules, see SatoriEscapeCheck.py.
//    (or if it calls an inline function instead of inlining it, see INLINE_ALL_CALLS)
//  - In Checked and Debug builds the barriers call a stub that checks the registers at run time, see InitializeEscapeStub.
extern "C" INLINE_ALL_CALLS void SatoriEscapeWorker(SatoriObject** dst, SatoriObject* src, SatoriRegion* region)
{
    SatoriRegion::EscapeFn(dst, src, region);
}
