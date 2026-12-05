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
// SatoriRecycler.h
//

#ifndef __SATORI_RECYCLER_H__
#define __SATORI_RECYCLER_H__

#include "common.h"
#include "../gc.h"
#include "SatoriRegionQueue.h"
#include "SatoriWorkList.h"
#include "SatoriGate.h"
#include "SatoriTrimmer.h"

class SatoriHeap;
class SatoriTrimmer;
class SatoriRegion;
class MarkContext;

// A candidate for incremental relocation, with what selection needs to know about it.
struct SatoriIncrEntry
{
    SatoriRegion* m_region;
    size_t m_key;
    uint32_t m_objCount;
    uint32_t m_occupancy;
};

// What selection of incremental relocation candidates takes from a Gen2 region.
struct SatoriIncrRegionInfo
{
    size_t m_occupancy;
    bool m_isSource;
    bool m_isTarget;
    int m_bucket;
    size_t m_gain;
    SatoriIncrEntry m_source;
};

struct LastRecordedGcInfo
{
    size_t m_index;
    size_t m_pauseDurations[2];
    uint32_t m_pausePercentage;
    uint8_t m_condemnedGeneration;
    bool m_compaction;
    bool m_concurrent;
};

class SatoriRecycler
{
    friend class MarkContext;

public:
    // Toggling the barrier to concurrent involves a process-wide fence, which is expensive.
    // Only the thread that claims BARRIER_STATE_SWITCHING does it, the rest just leave and
    // come back later, since they may not mark until the barrier is concurrent.
    //
    // NB: except for SWITCHING, which is internal to the GC, the values match what is
    //     published to the barriers in the g_write_watch_table slot.
    //     (see: ToggleWriteBarrier)
    //
    // While EE is suspended to mark stacks for the concurrent marking and in the blocking collection,
    // the EE may also switch the barrier code to the code specialized for the state.
    // Without concurrent GC the state changes only then, so the barriers between GCs do not check it either.
    static const int BARRIER_STATE_NOT_CONCURRENT = 0;
    static const int BARRIER_STATE_CONCURRENT = 1;
    // Not concurrent and the next GC is a full GC, thus cards are not needed.
    static const int BARRIER_STATE_SKIPPING_CARDS = 2;
    // Transient, while a thread is toggling the barrier. The published barrier may already
    // be concurrent before the toggle's process-wide fence completes.
    static const int BARRIER_STATE_SWITCHING = 3;

#if _DEBUG
    // a conservative marker runs only while the trimmer cannot free regions.
    void AssertTrimmerInactiveForMarker();
#endif

    bool Initialize(SatoriHeap* heap);
    void StartTrimmer();

    void AddEphemeralRegion(SatoriRegion* region);
    void AddTenuredRegion(SatoriRegion* region);

    size_t GetNowMillis();
    size_t GetNowUsecs();

    bool& IsLowLatencyMode();

    void Collect(int generation, bool force, bool blocking, bool compact = false, bool aggressive = false);
    int GetCondemnedGeneration();
    int GetRootScanTicket();
    size_t IncrementGen0Count();
    int64_t GetCollectionCount(int gen);

    void TryStartGC(int generation, gc_reason reason);
    bool HelpOnce(bool waitForGC = false);
    void MaybeTriggerGC(gc_reason reason);
    bool IsBlockingPhase();
    void WaitForTrimmerToStop();

    bool ShouldDoConcurrent(int generation);
    void ConcurrentWorkerFn();
    void ShutDown();

    void BlockingMarkForConcurrentImpl();
    bool BlockingMarkForConcurrent(int* pPriority);
    void MaybeAskForHelp();

    SatoriRegion* TryGetReusable(size_t minFree);
    SatoriRegion* TryGetReusableForLarge(size_t minFree);
    // Whether `queue` is a queue of reusable regions. Compares addresses only, so it can be given any pointer. (see TryTakeReusableNext)
    bool IsReusableQueue(SatoriQueue<SatoriRegion>* queue);

    // Whether a thread is in a scan of stacks that looks candidate pointers up in the region map. Checked builds only.
    // No region may be freed into the free granules meanwhile. (see SatoriAllocator::FreeToBitmap)
#if _DEBUG
    bool IsConservativeScanInProgress()
    {
        return m_conservativeScans != 0;
    }
#endif

    void RecordOccupancy(int generation, size_t size);
    void RecordDemotedOccupancy(ptrdiff_t demotedOccupancy);
    void UpdateGenerationOccupancies();
    size_t GetTotalOccupancy();
    // How much free committed memory the trimmer keeps: what the coming GC cycles are expected to take, see SatoriTrimmer::Loop,
    // and at least heldFree, what brings the heap back to a peak that it had in use recently.
    // underPressure is set when the memory is too low for the expected cycles, and the budget is then what is available.
    size_t GetTrimBudget(size_t heldFree, bool& underPressure);
    // The most memory that the heap had in use at the GCs since the last call. (see NoteInUse)
    size_t TakeInUsePeak();
    size_t GetOccupancy(int i);
    size_t GetGcStartMillis(int generation);
    size_t GetGcDurationMillis(int generation);
    size_t GetGcAccumulatingDurationMillis(int generation);

    int64_t GlobalGcIndex();

    SatoriWorkChunk* TakeObjectRange(SatoriWorkChunk* chunk, SatoriObject*& o, size_t& start, size_t& end, size_t scanSize);
    void ScheduleMarkAsChildRanges(SatoriObject* o);
    bool ScheduleUpdateAsChildRanges(SatoriObject* o);

    inline bool IsBarrierConcurrent(bool includeSwitching = false)
    {
        // Markers must wait for the toggle; writers must conservatively dirty cards during it.
        int barrierState = m_barrierState;
        return barrierState == BARRIER_STATE_CONCURRENT ||
            (includeSwitching && barrierState == BARRIER_STATE_SWITCHING);
    }

    // Tells if the barrier needs to deal with cards.
    // Cards are not needed when the next GC is a full GC - it will not use the remembered set.
    // However, concurrent marking needs cards regardless, so that the writes that happen
    // while marking are not missed.
    // NB: both conditions are folded into the barrier state, which is updated atomically,
    //     so that they could not be observed in an inconsistent combination.
    inline bool CardsAreNeeded()
    {
        return m_barrierState != BARRIER_STATE_SKIPPING_CARDS;
    }

    inline bool IsNextGcFullGc()
    {
        return m_nextGcIsFullGc;
    }

    inline int GetPercentTimeInGcSinceLastGc()
    {
        return m_percentTimeInGcSinceLastGc;
    }

    LastRecordedGcInfo* GetLastGcInfo(gc_kind kind)
    {
        if (kind == gc_kind_ephemeral)
            return &m_lastEphemeralGcInfo;

        if (kind == gc_kind_full_blocking)
            return &m_lastTenuredGcInfo; // no concept of background GC, every GC has blocking part.

        if (kind == gc_kind_background)
            return GetLastGcInfo(gc_kind_any); // no concept of background GC, cant have 2 GCs at a time.

        // if (kind == gc_kind_any)
        return m_lastTenuredGcInfo.m_index > m_lastEphemeralGcInfo.m_index ?
            &m_lastTenuredGcInfo :
            &m_lastEphemeralGcInfo;
    };

    // Two scenarios when worker threads should rather suspend thancontinue helping/pacing
    bool AppThreadsShouldSuspend()
    {
        return m_gcState == GC_STATE_BLOCKING ||
            m_ccStackMarkState == CC_MARK_STATE_SUSPENDING_EE;
    }

private:
    SatoriHeap* m_heap;

    int m_rootScanTicket;
    uint8_t m_cardScanTicket;

    SatoriShardedWorkList* m_workList;
    SatoriTrimmer m_trimmer;

    // regions owned by recycler
    SatoriShardedRegionQueue* m_ephemeralRegions;
    SatoriShardedRegionQueue* m_ephemeralFinalizationTrackingRegions;
    SatoriShardedRegionQueue* m_ephemeralWithUnmarkedDemoted;

    SatoriShardedRegionQueue* m_tenuredRegions;
    SatoriShardedRegionQueue* m_tenuredFinalizationTrackingRegions;

    // temporary store while processing finalizables
    SatoriShardedRegionQueue* m_finalizationPendingRegions;

    // temporary store for planning and relocating
    SatoriShardedRegionQueue* m_stayingRegions;
    SatoriShardedRegionQueue* m_relocatingRegions;
    SatoriShardedRegionQueue* m_relocationTargets[Satori::FREELIST_COUNT];
    SatoriShardedRegionQueue* m_relocatedRegions;
    SatoriRegionQueue m_relocatedToHigherGenRegions;

    // store regions for concurrent sweep
    SatoriShardedRegionQueue* m_deferredSweepRegions;
    // the handles that eager finalization left to destroy after the pause (see DeferHandleDestroy)
    SatoriWorkList m_deferredHandleFrees;

    // regions that could be reused for Gen1
    SatoriShardedRegionQueue* m_reusableRegions;
    SatoriShardedRegionQueue* m_reusableRegionsAlternate;

    static const int GC_STATE_NONE = 0;
    static const int GC_STATE_CONCURRENT = 1;
    static const int GC_STATE_BLOCKING = 2;
    static const int GC_STATE_BLOCKED = 3;

    volatile int m_gcState;

    // Requests name the earliest GC-start sequence that may satisfy them.
    struct CollectionRequest
    {
        size_t m_requested;
        size_t m_started;
        size_t m_completed;
    };

    CollectionRequest m_compactionRequests[2];
    CollectionRequest m_trimRequest;
    CollectionRequest m_blockingRequests[2];
    size_t m_gcStartSequence;

    static const int CC_MARK_STATE_NONE = 0;
    static const int CC_MARK_STATE_SUSPENDING_EE = 1;
    static const int CC_MARK_STATE_MARKING = 2;
    static const int CC_MARK_STATE_DONE = 3;

    static const int CC_CLEAN_STATE_NOT_READY = 0;
    static const int CC_CLEAN_STATE_WAIT_FOR_HELPERS = 1;
    static const int CC_CLEAN_STATE_SETTING_UP = 2;
    static const int CC_CLEAN_STATE_CLEANING = 3;
    static const int CC_CLEAN_STATE_DONE = 4;

    // the rounds of marking through dependent handles, which follow the concurrent cleaning
    static const int CC_DH_STATE_IDLE = 0;
    static const int CC_DH_STATE_SCANNING = 1;
    static const int CC_DH_STATE_DONE = 2;

    volatile int m_ccStackMarkState;
    volatile int m_ccStackMarkingThreadsNum;

#if _DEBUG
    // The threads that scan stacks with a conservative marker now. (see IsConservativeScanInProgress)
    volatile int32_t m_conservativeScans;
#endif

    // Counts a thread that scans stacks with a conservative marker while it is in scope, in Checked builds only.
    class ConservativeScanScope
    {
    public:
#if _DEBUG
        ConservativeScanScope(SatoriRecycler* recycler) : m_recycler(recycler)
        {
            Interlocked::Increment(&recycler->m_conservativeScans);
        }

        ~ConservativeScanScope()
        {
            Interlocked::Decrement(&m_recycler->m_conservativeScans);
        }

    private:
        SatoriRecycler* m_recycler;
#else
        ConservativeScanScope(SatoriRecycler*)
        {
        }
#endif
    };

    // threads filtering m_reusableRegions or taking gen0 candidates out of the reusable queues concurrently
    // (see TryTakeGen0CandidateForMarking). prep waits for these to leave before it may swap the queues.
    volatile int m_reusableFilterThreadsNum;

    volatile int m_ccHelpersNum;

    int m_syncBlockCacheScanDone;

    int m_condemnedGeneration;

    bool m_concurrentCardsDone;
    bool m_concurrentHandlesDone;
    volatile int m_concurrentCleaningState;
    // the passes of concurrent cleaning that this GC has started (see gcConcCleanPasses)
    int m_ccCleanPasses;

    // the rounds of marking through dependent handles (see MarkDependentHandlesConcurrent)
    volatile int m_ccDhState;
    // the next partition to scan in the current round, and the partitions scanned in it
    volatile int m_ccDhNext;
    volatile int m_ccDhFinished;
    int m_ccDhRound;
    // the secondaries that the current round marked
    volatile int64_t m_ccDhMarked;

    bool m_isRelocating;
    // the current GC accepted a compaction request, see TryStartGC
    bool m_forceCompact;
    // the current GC accepted a trim request, see TryStartGC
    bool m_forceTrim;
    bool m_forceBlocking;
    // the current GC was forced by GC.Collect or the like, see TryStartGC
    bool m_isInduced;
    bool m_isLowLatencyMode;
    bool m_promoteAllRegions;
    volatile int m_barrierState;

    int m_prevCondemnedGeneration;

    int64_t m_gcCount[3];
    int64_t m_compactingGcCount[3];

    int64_t m_gcStartMillis[3];
    int64_t m_gcDurationUsecs[3];
    int64_t m_gcAccmulatingDurationUsecs[3];
    // when the current blocking GC finished its work. The reported pause ends there (see BlockingCollectImpl).
    int64_t m_blockingWorkEndTicks;

    int64_t m_totalTimeAtLastGcEnd;
    int m_percentTimeInGcSinceLastGc;

    size_t m_gen1Budget;
    size_t m_prevGen1Budget;
    size_t m_gen1OverrunPerCycle;
    size_t m_availableMemory;
    size_t m_totalLimit;

    // how much more free space may be parked in reusable regions. set in Plan once the gen1
    // budget and cycle allocations are known, and spent as regions are parked. 0 stops parking any more.
    int m_reusableTargetPercent;
    int64_t m_reusableLimit;
    // what Plan set m_reusableLimit to, and the allocation that it expects until the next GC. (see GetTrimBudget)
    int64_t m_reusableLimitAtPlan;
    size_t m_expectedGen1;
    bool m_nextGcIsFullGc;
    // the most memory that the heap had in use at the GCs since the trimmer took it. (see NoteInUse)
    size_t m_inUsePeak;

    size_t m_condemnedRegionsCount;
    size_t m_deferredSweepCount;
    // the chunks in m_deferredHandleFrees, and those that threads are destroying now
    size_t m_deferredHandleFreeCount;
    size_t m_gen1AddedSinceLastCollection;
    size_t m_gen2AddedSinceLastCollection;
    size_t m_gen1CountAtLastGen2;
    size_t m_gcNextTimeTarget;

    size_t m_occupancy[3];
    size_t m_occupancyAcc[3];
    size_t m_demotedOccupancyAcc;
    // gen0 + gen1 occupancy published by the last GC that did not promote all regions (see ShouldDoConcurrent)
    size_t m_ephemeralMarkingEstimate;
    bool m_occupancyReportingEnabled;

    size_t m_estimatedEphemeralReclaim;
    size_t m_estimatedTenuredReclaim;
    size_t m_promotionEstimate;
    // picks the shard for the next nursery region (see PushNurseryRegion)
    size_t m_nurseryShardCounter;
    // the next shard of m_reusableRegions for a GC thread to claim (see DrainReusableQueue)
    volatile int m_reusableDrainShard;

    int64_t m_osTicksPerMilli;
    int64_t m_osTicksPerMicro;
    int64_t m_timeStampTicksPerMilli;

    SatoriGate m_workerGate;

    // Idle workers poll this while spinning. Keep it on a cache line of its own, away from the counters
    // below, which are updated with interlocked operations. (the next field starts a new line)
    DECLSPEC_ALIGN(Satori::WIDE_CACHE_GRANULARITY)
    volatile int m_gateSignaled;

    DECLSPEC_ALIGN(Satori::WIDE_CACHE_GRANULARITY)
    volatile int m_workerWoken;
    volatile int m_activeWorkers;
    volatile int m_totalWorkers;

    void(SatoriRecycler::* volatile m_activeWorkerFn)();

    int64_t m_noWorkSince;

    LastRecordedGcInfo m_lastEphemeralGcInfo;
    LastRecordedGcInfo m_lastTenuredGcInfo;
    LastRecordedGcInfo* m_CurrentGcInfo;

    size_t m_startMillis;

    // ---- incremental relocation ----
    //
    // It is used only in low latency mode, which does not relocate regularly, since that costs in proportion to the heap.
    //
    // Before the concurrent marking of a gen2 GC starts, a few sparse regions are selected as relocation
    // sources (candidates), and a few regions with large free spans as targets.
    // While marking, the locations of all references to candidates are recorded.
    // If the candidates are still relocatable when marking is done, the blocking phase relocates only these
    // and updates only roots, recorded locations and the copies. Everything else stays and is swept later,
    // as if the GC did not relocate. Thus the cost is proportional to what we relocate, not to the heap size.
    // candidates are identified by indices 1..INCR_MAX_REGIONS, which must fit in m_relocationCandidateIndex (16 bits)
    // and in the top bits of a recorded location (see INCR_INDEX_SHIFT).
    // EXPERIMENT: the tables are sized for 1023 candidates, but only m_incrMaxSources are used. (255 by default, as before)
    static const int INCR_MAX_REGIONS = 1023;

    // The index of the candidate is kept in the top 10 bits of a recorded location (heap addresses use far fewer than 54 bits).
    // This lets us skip, without reading the location, references to candidates that end up not relocated.
    static const int INCR_INDEX_SHIFT = 54;
    static const size_t INCR_LOCATION_MASK = ((size_t)1 << INCR_INDEX_SHIFT) - 1;

    struct IncrCopyRange
    {
        SatoriRegion* m_region;
        size_t m_start;
        size_t m_end;
    };

    template <bool recording>
    class RefRecorder;

    // What a marking thread saw of a candidate: the references to it and, when counting (EXPERIMENT: gcIncrRelocMarkCounts),
    // the objects in it that the thread marked and their bytes. An object is in one region, so the bytes fit 32 bits.
    struct IncrMarkCounts
    {
        int32_t m_refs;
        int32_t m_liveObjs;
        int32_t m_liveBytes;
    };

    // true from selection until planning. The marker records references to candidates while it is true.
    volatile bool m_incrRecording;
    // EXPERIMENT: the marker also counts what it marks in the candidates. (see gcIncrRelocMarkCounts)
    bool m_incrCountLive;
    bool m_isIncrementalRelocation;
    int m_incrSourceCount;
    int m_incrTargetCount;
    SatoriWorkList m_recordedRefs;
    volatile int64_t m_incrRecordedRefs;
    // why recording was given up, 0 if not (see INCR_ABANDON_*)
    volatile int m_incrAbandonReason;
    size_t m_incrMaxRecordedRefs;
    // Recorders publish what they have when they are done, and that is often just a few references.
    // Such leftovers are merged into this chunk, so that we do not use a chunk for a few references.
    SatoriLock m_incrSpillLock;
    SatoriWorkChunk* m_incrSpill;
    // the last chunk in the chain of recorded chunks
    SatoriWorkChunk* m_incrRecordedLast;
    volatile int m_incrCopyRangeCount;
    volatile int m_incrCopyRangeClaim;

    // Selection was done for this GC, even if nothing was selected. Planning then decides how to relocate.
    bool m_incrSelectionDone;
    // how many sources selection may take, and how many targets (see INCR_MAX_REGIONS)
    int m_incrMaxSources;
    size_t m_incrSelectedObjs;
    // the budget of the current GC in cost units, and what the kept candidates are estimated to cost.
    size_t m_incrUnitsBudget;
    size_t m_incrPlannedUnits;

    // The cost model, calibrated as we go: pause = fixed + perUnit * units.
    // The fixed part is updating roots, which is measured, and the overhead of a relocation, which is not
    // separable from the part per unit, so the two are fitted together. Units are estimated from objects, bytes and references.
    double m_incrRootsUs;
    double m_incrOverheadUs;
    double m_incrUsPerUnit;
    // decaying sums of the fit of the pause without roots (y, in microseconds) to units (x, in millions)
    double m_incrFitW;
    double m_incrFitX;
    double m_incrFitY;
    double m_incrFitXX;
    double m_incrFitXY;
    // references to candidates that are recorded, per object in candidates
    double m_incrRefsPerObj;
    // EXPERIMENT: decaying sums of recorded references and of objects in candidates, for the unbiased estimate (see gcIncrRelocSelect)
    double m_incrRefsSum;
    double m_incrObjsSum;
    // EXPERIMENT: when marking counts what is alive in the candidates, planning prices them by that, and so the calibration
    // is per counted unit. Selection prices by what the last sweep saw, scaled by how much of that marking found alive,
    // which is learned from decaying sums of the counted and of the swept objects and bytes. (see gcIncrRelocMarkCounts)
    double m_incrLiveObjsSum;
    double m_incrSweptObjsSum;
    double m_incrLiveBytesSum;
    double m_incrSweptBytesSum;
    double m_incrLiveObjsRatio;
    double m_incrLiveBytesRatio;
    int m_incrRootsSamples;
    int m_incrRefsSamples;
    // when nothing fits the budget, we relocate only occasionally, to see if that changed.
    int m_incrNoRoomCount;
    // measured parts of the current incremental relocation
    int64_t m_incrMeasuredTicks;
    size_t m_incrRootsStartTicks;
    volatile size_t m_incrRootsDoneTicks;

    // A target needs a free span that could take some of the relocated objects. (128K+, the top 4 buckets)
    static const int INCR_MIN_TARGET_BUCKET = Satori::FREELIST_COUNT - 4;
    static const int INCR_TARGET_BUCKETS = Satori::FREELIST_COUNT - INCR_MIN_TARGET_BUCKET;

    // A summary of what selection needs to know about Gen2 regions, made as they enter the tenured queues,
    // so that selection does not need to walk the queues.
    // Regions leave the tenured queues only in GCs that rebuild Gen2 (m_promoteAllRegions), and these start the summary over.
    // Otherwise the queues only grow, and so does the summary. Thus it is what a walk of the queues would find.
    //
    // It is updated in bursts - as the Gen2 regions are swept after a GC, by several threads at once.
    // A shared structure makes that a point of contention, so every processor updates a shard of its own.
    // Selection then merges the shards. Gen2 occupancy and the number of Gen2 regions are known from the recycler's
    // accumulators and the queues, which are reset and filled at the same points, so these are not in the summary.
    static const int INCR_MAX_SUMMARY_SHARDS = 64;
    static const int INCR_SHARD_TARGETS = 64;

    // DEVLOG: where the free space of the summarized regions is, by the first reason a region is not a source
    // (in the order IncrEvaluateRegion checks them). See IncrDevClassify.
    enum IncrDevClass
    {
        INCR_DEV_LARGE,
        INCR_DEV_DEMOTED,
        INCR_DEV_ATTACHED,
        INCR_DEV_PINNED_NOW,
        INCR_DEV_FRESH,
        INCR_DEV_NO_OBJECTS,
        INCR_DEV_OVER_HALF,
        INCR_DEV_SELF_FIT,
        INCR_DEV_PINNED,
        INCR_DEV_SOURCE,
        INCR_DEV_CLASSES
    };

    struct IncrDevCensus
    {
        volatile int64_t m_count[INCR_DEV_CLASSES];
        volatile int64_t m_free[INCR_DEV_CLASSES];
    };

    // DEVLOG: where the time of an incremental relocation goes. Phases are the parallel parts that it adds to the pause,
    // the kinds of work are what threads do in them. (see DevWork)
    enum IncrDevPhase
    {
        INCR_DEV_PH_RELOCATE,
        INCR_DEV_PH_UPDATE,
        INCR_DEV_PH_FREE,
        INCR_DEV_PHASES
    };

    enum IncrDevWork
    {
        // relocating a source, all of it
        INCR_DEV_W_REGION,
        // the pass over a source that finds its live bytes (a part of the above)
        INCR_DEV_W_LIVE,
        INCR_DEV_W_HANDLES,
        INCR_DEV_W_STACKS,
        INCR_DEV_W_FQ,
        INCR_DEV_W_RANGES,
        INCR_DEV_W_REFS,
        // promoting handles, which every Gen2 GC does
        INCR_DEV_W_PROMOTE,
        INCR_DEV_W_FREE,
        INCR_DEV_WORKS
    };

    // DEVLOG: the stages of a blocking GC, to see where the pause goes
    enum IncrDevStage
    {
        INCR_DEV_ST_START,
        INCR_DEV_ST_SWEPT,
        INCR_DEV_ST_MARKED,
        INCR_DEV_ST_PLANNED,
        INCR_DEV_ST_RELOCATED,
        INCR_DEV_ST_UPDATED,
        INCR_DEV_ST_END,
        INCR_DEV_STAGES
    };

    // DEVLOG: ticks. Busy time is summed over the threads that did the work, the ends are from the start of the phase.
    struct IncrDevProfile
    {
        int64_t m_stage[INCR_DEV_STAGES];
        int64_t m_planTicks;
        int m_workers;
        int64_t m_phaseStart[INCR_DEV_PHASES];
        int64_t m_phaseWall[INCR_DEV_PHASES];
        size_t m_phaseSeq[INCR_DEV_PHASES];
        volatile int m_phaseThreads[INCR_DEV_PHASES];
        volatile size_t m_phaseLastJoin[INCR_DEV_PHASES];
        volatile int64_t m_workBusy[INCR_DEV_WORKS];
        volatile size_t m_workEnd[INCR_DEV_WORKS];
        volatile int64_t m_workCount[INCR_DEV_WORKS];
    };

    // DEVLOG: where the marking of a GC goes (the MK line). The concurrent stage is a timeline of events, in ticks from
    // the start of the GC. The blocking mark is split into its stages, and the work in them is summed over the threads.
    enum MarkDevEvent
    {
        // the barrier is concurrent, marking may start
        MK_EV_BARRIER,
        // prep starts suspending EE, EE is suspended, EE is restarted
        MK_EV_PREP,
        MK_EV_PREP_SUSPENDED,
        MK_EV_PREP_END,
        // the concurrent cleaning pass starts and is done
        MK_EV_CLEAN,
        MK_EV_CLEAN_DONE,
        // the switch to blocking, then the blocking GC starts suspending EE (the pause starts here) and EE is suspended
        MK_EV_BLOCK,
        MK_EV_SUSPEND,
        MK_EV_SUSPENDED,
        // the first round of concurrent marking through dependent handles starts (after the cleaning pass)
        MK_EV_DH,
        // the second pass of concurrent cleaning starts (after the dependent handle rounds, see gcConcCleanPasses)
        MK_EV_RECLEAN,
        // the waits for the helpers to leave start, before the first and the second pass of cleaning (see HandshakeDevProfile)
        MK_EV_WAIT1,
        MK_EV_WAIT2,
        MK_EVENTS
    };

    // DEVLOG: the steps of HelpOnceCoreInner, to tell where a helper spent its call
    enum HelpDevStep
    {
        HS_ENTER,
        HS_STACKS,
        HS_SWEEP,
        HS_BARRIER,
        HS_DEMOTED_REUSABLE,
        HS_OWN_STACK,
        HS_DEMOTED_DRAIN,
        HS_HANDLES,
        HS_CARDS,
        HS_PRE_DRAIN,
        HS_PREP,
        HS_CLEAN_SKIP,
        HS_CLEAN,
        HS_CCDH,
        HS_FINAL_DRAIN,
        HS_STEPS
    };

    // DEVLOG: a wait for the helpers to leave, before a pass of concurrent cleaning can start (see HelpOnceCore).
    // It waits for the threads that are in HelpOnceCoreInner when it starts. The last of them to leave is described.
    struct HandshakeDevProfile
    {
        // m_ccHelpersNum when the wait started, the helpers that left during the wait and how many of those were workers
        int m_helpersAtWait;
        volatile int m_left;
        volatile int m_leftWorkers;
        volatile int m_lock;
        // the last helper to leave: when its call started and when it left (absolute ticks), whether it is a worker,
        // the CPU time of its call (thread cycles, in GetTimeStamp ticks), the step it left from, and its longest step
        int64_t m_lastIn;
        int64_t m_lastOut;
        int m_lastWorker;
        int64_t m_lastCycles;
        int m_lastStep;
        int m_lastMaxStep;
        int64_t m_lastMaxStepTicks;
    };

    // the ends of the stages of BlockingMark
    enum MarkDevStage
    {
        MK_ST_START,
        MK_ST_STRONG,
        MK_ST_DH,
        MK_ST_AFTER,
        MK_ST_SWEAK,
        MK_ST_FIN,
        MK_ST_NEWR,
        MK_ST_END,
        MK_STAGES
    };

    enum MarkDevWork
    {
        // MarkStrongReferencesWorker, all of it, and its root scans
        MK_W_STRONG,
        MK_W_OWN_STACK,
        MK_W_HANDLES,
        // all stacks, the f-queue and demoted objects
        MK_W_ROOTS,
        // all blocking drains and cleanings, in any stage
        MK_W_DRAIN,
        MK_W_CLEAN,
        MK_W_HAS_DIRTY,
        // dependent handle scans (the initial one and the rescans), short weak handles, finalizable regions, critical finalizables
        MK_W_DH,
        MK_W_SWEAK,
        MK_W_FIN,
        MK_W_CF,
        // the concurrent dependent handle scans
        MK_W_CCDH,
        MK_WORKS
    };

    enum MarkDevCount
    {
        // concurrent draining: objects scanned and marked, references not marked since the child was in a thread-local region
        MK_C_CC_SCANNED,
        MK_C_CC_MARKED,
        MK_C_CC_DEFERRED,
        // concurrent cleaning: dirty groups and cards cleaned, marked objects visited in them and the children that they marked,
        // dirty groups left for later since their region was allocating (or not ready), references not marked as above
        MK_C_CC_GROUPS,
        MK_C_CC_CARDS,
        MK_C_CC_OBJS,
        MK_C_CC_CARD_MARKED,
        MK_C_CC_ALLOCATING,
        MK_C_CC_CLEAN_DEFERRED,
        // blocking draining: objects scanned and marked, the marked ones that are in Gen0/Gen1 regions, and their bytes
        MK_C_SCANNED,
        MK_C_MARKED,
        MK_C_MARKED_BYTES,
        MK_C_YOUNG,
        MK_C_YOUNG_BYTES,
        // blocking cleaning: dirty groups (and the ones in Gen0/Gen1 regions) and cards cleaned, marked objects visited
        // in them and the children that they marked
        MK_C_GROUPS,
        MK_C_YOUNG_GROUPS,
        MK_C_CARDS,
        MK_C_OBJS,
        MK_C_CARD_MARKED,
        // rounds of DrainAndCleanWorker (all threads) and of MarkNewReachable
        MK_C_ROUNDS,
        MK_C_NEW_REACHABLE,
        // dependent handles: partitions scanned (all passes) and secondaries marked by the scans
        MK_C_DH_PARTS,
        MK_C_DH_PROMOTED,
        // finalizable regions scanned, the tracked finalizables in them, the unreachable ones, and the ones of those
        // finalized eagerly (weak references, their handle is freed right there or after the pause, see MK_C_FIN_DEFERRED)
        MK_C_FIN_REGIONS,
        MK_C_FIN_ITEMS,
        MK_C_FIN_DEAD,
        MK_C_FIN_EAGER,
        // concurrent marking through dependent handles: rounds, partitions scanned and secondaries marked (all rounds)
        MK_C_CCDH_ROUNDS,
        MK_C_CCDH_PARTS,
        MK_C_CCDH_MARKED,
        // the handles of the weak references finalized eagerly, which are freed after the pause
        MK_C_FIN_DEFERRED,
        // the handles that an earlier GC deferred and that this pause had to free
        MK_C_FIN_PAUSE_FREES,
        // the passes of concurrent cleaning after the first: as MK_C_CC_GROUPS, MK_C_CC_CARDS, MK_C_CC_OBJS, MK_C_CC_CARD_MARKED,
        // which then count only the first pass
        MK_C_RC_GROUPS,
        MK_C_RC_CARDS,
        MK_C_RC_OBJS,
        MK_C_RC_CARD_MARKED,
        MK_COUNTS
    };

    // a snapshot of the drain at the end of each stage of BlockingMark
    enum MarkDevSnap
    {
        MK_S_MARKED,
        MK_S_MARKED_BYTES,
        MK_S_YOUNG_BYTES,
        MK_S_DRAIN_BUSY,
        MK_SNAPS
    };

    struct MarkDevProfile
    {
        int64_t m_start;
        int64_t m_event[MK_EVENTS];
        int64_t m_stage[MK_STAGES];
        // GetTotalAllocatedBytes at the start, at prep and at the switch to blocking
        size_t m_allocated[3];
        size_t m_seq;
        // threads that did strong marking, and when they started, from the start of the blocking mark
        volatile int m_strongThreads;
        volatile size_t m_strongLastJoin;
        volatile int64_t m_strongJoinSum;
        volatile int64_t m_busy[MK_WORKS];
        volatile int64_t m_count[MK_COUNTS];
        int64_t m_snap[MK_STAGES][MK_SNAPS];
        // the longest scan of a single finalizable region
        volatile size_t m_finMaxRegion;
        // the waits before the first and the second pass of concurrent cleaning
        HandshakeDevProfile m_hs[2];
    };

    // DEVLOG: who freed the deferred handles (see FreeDeferredHandles)
    enum
    {
        HF_WORKER,
        HF_APP,
        HF_PAUSE,
        HF_KINDS
    };

    // chunks by how long they took: under 15, 30, 60, 120, 250, 500 usec, and longer
    static const int HF_BUCKETS = 7;

    // DEVLOG: the freeing of deferred handles, by chunk. Most of it is between GCs, so it accumulates until a GC takes it.
    struct HandleFreeDevProfile
    {
        volatile int64_t m_chunks[HF_KINDS];
        volatile int64_t m_handles[HF_KINDS];
        volatile int64_t m_ticks[HF_KINDS];
        volatile size_t m_maxTicks[HF_KINDS];
        volatile int64_t m_hist[HF_KINDS][HF_BUCKETS];
    };

    struct DECLSPEC_ALIGN(Satori::CACHE_LINE_GRANULARITY) IncrSummaryShard
    {
        // a spin lock - the critical section is a few moves in a small heap
        volatile int m_lock;
        // the best relocation sources, as a max-heap by key - the root is the worst one kept
        int m_sourceCount;
        // what the eligible regions would free (the backlog), and large regions, which do not count toward Gen2 space
        size_t m_eligibleGain;
        size_t m_largeRegions;
        // relocation targets, by their largest free bucket
        int m_targetCounts[INCR_TARGET_BUCKETS];
        SatoriIncrEntry m_sources[INCR_MAX_REGIONS];
        SatoriRegion* m_targets[INCR_TARGET_BUCKETS][INCR_SHARD_TARGETS];
        // DEVLOG
        IncrDevCensus m_devCensus;
    };

    // one shard per processor (up to INCR_MAX_SUMMARY_SHARDS), or null until low latency mode is first seen
    // or when incremental relocation is not enabled. (see IncrStartSummarizing)
    IncrSummaryShard* m_incrSummary;
    int m_incrSummaryShardCount;

    // Gen1 regions that could be sources, by shard as above. Rebuilt by every GC. (see IncrSummarizeGen1Region)
    struct DECLSPEC_ALIGN(Satori::CACHE_LINE_GRANULARITY) IncrSourceShard
    {
        volatile int m_lock;
        int m_sourceCount;
        // what the eligible regions would free, as in IncrSummaryShard
        size_t m_eligibleGain;
        SatoriIncrEntry m_sources[INCR_MAX_REGIONS];
        // DEVLOG
        IncrDevCensus m_devCensus;
    };

    IncrSourceShard* m_incrGen1Summary;

    // The candidates of the current GC, and the scratch space of selection and planning.
    // Allocated with the summary, thus null when the summary is. Only selection makes candidates, so nothing else
    // looks at this without a summary. (see IncrStartSummarizing)
    struct DECLSPEC_ALIGN(Satori::CACHE_LINE_GRANULARITY) IncrCandidates
    {
        // how many references to each candidate were recorded (with duplicates)
        // Marking threads add to these, the rest is not used while marking. Still, it does not share cache lines with the rest.
        volatile int64_t m_sourceRefs[INCR_MAX_REGIONS];
        // EXPERIMENT: what marking counted in each candidate (see gcIncrRelocMarkCounts). Marking threads add to these too.
        // Objects marked as roots are not counted, so these are a bit less than what is alive.
        volatile int64_t m_sourceLiveObjs[INCR_MAX_REGIONS];
        volatile int64_t m_sourceLiveBytes[INCR_MAX_REGIONS];
        DECLSPEC_ALIGN(Satori::CACHE_LINE_GRANULARITY) SatoriRegion* m_sources[INCR_MAX_REGIONS];
        SatoriRegion* m_targets[INCR_MAX_REGIONS];
        // what the candidates were when selected
        size_t m_sourceObjs[INCR_MAX_REGIONS];
        size_t m_sourceBytes[INCR_MAX_REGIONS];
        IncrCopyRange m_copyRanges[INCR_MAX_REGIONS];
        // which candidates (by index) are relocated, the recorded locations of the others are skipped
        bool m_keep[INCR_MAX_REGIONS + 1];

        // Selection and planning run on one thread, one at a time: selection before marking, planning in the pause after it.
        // Their temporaries would take a lot of stack.
        union
        {
            struct
            {
                SatoriIncrEntry m_sources[INCR_MAX_REGIONS];
                SatoriRegion* m_targets[INCR_MAX_REGIONS * 2];
                SatoriRegion* m_sortedSources[INCR_MAX_REGIONS];
                int m_shardTargets[INCR_MAX_SUMMARY_SHARDS][INCR_TARGET_BUCKETS];
            } m_select;

            struct
            {
                SatoriRegion* m_keep[INCR_MAX_REGIONS];
                size_t m_keepCost[INCR_MAX_REGIONS];
                size_t m_keepGain[INCR_MAX_REGIONS];
                size_t m_keepRefs[INCR_MAX_REGIONS];
                int m_keepIndex[INCR_MAX_REGIONS];
                // the kept ones, by index into the arrays above, in the order of dropping and then of relocating
                int m_keepOrder[INCR_MAX_REGIONS];
            } m_plan;
        } m_scratch;
    };

    IncrCandidates* m_incrCandidates;

    // DEVLOG-BEGIN: what selection, planning and relocation did in the current GC. Logged when SATORI_LOG_DIR is set.
    struct IncrDevStats
    {
        // selection
        bool m_selected;
        int m_summarySources;
        int m_summaryGen1Sources;
        int m_mergedSources;
        size_t m_eligibleGain;
        size_t m_gen2Space;
        size_t m_toleratedBacklog;
        size_t m_neededGain;
        double m_budgetUs;
        double m_fixedUs;
        double m_usPerUnit;
        double m_refsPerObj;
        size_t m_unitsBudget;
        int m_selectedSources;
        int m_selectedGen1Sources;
        size_t m_selectedGain;
        size_t m_selectedUnits;
        int m_skippedForBudget;
        // 0 - nothing needed, 1 - need met, 2 - ran out of candidates, 3 - no room for anything in the budget
        int m_stopReason;
        bool m_probe;
        int m_targetsFound;
        int m_targetsSelected;
        // planning
        int64_t m_recordedRefs;
        size_t m_maxRecordedRefs;
        int m_abandonReason;
        int m_unmovable;
        int m_droppedForBudget;
        int m_notInQueue;
        int m_relocating;
        size_t m_plannedUnits;
        size_t m_plannedGain;
        double m_predictedUs;
        // relocation
        int m_emptyAtRelocation;
        int64_t m_copiedBytes;
        double m_measuredUs;
        double m_rootsUs;
        // sources that went to a span that fits their occupancy, and the ones that needed the live pass (see gcIncrRelocSpanFit)
        int m_spanFitHits;
        int m_spanFitMisses;
        // what marking counted in all candidates, and in the kept ones, with their occupancy as of the last sweep,
        // and the ratios that selection used (see gcIncrRelocMarkCounts)
        int64_t m_liveObjs;
        int64_t m_liveBytes;
        size_t m_selectedBytes;
        int64_t m_keptLiveBytes;
        size_t m_keptBytes;
        double m_liveObjsRatio;
        double m_liveBytesRatio;
        // regular relocation criteria, every GC
        size_t m_estimatedReclaim;
        size_t m_desiredReclaim;
        size_t m_relocatableActual;
        size_t m_relocatedRegions;
        bool m_regularPlanned;
        // the heap when the blocking stage starts, all sweeping done (what the previous GC left plus allocations since)
        size_t m_preGen1Regions;
        size_t m_preGen2Regions;
        size_t m_preOccupancy[3];
        size_t m_preInUse;
        size_t m_preCommitted;
        size_t m_condemnedRegions;
        // the GC, filled when it is done
        size_t m_tMs;
        size_t m_gcIndex;
        int m_generation;
        bool m_lowLatency;
        bool m_concurrent;
        bool m_promoteAll;
        bool m_forceCompact;
        // 0 - no relocation, 1 - regular, 2 - incremental
        int m_relocKind;
        size_t m_pauseUs;
        size_t m_postInUse;
        size_t m_postCommitted;
        // the census of the summary when selection started (Gen2, then Gen1), when there is a summary
        bool m_hasCensus;
        int64_t m_censusCount[2][INCR_DEV_CLASSES];
        int64_t m_censusFree[2][INCR_DEV_CLASSES];
        // what selection estimated for what it selected
        size_t m_selectedObjs;
        double m_selectedRefsEstimate;
        IncrDevProfile m_prof;
        MarkDevProfile m_mark;
        HandleFreeDevProfile m_hf;
    };

    IncrDevStats m_incrDev;
    static bool DevLogEnabled();
    // ticks, when profiling an incremental relocation, otherwise 0
    int64_t DevTicks();
    void DevStage(int stage);
    void DevPhaseStart(int phase);
    void DevPhaseEnd(int phase);
    // a thread did a piece of work of the phase, from start (DevTicks) to now
    void DevWork(int phase, int work, int64_t start);
    // the marking profile (see MarkDevProfile). Starts with the GC, events and stages are noted once.
    void DevMarkStart();
    void DevMarkEvent(int ev);
    void DevMarkStage(int stage);
    // a thread did a piece of marking work, from start (DevMarkTicks) to now
    void DevMarkWork(int work, int64_t start);
    void DevMarkJoin(int64_t start);
    void DevMarkAdd(int counter, int64_t value);
    // a thread freed a chunk of deferred handles, from start (DevMarkTicks) to now
    void DevHandleFrees(int64_t start, size_t count);
    // a helper call of HelpOnceCoreInner, for the waits before the passes of cleaning (see HandshakeDevProfile).
    // DevHelpLeave is called while the thread is still counted as a helper, if DevHelpEnter returned true.
    static bool DevHelpEnter();
    static void DevHelpStep(int step);
    void DevHelpLeave();
    // a wait for the helpers to leave has started before the given pass of cleaning
    void DevHelpWait(int pass);
    // MarkFn<false> that counts the secondaries that the dependent handle scans mark
    static void DevMarkFnDh(PTR_PTR_Object ppObject, ScanContext* sc, uint32_t flags);
    static int IncrDevClassify(SatoriRegion* region, bool gen1);
    static void IncrDevCount(IncrDevCensus& census, SatoriRegion* region, int cls);
    void IncrDevTakeCensus();
    // fills in the GC part of the stats and returns a copy to log once EE is restarted
    void DevCaptureGc(IncrDevStats& snapshot, size_t pauseUsecs);
    static void DevWriteGc(const IncrDevStats& snapshot);
    // DEVLOG-END

private:
    size_t Gen1RegionCount();
    size_t Gen2RegionCount();
    size_t RegionCount();

    // Low latency mode relocates incrementally. (EXPERIMENT: so does normal mode, if asked, see gcIncrRelocNormal)
    bool IsIncrementalRelocationMode();

    static void DeactivateFn(gc_alloc_context* context, void* param);
    static void ConcurrentPhasePrepFn(gc_alloc_context* gcContext, void* param);

    template <bool isConservative>
    static void MarkFn(PTR_PTR_Object ppObject, ScanContext* sc, uint32_t flags);

    template <bool isConservative>
    static void UpdateFn(PTR_PTR_Object ppObject, ScanContext* sc, uint32_t flags);

    template <bool isConservative>
    static void MarkFnConcurrent(PTR_PTR_Object ppObject, ScanContext* sc, uint32_t flags);

    static void WorkerThreadMainLoop(void* param);
    int MaxWorkers();
    int64_t HelpQuantumTimeStampTicks();
    int64_t HelpQuantumOsTicks();
    void AskForHelp();
    void MaybeAskForHelpOnce(bool& askedForHelp);
    void RunWithHelp(void(SatoriRecycler::* method)());
    bool HelpOnceCore(bool minQuantum);
    bool HelpOnceCoreInner(bool minQuantum, bool& ranPrep, int& prepPriority);

    void PushToEphemeralQueues(SatoriRegion* region);
    void PushNurseryRegion(SatoriShardedRegionQueue* queue, SatoriRegion* region);
    void PushToEphemeralBatch(SatoriShardedRegionQueue::Batch* eph, SatoriRegion* region);
    void PushToTenuredQueues(SatoriRegion* region);

    void AdjustHeuristics();
    void DeactivateAllocatingRegions();
    void RequestCollection(CollectionRequest* request, size_t requestNumber);

    void IncrementRootScanTicket();
    void IncrementCardScanTicket();
    uint8_t GetCardScanTicket();

    void MarkOwnStack(gc_alloc_context* aContext, MarkContext* markContext);
    void MarkThroughCards();
    bool MarkThroughCardsConcurrent(int64_t deadline);
    void MarkDemoted(SatoriRegion* curRegion, MarkContext* markContext);
    void MarkDemotedInReusable(SatoriRegion* curRegion, MarkContext* markContext);
    bool TryTakeGen0CandidateForMarking(SatoriRegion* region);
    void MarkAllStacksFinalizationAndDemotedRoots();

    void PushToMarkQueuesSlow(SatoriWorkChunk*& currentWorkChunk, SatoriObject* o);
    void DrainMarkQueues(SatoriWorkChunk* srcChunk = nullptr);
    template <bool recording>
    void DrainMarkQueuesCore(SatoriWorkChunk* srcChunk);
    void MarkOwnStackAndDrainQueues();
    void MarkOwnStackOrDrainQueuesConcurrent(int64_t deadline);
    bool MarkDemotedAndDrainQueuesConcurrent(int64_t deadline);
    bool MarkDemotedInReusableConcurrent(int64_t deadline);
    void PushOrReturnWorkChunk(SatoriWorkChunk * srcChunk);
    bool DrainMarkQueuesConcurrent(SatoriWorkChunk* srcChunk = nullptr, int64_t deadline = 0);
    template <bool recording>
    bool DrainMarkQueuesConcurrentCore(SatoriWorkChunk* srcChunk, int64_t deadline);

    bool HasDirtyCards();
    bool CleanCardsConcurrent(int64_t deadline);
    template <bool recording>
    bool CleanCardsConcurrentCore(int64_t deadline);
    void CleanCards();
    template <bool recording>
    void CleanCardsCore();
    bool MarkHandles(int64_t deadline = 0);
    bool MarkDependentHandlesConcurrent(int64_t deadline);
    static void MarkDhSecondaryConcurrent(PTR_PTR_Object ppPrimary, PTR_PTR_Object ppSecondary, ScanContext* sc);
    void ShortWeakPtrScan();
    void ShortWeakPtrScanWorker();
    void LongWeakPtrScan();
    void LongWeakPtrScanWorker();

    void ScanFinalizables();
    void ScanFinalizableRegions(SatoriShardedRegionQueue* regions, MarkContext* markContext, SatoriShardedRegionQueue::Batch* pending, SatoriShardedRegionQueue::Batch* eph, SatoriShardedRegionQueue::Batch* ten);
    void ScanAllFinalizableRegionsWorker();
    void QueueCriticalFinalizablesWorker();
    static bool DeferHandleDestroy(OBJECTHANDLE handle, uint32_t type);
    void PushDeferredHandles(SatoriWorkChunk* chunk);
    void FreeDeferredHandles(SatoriWorkChunk* chunk);

    void DependentHandlesScan();
    void DependentHandlesInitialScan();
    void DependentHandlesInitialScanWorker();
    void DependentHandlesRescan();
    void DependentHandlesRescanWorker();

    void BlockingCollect();
    // for profiling purposes Gen1 and Gen2 GC have distinct entrypoints, but the same implementation
    void BlockingCollect1();
    void BlockingCollect2();
    void BlockingCollectImpl();
    void NoteInUse();
    void BlockingMark();
    void MarkNewReachable();
    void DrainAndCleanWorker();
    void MarkStrongReferences();
    void MarkStrongReferencesWorker();
#ifdef FEATURE_JAVAMARSHAL
    void MarkBridgeObjects();
#endif

    void Plan();
    void PlanWorker();
    void PlanRegions(SatoriShardedRegionQueue* regions);
    void DenyRelocation();

    void AddTenuredRegionsToPlan(SatoriShardedRegionQueue* regions);
    void AddRelocationTarget(SatoriRegion* region);
    SatoriRegion* TryGetRelocationTarget(size_t size, bool existingRegionOnly);
    SatoriRegion* GetOrAddRelocationTarget(SatoriRegion * region, size_t allocSize);

    void Relocate();
    void RelocateWorker();
    void RelocateRegion(SatoriRegion* region);
    bool RelocateRegionSplit(SatoriRegion* relocationSource, size_t maxBytesToCopy);
    void FreeLogicallyEmptyRegion(SatoriRegion* curRegion, bool hasMarks);
    void FreeRelocatedRegionsWorker();

    void PromoteHandlesAndFreeRelocatedRegions();
    void PromoteSurvivedHandlesAndFreeRelocatedRegionsWorker();

    void Update();
    void UpdateRootsWorker();
    void UpdateRegionsWorker();
    void UpdatePointersThroughCards();
    void UpdatePointersInObjectRanges();
    void UpdatePointersInPromotedObjects();
    void UpdateRegions(SatoriShardedRegionQueue* queue, SatoriShardedRegionQueue::Batch* deferredFirst, SatoriShardedRegionQueue::Batch* deferredRest);

    void KeepRegion(SatoriRegion* curRegion);
    bool ShouldReuse(SatoriRegion* curRegion);
    void DrainDeferredSweepQueue();
    void DrainReusableQueue(bool claimShards);
    void DrainReusableQueueWorker();
    bool DrainDeferredSweepQueueConcurrent(int64_t deadline = 0);
    void DrainDeferredSweepQueueWorkerFn();
    void SweepAndReturnRegion(SatoriRegion* curRegion);

    void UpdateGcCounters(int64_t blockingStart);

    void InitializeIncrementalRelocation();
    void SelectIncrementalRelocationCandidates();
    static void IncrEvaluateRegion(SatoriRegion* region, double refsPerObj, bool gen1, SatoriIncrRegionInfo& info);
    void IncrSummarizeRegion(SatoriRegion* region);
    void IncrSummarizeGen1Region(SatoriRegion* region);
    void IncrStartSummarizing();
    void IncrSummaryReset();
    void IncrGen1SummaryReset();
    void PlanIncrementalRelocation();
    void CancelIncrementalRelocation();
    void CalibrateIncrementalRelocation();
    void PublishRecordedRefs(SatoriWorkChunk*& chunk);
    void PushRecordedChunk(SatoriWorkChunk* chunk);
    bool RecordRelocationRefSlow(SatoriWorkChunk*& chunk, SatoriObject* entry);
    void AddRecordedRefCounts(const IncrMarkCounts* counts);
    void AbandonIncrementalRelocation();
    void FreeRecordedRefs();
    void UpdateRecordedRefsWorker();
#if _DEBUG
    void VerifyIncrementalRelocation();
#endif

    void ASSERT_NO_WORK();
};

#endif
