// Licensed to the .NET Foundation under one or more agreements.
// The .NET Foundation licenses this file to you under the MIT license.

using System;
using System.Runtime.CompilerServices;
using Xunit;

// A huge allocation that would cross the hard limit if it committed its memory first runs a GC that releases the free memory.
// Not when a run of free memory that is committed in full can take the object: the allocation commits nothing then,
// and the GC would release that very run.
public static class HugeAllocationIntoWarmRun
{
    private const int MiB = 1024 * 1024;
    // A huge object takes a region of whole 2 MiB granules, and the region header takes the start of the first one.
    // This one fills its region to the end, so the region is committed in full, and so are its granules when it is free.
    private const int HugeLength = 64 * MiB - 48 * 1024;

    [Fact]
    public static void TestEntryPoint()
    {
        if (!Environment.Is64BitProcess ||
            !GC.GetConfigurationVariables().TryGetValue("SatoriGC", out object? satori) || satori is not true)
        {
            return;
        }

        AllocateAndDrop();
        // A GC frees the region of a dead huge object when it sweeps, and the next GC finishes the sweep.
        GC.Collect();
        GC.Collect();

        // Less room below the limit than the object takes: it fits only in the free memory that is committed.
        long committed = GC.GetGCMemoryInfo().TotalCommittedBytes;
        long limit = committed + 32 * MiB;
        AppContext.SetData("GCHeapHardLimit", (ulong)limit);
        GC.RefreshMemoryLimit();
        Assert.Equal(limit, GC.GetGCMemoryInfo().TotalAvailableMemoryBytes);

        int collections = GC.CollectionCount(2);
        byte[] huge = new byte[HugeLength];
        int collectionsAfter = GC.CollectionCount(2);
        GC.KeepAlive(huge);
        Assert.Equal(collections, collectionsAfter);
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static void AllocateAndDrop()
    {
        GC.KeepAlive(new byte[HugeLength]);
    }
}
