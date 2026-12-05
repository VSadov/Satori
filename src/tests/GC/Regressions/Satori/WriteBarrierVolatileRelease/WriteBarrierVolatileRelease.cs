// Licensed to the .NET Foundation under one or more agreements.
// The .NET Foundation licenses this file to you under the MIT license.

using System;
using System.Runtime.CompilerServices;
using System.Threading;
using Xunit;

// A volatile reference store whose runtime value is null or an external object goes through the write barrier
// when the value is not a compile-time constant, and must still have release semantics with respect to prior writes.
public static class WriteBarrierVolatileRelease
{
    private const int ThreadCount = 4;
    private const int IterationsPerThread = 200_000;
    private const int CounterBIndex = 32;

    private sealed class SharedState
    {
        public volatile object? LockState;
        public readonly int[] Counters = new int[64];
    }

    private sealed class ErrorState
    {
        public int MismatchDetected;
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public static void VolatileStoreOfNullOrExternalReleasesPriorWrites(bool useNullUnlockedValue)
    {
        object? unlockedValue = GetUnlockedValue(useNullUnlockedValue);
        object lockedValue = new object();
        var state = new SharedState { LockState = unlockedValue };
        var errorState = new ErrorState();
        var startBarrier = new Barrier(ThreadCount);

        var threads = new Thread[ThreadCount];
        for (int i = 0; i < ThreadCount; i++)
        {
            int threadIndex = i;
            threads[i] = new Thread(() => Worker(state, lockedValue, unlockedValue, startBarrier, errorState, threadIndex))
            {
                IsBackground = true
            };
            threads[i].Start();
        }

        for (int i = 0; i < ThreadCount; i++)
        {
            threads[i].Join();
        }

        Assert.Equal(0, Volatile.Read(ref errorState.MismatchDetected));
        Assert.Equal(ThreadCount * IterationsPerThread, state.Counters[0]);
        Assert.Equal(ThreadCount * IterationsPerThread, state.Counters[CounterBIndex]);
    }

    [MethodImpl(MethodImplOptions.NoInlining | MethodImplOptions.AggressiveOptimization)]
    private static void Worker(SharedState state, object lockedValue, object? unlockedValue, Barrier startBarrier, ErrorState errorState, int threadIndex)
    {
        startBarrier.SignalAndWait();
        int[] counters = state.Counters;

        for (int i = 0; i < IterationsPerThread; i++)
        {
            if (threadIndex == 0)
            {
                if (i == IterationsPerThread / 4)
                {
                    GC.Collect(1, GCCollectionMode.Forced, blocking: false);
                }
                else if (i == IterationsPerThread / 2)
                {
                    GC.Collect(2, GCCollectionMode.Forced, blocking: false);
                }
            }
            while (!ReferenceEquals(Interlocked.CompareExchange(ref state.LockState, lockedValue, unlockedValue), unlockedValue))
            {
                Thread.SpinWait(1);
            }

            int a = counters[0];
            int b = counters[CounterBIndex];
            if (a != b)
            {
                Volatile.Write(ref errorState.MismatchDetected, 1);
                ReleaseLock(state, unlockedValue);
                return;
            }

            int next = a + 1;
            counters[0] = next;
            counters[CounterBIndex] = next;
            ReleaseLock(state, unlockedValue);
        }
    }

    [MethodImpl(MethodImplOptions.NoInlining | MethodImplOptions.AggressiveOptimization)]
    private static void ReleaseLock(SharedState state, object? unlockedValue)
    {
        state.LockState = unlockedValue;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static object? GetUnlockedValue(bool useNull)
    {
        if (useNull)
        {
            return null;
        }

        // 32-byte string literal (22 + 3 * 2 aligned to 8): allocated on an external frozen segment in Checked builds and NativeAOT.
        return "abc";
    }

    [Fact]
    public static void CompareExchangeReturnsObservedValueOnHitAndMiss()
    {
        object first = new object();
        object second = new object();
        object? external = GetUnlockedValue(useNull: false);
        var state = new SharedState { LockState = first };

        Assert.Same(first, Interlocked.CompareExchange(ref state.LockState, second, comparand: null));
        Assert.Same(first, state.LockState);

        Assert.Same(first, Interlocked.CompareExchange(ref state.LockState, second, first));
        Assert.Same(second, state.LockState);

        Assert.Same(second, Interlocked.CompareExchange(ref state.LockState, external, first));
        Assert.Same(second, state.LockState);

        Assert.Same(second, Interlocked.CompareExchange(ref state.LockState, external, second));
        Assert.Same(external, state.LockState);

        Assert.Same(external, Interlocked.CompareExchange(ref state.LockState, value: null, external));
        Assert.Null(state.LockState);
    }
}
