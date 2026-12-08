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
// SatoriNoGC.cpp
//

#include "common.h"

#include "gcenv.h"
#include "../env/gcenv.os.h"

#include "SatoriHeap.h"
#include "SatoriAllocator.h"
#include "SatoriRecycler.h"
#include "SatoriFinalizationQueue.h"
#include "SatoriObject.h"
#include "SatoriObject.inl"
#include "SatoriRegion.h"
#include "SatoriRegion.inl"

// ---- no-GC regions ----
//
// While a no-GC region is active, no collection of any kind starts: no global one, concurrent or blocking, and no thread-local one.
//  - The start closes admission to new collections, lets the ones that were admitted earlier finish, and confirms in a pause that
//    none is running. (see WaitForCollectionsToDrain) In that pause it also makes the next GC a full GC, and lets the barrier skip cards.
//    (see SkipCardsUntilFullGc)
//  - Memory for the regions that the allowances need is committed at the start, staged privately while the state is ENTERING, and
//    published to the region cache once the region is ACTIVE. (see SatoriAllocator::TryStageCommittedRegions) Huge objects commit
//    their memory when they are allocated, as always. Running out of the parked regions does not end the region, the allocator
//    commits memory on demand, as always.
//  - Allocations are charged to the allowances of small and large objects at the entries of the allocation slow paths.
//    (see CheckNoGcAllowance, ChargeNoGcAllowance) The region ends early when an allowance runs out, or when a collection is forced;
//    EndNoGcRegion also reconciles any concurrent overrun. Ending early only reopens admission. The usual triggers decide whether a GC follows.
//  - A refill of a small allocation context is charged in full, before its bytes are allocated. What refills may hold beyond the objects
//    that asked for them comes from the slack of the small allowance (x 1.05), so a small balance goes negative only when more was
//    allocated than requested, however many threads hold unused refills. (see TakeNoGcSmallSlack)
//
// Deliberate differences from the stock GC:
//  - The start suspends the runtime only to confirm that no collection runs and to switch the barrier. It collects nothing, and the collection
//    counts do not change. The stock GC commits its reserve while the runtime is suspended and counts a full blocking GC, whether it collected
//    or not. It also suspends the runtime to deliver a callback; Satori does not.
//  - The first global GC after a region is a full GC, whatever was requested. In exchange the barrier marks no cards during the region.
//    The stock GC instead treats the start as a full blocking GC. Satori defers the full GC until after the region, and runs it
//    concurrently whenever it would run any other full GC concurrently.
//  - After an early end, EndNoGcRegion reports induced or allocation exceeded. The stock GC reports not in progress then. All three throw.
//  - Large and pinned objects, and small ones that the large allocator serves, are charged by their size. The bytes that are already
//    in the allocation context of a thread at the start are not charged.
//  - Huge objects commit their memory when they are allocated; the reserve covers only the objects that fit in a region.
//  - With lohSize == totalSize small objects still get one pacing quantum (PACE_BUDGET); the stock GC uses its gen0 budget then.
//  - A callback is due when an allocation would cross its threshold, or when the region ends after allocations that crossed it
//    concurrently. The stock GC runs a callback only when an allocation finds the threshold crossed already, and abandons it otherwise.
//  - A nested start ends the region in progress, same as in the stock GC, and schedules its callback as abandoned, so that the finalizer
//    frees it. The stock GC drops the callback.
//  - An OS low-memory notification does not end a region: its reserve is committed already. The collection that it requests is dropped.
//  - If an earlier full GC overflowed the finalization queue, draining it forces a full GC to enqueue the rest and ends the region.
//    (see SatoriGC::GetNextFinalizable)

void SatoriRecycler::InitializeNoGc()
{
    m_noGcState = NOGC_NONE;
    m_noGcLock.Initialize();
    m_noGcSequence = 0;
    m_noGcEndStatus = end_no_gc_success;
    m_noGcSmallAllowance = m_noGcLargeAllowance = 0;
    m_noGcSmallWithheld = m_noGcLargeWithheld = 0;
    m_noGcSmallRemaining = m_noGcLargeRemaining = 0;
    m_noGcSmallSlack = 0;
    m_noGcCallback = nullptr;
    m_finalizerWork = nullptr;
}

// The regions are new to the cache: a request that asks for memory to be committed does not take from it. (see GetRegionCore)
// A claim prefers the free granules that are committed in full, so memory that is committed already is used before anything new is.
// Staged privately while the state is ENTERING, so that threads allocating concurrently before the region is ACTIVE cannot drain
// the reserve uncharged; published across the shards of the cache once the region is ACTIVE.
bool SatoriAllocator::TryStageCommittedRegions(size_t count, SatoriRegionQueue* staging)
{
    for (size_t i = 0; i < count; i++)
    {
        SatoriRegion* region = GetRegion(Satori::REGION_SIZE_GRANULARITY, /* commitSize */ Satori::REGION_SIZE_GRANULARITY);
        if (!region)
        {
            return false;
        }

        // as ReturnRegion expects
        _ASSERTE(region->CommittedEnd() == region->End());
        _ASSERTE(region->Generation() == -1 && !region->IsAttachedToAllocatingOwner());
        staging->Push(region);
    }

    return true;
}

void SatoriAllocator::PublishStagedRegions(SatoriRegionQueue* staging)
{
    size_t count = staging->Count();
    if (count == 0)
    {
        return;
    }

    // The count is ahead of the queue, so a pop never takes the count below 0.
    Interlocked::ExchangeAddPtr(&m_regionCacheCount, count);
    SatoriShardedRegionQueue::Batch batch(m_regionCache, /* prepend */ true);
    while (SatoriRegion* region = staging->TryPopUnsafe())
    {
        batch.Push(region);
    }

    staging->ResetAfterUnsafeDrain();
    m_regionCache->Prepend(&batch);
}

void SatoriAllocator::FreeStagedRegions(SatoriRegionQueue* staging)
{
    while (SatoriRegion* region = staging->TryPopUnsafe())
    {
        FreeToBitmap(region);
    }

    staging->ResetAfterUnsafeDrain();
}

// TryCacheRegion keeps the regions that come back meanwhile out of the cache while it is over its cap.
void SatoriAllocator::TrimRegionCacheToCap()
{
    while (VolatileLoad(&m_regionCacheCount) > m_regionCacheCap)
    {
        SatoriRegion* region = m_regionCache->TryPop();
        if (!region)
        {
            break;
        }

        Interlocked::Decrement(&m_regionCacheCount);
        FreeToBitmap(region);
    }
}

// x 1.05, as the stock GC scales its budgets. Returns false on overflow.
static bool TryScaleNoGcAllowance(size_t size, size_t* scaled)
{
    size_t extra = size / 20;
    if (size > SIZE_MAX - extra - (Satori::OBJECT_ALIGNMENT - 1))
    {
        return false;
    }

    *scaled = ALIGN_UP(size + extra, Satori::OBJECT_ALIGNMENT);
    return true;
}

// The regions that the allowance needs. A region holds MAX_LARGE_OBJ_SIZE of objects, after its header.
static size_t NoGcRegionsForAllowance(size_t allowance)
{
    size_t usable = (size_t)SatoriRegion::MAX_LARGE_OBJ_SIZE;
    return allowance / usable + (allowance % usable != 0 ? 1 : 0);
}

// The holder may be waiting for a collection to finish, or suspending the runtime itself. (see StartNoGcRegion)
// Both need this thread at a safe point, so a cooperative thread polls while it waits.
void SatoriRecycler::EnterNoGcLockCooperative()
{
    while (!m_noGcLock.TryEnter())
    {
        GCToEEInterface::GcPoll();
        GCToOSInterface::YieldThread(0);
    }
}

int SatoriRecycler::StartNoGcRegion(uint64_t totalSize, bool lohSizeKnown, uint64_t lohSize, bool disallowFullBlockingGC, uint64_t physicalLimit)
{
    // validated by the managed code
    _ASSERTE(totalSize > 0);
    _ASSERTE(!lohSizeKnown || (lohSize > 0 && lohSize <= totalSize));

    // The caller is in the cooperative mode.
    EnterNoGcLockCooperative();
    if (m_noGcState == NOGC_ACTIVE)
    {
        // Same as the stock GC: a nested start fails and ends the region in progress.
        TearDownNoGcRegion(NOGC_NONE, end_no_gc_success, /* callbackDue */ false);
        m_noGcLock.Leave();
        return start_no_gc_in_progress;
    }

    // A status of an early end that was not reported is discarded.
    _ASSERTE(m_noGcState == NOGC_NONE || m_noGcState == NOGC_ENDED_EARLY);

    // The allowances are independent. Omitting lohSize prepares both kinds for the total, same as in the stock GC.
    size_t requestedSmall = (size_t)(lohSizeKnown ? totalSize - lohSize : totalSize);
    size_t smallAllowance, largeAllowance;
    if (!TryScaleNoGcAllowance(requestedSmall, &smallAllowance) ||
        !TryScaleNoGcAllowance((size_t)(lohSizeKnown ? lohSize : totalSize), &largeAllowance))
    {
        m_noGcLock.Leave();
        return start_no_gc_too_large;
    }

    // With lohSize == totalSize, smallAllowance is 0 (which keeps the callback proportion all-LOH, same as in the stock GC),
    // while m_noGcSmallRemaining still gets one pacing quantum so incidental runtime allocations do not end the region.
    size_t smallInitial = smallAllowance != 0 ? smallAllowance : Satori::PACE_BUDGET;

    size_t regions = NoGcRegionsForAllowance(smallInitial) + NoGcRegionsForAllowance(largeAllowance);
    if (regions > physicalLimit / Satori::REGION_SIZE_GRANULARITY)
    {
        m_noGcLock.Leave();
        return start_no_gc_no_memory;
    }

    SatoriRegionQueue stagedReserve(QueueKind::Allocator);
    bool collected = false;
    int pauses = 0;
    while (true)
    {
        // Close admission first, then make sure that no collection that was admitted earlier is still running.
        // (see TryStartGC and SatoriAllocator::GatedThreadLocalCollectAndRetry)
        Interlocked::Exchange(&m_noGcState, NOGC_ENTERING);
        pauses += WaitForCollectionsToDrain();

        // The trimmer drains the region cache when the process is idle, without GCs, and a region is just that.
        // No collection runs and none can start, so no collection can undo this stop. (see BlockingCollectImpl)
        m_trimmer.SetStopSuggested();
        m_trimmer.WaitForStop();

        if (m_heap->Allocator()->TryStageCommittedRegions(regions, &stagedReserve))
        {
            break;
        }

        // Could not commit. No collection runs and none can start, so the staged regions can be freed into the free granules.
        m_heap->Allocator()->FreeStagedRegions(&stagedReserve);
        m_trimmer.SetOkToRun();
        Interlocked::Exchange(&m_noGcState, NOGC_NONE);

        if (disallowFullBlockingGC || collected)
        {
            m_noGcLock.Leave();
            return start_no_gc_no_memory;
        }

        // Same as the stock GC: one full blocking collection to make room. Aggressive also returns the free memory to the OS.
        // The state is NONE, so the collection does not need m_noGcLock.
        collected = true;
        Collect(2, /* force */ true, /* blocking */ true, /* compact */ true, /* aggressive */ true);
    }

    m_noGcSequence++;
    m_noGcSmallAllowance = (int64_t)smallAllowance;
    m_noGcLargeAllowance = (int64_t)largeAllowance;
    m_noGcSmallWithheld = m_noGcLargeWithheld = 0;
    // A charge of a previous region is done before the confirmation pause ends: nothing between the check of the state and the charge polls.
    m_noGcSmallRemaining = (int64_t)smallInitial;
    m_noGcLargeRemaining = (int64_t)largeAllowance;
    // What the small allowance has beyond the request: what refills may hold unused. (see TakeNoGcSmallSlack)
    // With lohSize == totalSize, half of the pacing quantum, so that incidental allocations of up to the other half never end the region.
    size_t smallSlack = smallAllowance != 0 ? smallInitial - requestedSmall : Satori::PACE_BUDGET / 2;
    m_noGcSmallSlack = (int64_t)ALIGN_DOWN(smallSlack, Satori::OBJECT_ALIGNMENT);
    m_noGcCallback = nullptr;
    m_noGcEndStatus = end_no_gc_success;

    // Publishes the above to the threads that charge before any staged region enters the cache, while m_noGcLock keeps
    // TearDownNoGcRegion out until PublishStagedRegions has spliced all of them in. (see ActiveNoGcSequence)
    Interlocked::Exchange(&m_noGcState, NOGC_ACTIVE);
    m_heap->Allocator()->PublishStagedRegions(&stagedReserve);

    STRESS_LOG4(LF_GC, LL_INFO10, "Satori: no-GC region started, small %zu, large %zu, %zu regions parked, %d pauses\n",
        smallAllowance, largeAllowance, regions, pauses);

    m_noGcLock.Leave();
    return start_no_gc_success;
}

// Admission is closed (ENTERING). Returns when no collection, global or thread-local, is running, with the number of pauses it took,
// and with the barrier skipping cards until the next GC, which will be a full GC.
//
// A thread that passed an admission check before admission closed cannot reach a safe point until its global collection has started
// (the CAS in TryStartGC) or its thread-local collection has finished: nothing in between polls or switches to the preemptive mode.
// SuspendEE waits for every cooperative thread to reach a safe point and flushes the write buffers of all processors. So the pause sees
// in m_gcState any global collection that slipped in, and after the pause every thread sees that admission is closed.
// Thus only a collection admitted before the first pause can run after it, and there are at most two pauses.
//
// The pause is not a GC. Like other suspensions that are not GCs, it suspends "for GC prep". (see SatoriGC::GetTotalAllocatedBytesPrecise)
// It reads m_gcState and, if no collection runs, switches the barrier, which needs the runtime suspended.
int SatoriRecycler::WaitForCollectionsToDrain()
{
    _ASSERTE(m_noGcState == NOGC_ENTERING);

    int pauses = 0;
    while (true)
    {
        // Let a collection in flight finish: help a concurrent one, and poll, so that a blocking one can suspend this thread.
        uint32_t idlePasses = 0;
        while (VolatileLoad(&m_gcState) != GC_STATE_NONE)
        {
            if (!HelpOnce(/* waitForGC */ true))
            {
                YieldProcessor();
                if ((++idlePasses & 127) == 0)
                {
                    GCToOSInterface::YieldThread(0);
                }
            }
        }

        GCToEEInterface::SuspendEE(SUSPEND_FOR_GC_PREP);
        bool quiet = m_gcState == GC_STATE_NONE;
        if (quiet)
        {
            // No collection runs, and none can start before the region ends.
            SkipCardsUntilFullGc();
#if _DEBUG
            // Checked builds start the finalization queue small to exercise overflow, which forces a full GC and ends a region.
            m_heap->FinalizationQueue()->EnsureDefaultSize();
#endif
        }

        GCToEEInterface::RestartEE(/* bFinishedGC */ false);

        pauses++;
        // A third pause would mean that something polls between an admission check and what it admits.
        _ASSERTE(pauses <= 2);
        if (quiet)
        {
            return pauses;
        }
    }
}

// The runtime is suspended, no collection runs, and none can start before the region ends.
// Nothing collects during the region, so the cards would serve only the first collection after it. Make that collection a full GC,
// which does not use them, and stop marking them. This is the state that BlockingCollectImpl selects when AdjustHeuristics has decided
// that the next GC is a full GC:
//  - A full GC does not use the remembered set, it promotes all regions and rearms their cards. If it marks concurrently, it switches
//    the barrier to concurrent before it marks anything.
//  - Thread-local GCs do not use cards, and the escape tracking of the barrier is the same in both states.
//  - Cards marked before the switch are harmless.
//  - The flag only goes from false to true here. The GC that ran with it false did the work that a gen1 GC after it would need,
//    which now goes unused. Only a GC may set it back to false, in AdjustHeuristics, and then it selects the barrier state again.
// Nothing in the no-GC region undoes this: the region's stores marked no cards, so only a full GC may follow.
void SatoriRecycler::SkipCardsUntilFullGc()
{
    _ASSERTE(m_gcState == GC_STATE_NONE);
    // Only a concurrent GC makes the barrier concurrent (or switching), and its blocking stage makes it nonconcurrent again.
    _ASSERTE(m_barrierState == BARRIER_STATE_NOT_CONCURRENT || m_barrierState == BARRIER_STATE_SKIPPING_CARDS);

    // the promise first, then the state that relies on it
    m_nextGcIsFullGc = true;
    if (m_barrierState != BARRIER_STATE_SKIPPING_CARDS)
    {
        // The barrier state is published to the barriers with the runtime suspended. Without concurrent GC the barriers between GCs
        // may not check the state at all, and the EE switches to barrier code that is specialized for it. (see ToggleWriteBarrier)
        ToggleWriteBarrier(BARRIER_STATE_SKIPPING_CARDS, /* eeSuspended */ true);
        m_barrierState = BARRIER_STATE_SKIPPING_CARDS;
    }
}

// Ends the active region. m_noGcLock is held and the state is ACTIVE. No collection runs, and none can start until the last step.
// A registered callback runs if it is due, else it is abandoned. The order of the steps matters.
void SatoriRecycler::TearDownNoGcRegion(int finalState, int status, bool callbackDue)
{
    _ASSERTE(m_noGcLock.IsLocked());
    _ASSERTE(m_noGcState == NOGC_ACTIVE);
    // TryStartGC refuses before its CAS, and the start waited for the collections that were admitted earlier.
    _ASSERTE(m_gcState == GC_STATE_NONE);
    // Set in the confirmation pause of the start. Only a GC changes them.
    _ASSERTE(m_nextGcIsFullGc && m_barrierState == BARRIER_STATE_SKIPPING_CARDS);

    // charging stops, admission stays closed
    Interlocked::Exchange(&m_noGcState, NOGC_ENDING);

    if (m_noGcCallback != nullptr)
    {
        ScheduleNoGcCallback(/* abandoned */ !callbackDue);
    }

    // What is left of the reserve. No collection runs, so no thread scans a stack. (see SatoriAllocator::FreeToBitmap)
    m_heap->Allocator()->TrimRegionCacheToCap();

    // Before collections are allowed again: a collection that starts after that owns the handshake with the trimmer. (see BlockingCollectImpl)
    m_trimmer.SetOkToRun();

    m_noGcEndStatus = status;
    STRESS_LOG3(LF_GC, LL_INFO10, "Satori: no-GC region ended with status %d, small left %zd, large left %zd\n",
        status, (ptrdiff_t)m_noGcSmallRemaining, (ptrdiff_t)m_noGcLargeRemaining);

    // NONE or ENDED_EARLY, collections are allowed again. Also the release of the frees above. (see TryStartGC)
    Interlocked::Exchange(&m_noGcState, finalState);
}

int SatoriRecycler::EndNoGcRegion()
{
    // The caller is in the preemptive mode.
    SatoriLockHolder holder(&m_noGcLock);
    switch (m_noGcState)
    {
    case NOGC_ACTIVE:
    {
        // Concurrent threads can each pass CheckNoGcAllowance and overshoot before EndNoGcRegion is called.
        // A large object is charged by its size. A small balance includes refills that are not allocated yet, but those are
        // bounded by the slack of the allowance, so it goes negative only when more was allocated than requested. (see TakeNoGcSmallSlack)
        int64_t smallLeft = VolatileLoad(&m_noGcSmallRemaining);
        int64_t largeLeft = VolatileLoad(&m_noGcLargeRemaining);
        bool exceeded = smallLeft + m_noGcSmallWithheld < 0 || largeLeft + m_noGcLargeWithheld < 0;
        // An allocation that crossed the callback threshold concurrently with another one may have passed its check without
        // making the callback due. The threshold was crossed all the same. (see OnNoGcAllowanceExhausted)
        bool callbackDue = smallLeft < 0 || largeLeft < 0;
        int status = exceeded ? end_no_gc_alloc_exceeded : end_no_gc_success;
        TearDownNoGcRegion(NOGC_NONE, status, callbackDue);
        return status;
    }
    case NOGC_ENDED_EARLY:
    {
        // reported once, the next call finds no region
        int status = m_noGcEndStatus;
        Interlocked::Exchange(&m_noGcState, NOGC_NONE);
        return status;
    }
    default:
        _ASSERTE(m_noGcState == NOGC_NONE);
        return end_no_gc_not_in_progress;
    }
}

// A forced collection ends the region, same as in the stock GC. The caller is in the cooperative mode.
void SatoriRecycler::EndNoGcRegionForForcedCollection()
{
    EnterNoGcLockCooperative();

    // With the lock, ENTERING and ENDING have resolved, and there may be no region any more.
    if (m_noGcState == NOGC_ACTIVE)
    {
        TearDownNoGcRegion(NOGC_ENDED_EARLY, end_no_gc_induced, /* callbackDue */ false);
    }

    m_noGcLock.Leave();
}

// An allowance ran out at the entry of an allocation slow path, which is a GC-safe point. (see CheckNoGcAllowance)
// The part of the allowances that was withheld for the callback is given back, and the callback is due.
// If that is not enough, the region ends early. The allocation proceeds either way.
NOINLINE
void SatoriRecycler::OnNoGcAllowanceExhausted(size_t size, bool isLarge)
{
    EnterNoGcLockCooperative();

    volatile int64_t* remaining = isLarge ? &m_noGcLargeRemaining : &m_noGcSmallRemaining;
    if (m_noGcState == NOGC_ACTIVE && VolatileLoad(remaining) < (int64_t)size)
    {
        if (m_noGcCallback != nullptr)
        {
            Interlocked::ExchangeAdd64(&m_noGcSmallRemaining, m_noGcSmallWithheld);
            Interlocked::ExchangeAdd64(&m_noGcLargeRemaining, m_noGcLargeWithheld);
            m_noGcSmallWithheld = m_noGcLargeWithheld = 0;
            ScheduleNoGcCallback(/* abandoned */ false);
        }

        if (VolatileLoad(remaining) < (int64_t)size)
        {
            // a callback ran above
            _ASSERTE(m_noGcCallback == nullptr);
            TearDownNoGcRegion(NOGC_ENDED_EARLY, end_no_gc_alloc_exceeded, /* callbackDue */ true);
        }
    }

    m_noGcLock.Leave();
}

// Same as the stock GC: the callback is due when the part of the allowances that is not withheld for it has been allocated.
// What is withheld is the total of the allowances, as they were scaled at the start, less the threshold, split between them in proportion.
enable_no_gc_region_callback_status SatoriRecycler::EnableNoGcRegionCallback(NoGCRegionCallbackFinalizerWorkItem* callback, uint64_t callbackThreshold)
{
    // The caller is in the preemptive mode.
    SatoriLockHolder holder(&m_noGcLock);
    if (m_noGcState != NOGC_ACTIVE)
    {
        return not_started;
    }

    if (m_noGcCallback != nullptr)
    {
        return already_registered;
    }

    size_t smallAllowance = (size_t)m_noGcSmallAllowance;
    size_t largeAllowance = (size_t)m_noGcLargeAllowance;
    size_t total = smallAllowance + largeAllowance;
    if (callbackThreshold > total)
    {
        return insufficient_budget;
    }

    size_t withheld = total - (size_t)callbackThreshold;
    // in floating point, the product could overflow
    size_t smallWithheld = (size_t)((double)withheld * ((double)smallAllowance / (double)total));
    size_t largeWithheld = withheld - smallWithheld;
    smallWithheld = ALIGN_UP(max(smallWithheld, (size_t)1), Satori::OBJECT_ALIGNMENT);
    largeWithheld = ALIGN_UP(largeWithheld, Satori::OBJECT_ALIGNMENT);

    if (VolatileLoad(&m_noGcSmallRemaining) <= (int64_t)smallWithheld ||
        VolatileLoad(&m_noGcLargeRemaining) <= (int64_t)largeWithheld)
    {
        return insufficient_budget;
    }

    // other threads charge concurrently
    Interlocked::ExchangeAdd64(&m_noGcSmallRemaining, -(int64_t)smallWithheld);
    Interlocked::ExchangeAdd64(&m_noGcLargeRemaining, -(int64_t)largeWithheld);
    m_noGcSmallWithheld = (int64_t)smallWithheld;
    m_noGcLargeWithheld = (int64_t)largeWithheld;
    m_noGcCallback = callback;
    return succeed;
}

// m_noGcLock is held. A callback is scheduled once, fired or abandoned, and the finalizer frees it either way.
void SatoriRecycler::ScheduleNoGcCallback(bool abandoned)
{
    _ASSERTE(m_noGcLock.IsLocked());
    NoGCRegionCallbackFinalizerWorkItem* callback = m_noGcCallback;
    _ASSERTE(callback != nullptr && !callback->scheduled);

    m_noGcCallback = nullptr;
    callback->abandoned = abandoned;
    callback->scheduled = true;
    ScheduleFinalizerWork(callback);
}

// Same as the stock GC. (see gc_heap::schedule_finalizer_work)
// The finalizer takes the whole list when it wakes, so only the first item needs to wake it.
void SatoriRecycler::ScheduleFinalizerWork(FinalizerWorkItem* item)
{
    FinalizerWorkItem* prev;
    do
    {
        prev = m_finalizerWork;
        item->next = prev;
    } while (Interlocked::CompareExchangePointer(&m_finalizerWork, item, prev) != prev);

    if (prev == nullptr)
    {
        GCToEEInterface::EnableFinalization(true);
    }
}

FinalizerWorkItem* SatoriRecycler::TakeFinalizerWork()
{
    return Interlocked::ExchangePointer(&m_finalizerWork, nullptr);
}
