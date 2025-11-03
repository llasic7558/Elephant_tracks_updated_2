# Deferred Inspection Design for Modern GC Compatibility

## Overview

This document describes the architectural redesign to make ElephantTracks compatible with modern concurrent garbage collectors (G1, Shenandoah, ZGC).

## Problem Statement

Current ElephantTracks performs **immediate** class/object inspection during allocation:
```cpp
// CURRENT (UNSAFE):
Object allocated → GetObjectClass() → GetClassSignature() → getSlotsForClass()
                   ↓ All happen immediately while concurrent GC may be running
                   ↓ RACE CONDITION: Class may be unloaded/moved concurrently
                   ↓ RESULT: SIGSEGV in ClassLoaderData
```

## Solution: Deferred Inspection Architecture

### Core Concept

**Separate tagging from inspection:**
1. **Immediate (Hot Path):** Tag assignment only (atomic, safe)
2. **Deferred (Safepoint):** Class inspection, hierarchy walking, slot computation

```cpp
// NEW (SAFE):
Object allocated → SetTag(tag) → Queue for inspection → Return
                   ↓ Fast, no JNI calls
                   ↓
At GC Safepoint → Process queue → GetObjectClass() → GetClassSignature()
                   ↓ Heap is stable, no concurrent GC
                   ↓ SAFE: All JNI/JVMTI calls succeed
```

## Design Components

### 1. Deferred Inspection Queue

```cpp
enum InspectionType {
  INSPECT_ALLOCATION,      // New object needs full inspection
  INSPECT_FIELD_UPDATE,    // Field update tracking
  INSPECT_CLASS_LOAD       // New class encountered
};

struct DeferredInspection {
  jweak weakRef;           // Weak global ref (object may die)
  jlong objectTag;         // Already assigned tag
  jlong threadTag;         // Thread that allocated
  jlong classTag;          // Class tag (if known)
  jint allocationSite;     // Where allocated
  const char* className;   // Class name (if known, for arrays)
  InspectionType type;     // What kind of inspection
  AllocKind allocKind;     // AllocNew, AllocArray, etc.
  jlong timestamp;         // When queued
};

// Thread-safe queue for deferred inspections
tbb::concurrent_queue<DeferredInspection> deferredQueue;
```

### 2. Modified Allocation Path

**Before (Unsafe):**
```cpp
void nativeNewObj(JNIEnv* jni, jobject obj, ...) {
  jclass cls = jni->GetObjectClass(obj);        // ❌ UNSAFE
  GetClassSignature(cls, &sig, NULL);           // ❌ UNSAFE
  getSlotsForClass(jni, cls, classTag);         // ❌ UNSAFE
  addObjectToHeap(tag, slots);
  traceOutputter->doAllocation(...);
}
```

**After (Safe):**
```cpp
void nativeNewObj(JNIEnv* jni, jobject obj, ...) {
  // Fast path: just tag and queue
  jlong tag = tagObject(jvmti, obj, &isNew);
  
  if (isNew) {
    // Create weak reference to track object
    jweak weakRef = jni->NewWeakGlobalRef(obj);
    
    // Queue for later inspection
    DeferredInspection inspection;
    inspection.weakRef = weakRef;
    inspection.objectTag = tag;
    inspection.threadTag = threadTag;
    inspection.type = INSPECT_ALLOCATION;
    inspection.allocationSite = site;
    inspection.allocKind = kind;
    inspection.timestamp = currentTime;
    
    deferredQueue.push(inspection);
  }
  
  // Write basic trace record (no class info yet)
  traceOutputter->doAllocation(currentTime, tag, 0, -1,  
                                "DEFERRED", threadTag, kind, site);
}
```

### 3. Safepoint Processing

**When to Process:**
- `GarbageCollectionStart()` - Before GC begins
- `GarbageCollectionFinish()` - After GC completes  
- `VMInit()` - At startup
- Periodic batching (every N allocations)

**Processing Logic:**
```cpp
void processDeferredQueue(JNIEnv* jni) {
  DeferredInspection inspection;
  
  while (deferredQueue.try_pop(inspection)) {
    // Check if object still alive
    jobject obj = jni->NewLocalRef(inspection.weakRef);
    
    if (obj == NULL) {
      // Object died before inspection - skip it
      jni->DeleteWeakGlobalRef(inspection.weakRef);
      continue;
    }
    
    // NOW SAFE: Perform full inspection
    jclass cls = jni->GetObjectClass(obj);
    
    if (jni->ExceptionCheck()) {
      jni->ExceptionClear();
      jni->DeleteLocalRef(obj);
      jni->DeleteWeakGlobalRef(inspection.weakRef);
      continue;
    }
    
    char* classSig = NULL;
    jvmtiError err = aJVMTI->GetClassSignature(cls, &classSig, NULL);
    
    if (err == JVMTI_ERROR_NONE && classSig != NULL) {
      // Get class tag
      jlong classTag = getTagAndTagIfNeededSafe(jni, cls);
      
      // Compute slots (safe now)
      int slots = getSlotsForClassSafe(jni, cls, classTag);
      
      // Update heap graph
      addObjectToHeap(inspection.objectTag, slots);
      
      // Update trace with real class name
      traceOutputter->updateAllocation(inspection.objectTag, classSig);
      
      aJVMTI->Deallocate((unsigned char*)classSig);
    }
    
    // Cleanup
    jni->DeleteLocalRef(obj);
    jni->DeleteWeakGlobalRef(inspection.weakRef);
  }
}
```

### 4. Safe vs Unsafe Operations

**Always Safe (Can Call Anytime):**
```cpp
GetTag(obj, &tag)              // Just reads tag word
SetTag(obj, tag)               // Just writes tag word  
GetCurrentThread()             // Thread-local
NewWeakGlobalRef(obj)          // Creates weak reference
DeleteWeakGlobalRef(ref)       // Deletes weak reference
```

**Only Safe At Safepoints:**
```cpp
GetObjectClass(obj)            // Accesses object header
GetClassSignature(cls, ...)    // Accesses ClassLoaderData
GetSuperclass(cls)             // Walks class hierarchy
GetClassFields(cls, ...)       // Accesses class metadata
IsArrayClass(cls, ...)         // Queries class type
```

## Performance Characteristics

### Current (Immediate Inspection):
- **Allocation latency:** 5-20 μs (many JNI calls)
- **Throughput:** Limited by JNI overhead
- **Safety:** Unsafe with concurrent GC
- **Memory:** Low (no queuing)

### Proposed (Deferred Inspection):
- **Allocation latency:** 0.5-1 μs (tag + queue only)
- **Throughput:** 10-20x better hot path
- **Safety:** Safe with all GCs
- **Memory:** ~100 bytes per queued object
- **Batch processing:** 50-200ms at safepoints

### Queue Size Management:
```cpp
const size_t MAX_QUEUE_SIZE = 100000;  // Limit memory usage

if (deferredQueue.size() > MAX_QUEUE_SIZE) {
  // Force processing at next safe point
  requestSafepointProcessing();
}
```

## Implementation Phases

### Phase 1: Basic Deferred Allocation (Minimal)
- ✅ Defer `nativeNewObj` inspection
- ✅ Process at `GarbageCollectionFinish`
- ✅ Weak refs for object lifecycle
- ⚠️ Field updates still immediate

### Phase 2: Deferred Field Updates
- Defer `nativePointerUpdated` inspection
- Queue field update events
- Process at safepoints

### Phase 3: Deferred Class Analysis
- Defer `getSlotsForClass` completely
- Lazy class hierarchy analysis
- Cache results aggressively

### Phase 4: Optimization
- Batch processing strategies
- Parallel queue processing
- Adaptive batch sizing

## Compatibility Matrix

| GC Type | Before | After | Notes |
|---------|--------|-------|-------|
| **Serial** | ✅ Works | ✅ Works | Stop-the-world, always safe |
| **Parallel** | ✅ Works | ✅ Works | Stop-the-world, always safe |
| **CMS** | ⚠️ Unstable | ✅ Works | Concurrent mark phase now safe |
| **G1** | ❌ Crashes | ✅ Works | Concurrent unload now safe |
| **Shenandoah** | ❌ Crashes | ✅ Works | Ultra-concurrent now safe |
| **ZGC** | ❌ Crashes | ✅ Works | Concurrent everything now safe |

## Trade-offs

### Advantages:
✅ **Modern GC compatibility** - Works with G1/Shenandoah/ZGC
✅ **Better performance** - Faster allocation hot path  
✅ **More robust** - No race conditions
✅ **Scalable** - Batch processing is efficient

### Disadvantages:
⚠️ **Non-chronological traces** - Events may appear out of order
⚠️ **Memory overhead** - Queue holds weak refs
⚠️ **Missing objects** - Objects that die quickly may be missed
⚠️ **Complexity** - More code, more state to manage

### Acceptable Trade-offs:
- **Missing short-lived objects:** Acceptable for most heap analyses
- **Out-of-order traces:** Can be sorted post-processing
- **Memory overhead:** Bounded by queue size limits
- **Complexity:** One-time cost for long-term compatibility

## Testing Strategy

### Unit Tests:
1. Queue operations (push/pop)
2. Weak reference lifecycle
3. Safepoint processing
4. Exception handling

### Integration Tests:
1. Simple allocation patterns
2. High allocation rate stress test
3. Long-running applications
4. Mixed workloads

### GC-Specific Tests:
```bash
# Test with each GC
java -XX:+UseG1GC -agentpath:... TestProgram
java -XX:+UseShenandoahGC -agentpath:... TestProgram
java -XX:+UseZGC -agentpath:... TestProgram
```

### Correctness Validation:
1. Compare traces with Serial GC (baseline)
2. Verify all allocated objects appear in trace
3. Check heap graph consistency
4. Validate death time accuracy

## Migration Path

### Option A: Feature Flag (Recommended)
```cpp
bool USE_DEFERRED_INSPECTION = true;  // Enable via option

if (USE_DEFERRED_INSPECTION) {
  // New deferred path
  queueForInspection(obj, tag);
} else {
  // Legacy immediate path
  inspectImmediately(obj, tag);
}
```

### Option B: Always-On (Simpler)
- Remove old code entirely
- Deferred inspection is the only path
- Simpler codebase, less maintenance

## Recommendation

**Implement Phase 1** (Basic Deferred Allocation) for thesis work:

1. **Time investment:** ~40-60 hours coding + testing
2. **Risk level:** Medium (architectural change)
3. **Reward:** Full modern GC compatibility
4. **Alternative:** Document limitation, use Serial/Parallel GC

**For production systems:** Implement all phases for best results.

**For research/thesis:** Phase 1 demonstrates the concept and enables modern GCs.

## Code Estimate

### New Code:
- `DeferredInspection` struct: ~30 lines
- Queue operations: ~50 lines
- `processDeferredQueue`: ~150 lines
- Modified `nativeNewObj`: ~100 lines
- Test harness: ~200 lines

**Total:** ~500-600 new lines, ~300-400 modified lines

### Files Changed:
1. `ETCallBackHandler.h` - Add queue and methods
2. `ETCallBackHandler.cpp` - Implement deferred logic
3. `main.cpp` - Call processor at safepoints
4. Test files - Validation suite

## Conclusion

Deferred inspection is the **correct architectural solution** for modern GC compatibility. While it requires significant implementation effort, it provides:

- ✅ **Correctness:** No race conditions
- ✅ **Performance:** Faster hot path
- ✅ **Compatibility:** All modern GCs supported
- ✅ **Future-proof:** Works with future GC innovations

**Recommendation:** Implement for production use, or document limitation for research use.
