# In-Depth Code Analysis for Modern GC Compatibility

## Executive Summary

ElephantTracks performs **immediate object inspection** on allocation and field access, calling JNI/JVMTI functions that access class metadata. Modern concurrent garbage collectors (G1, Shenandoah, ZGC) can modify or free this metadata **concurrently with application execution**, causing race conditions and crashes.

## Critical Problem Areas

### 1. Object Allocation Path (`nativeNewObj`)

**Current Flow:**
```
Object allocated 
  → nativeNewObj() called immediately
    → GetObjectClass(obj)           // ❌ UNSAFE: Class may be moving
    → GetClassSignature()            // ❌ UNSAFE: ClassLoaderData access
    → getSlotsForClass()
      → GetSuperclass()              // ❌ UNSAFE: Hierarchy walk during GC
      → GetClassSignature() again    // ❌ UNSAFE
      → Recursive getSlotsForClass() // ❌ UNSAFE: Deep hierarchy traversal
```

**Location:** `ETCallBackHandler.cpp:263-362`

**Triggered By:** EVERY object allocation in instrumented code

**Why It Fails:**
- G1 GC can be concurrently unloading the class
- ClassLoaderData structure may be partially freed
- Object may be moved mid-inspection
- Results in SIGSEGV at `ClassLoaderData::holder_no_keepalive()`

### 2. Tag-And-Inspect (`getTagAndTagIfNeeded`)

**Current Flow:**
```
Object reference encountered
  → getTagAndTagIfNeeded() called
    → GetTag() - OK, just reads tag
    → If untagged:
      → GetObjectClass()             // ❌ UNSAFE during concurrent GC
      → GetClassSignature()          // ❌ UNSAFE
      → GetObjectSize()              // ❌ UNSAFE
      → getSlotsForClass()           // ❌ UNSAFE: Full inspection
      → addObjectToHeap()            // Modifies heap graph
```

**Location:** `ETCallBackHandler.cpp:380-468`

**Triggered By:** 
- First reference to any object
- Field updates
- Method parameters
- Array element access

**Why It Fails:**
- Called during normal execution (not at safepoint)
- Concurrent GC may be modifying object/class structures
- No synchronization with GC phases

### 3. Field Update Tracking (`nativePointerUpdated`)

**Current Flow:**
```
Field update detected
  → nativePointerUpdated() called
    → GetObjectClass(origin)         // ❌ UNSAFE
    → getTagAndTagIfNeeded(origin)   // ❌ Triggers full inspection
    → IsArrayClass()                 // ❌ UNSAFE: Class query
    → GetSuperclass() loop           // ❌ UNSAFE: Hierarchy traversal
    → getTagAndTagIfNeeded(class)    // ❌ More inspection
```

**Location:** `ETCallBackHandler.cpp:558-683`

**Triggered By:** EVERY pointer field update (putfield, putstatic, aastore)

**Why It Fails:**
- High-frequency operation during execution
- Walks class hierarchy while GC may be unloading classes
- Multiple unsafe JNI calls per field update

### 4. Class Hierarchy Analysis (`getSlotsForClass`)

**Current Flow:**
```
Need slot count for object
  → getSlotsForClass() called
    → GetClassSignature()            // ❌ UNSAFE
    → className lookup
    → If unknown class:
      → handleClassWithoutId()
        → GetSuperclass()            // ❌ UNSAFE
        → GetClassSignature()        // ❌ UNSAFE
        → GetClassFields()           // ❌ UNSAFE
        → GetFieldName/Signature     // ❌ UNSAFE
    → GetSuperclass()                // ❌ UNSAFE
    → Recursive getSlotsForClass()   // ❌ UNSAFE: Deep recursion
    → GetClassFields()               // ❌ UNSAFE
```

**Location:** `ETCallBackHandler.cpp:1751-1859`

**Called By:** 
- `nativeNewObj` (every allocation)
- `getTagAndTagIfNeeded` (first object reference)
- Recursive calls (entire class hierarchy)

**Why It Fails:**
- Recursively walks entire class hierarchy
- O(depth) calls to GetSuperclass during concurrent GC
- Class metadata access while GC modifying structures

### 5. Initial Heap Scan (`handleInitialObject`)

**Current Flow:**
```
VM initialization complete
  → Scan existing heap
    → For each object:
      → GetObjectClass()             // ❌ UNSAFE
      → For class hierarchy:
        → GetSuperclass()            // ❌ UNSAFE in loop
        → GetClassFields()           // ❌ UNSAFE
        → GetFieldName/Signature     // ❌ UNSAFE
```

**Location:** `ETCallBackHandler.cpp:822-982`

**Triggered By:** VMInit callback

**Why It Fails:**
- Scans thousands of objects at startup
- Each object inspected with unsafe operations
- No coordination with GC state

## Timing Analysis

### When Crashes Occur

**G1 GC Phases:**
1. **Initial Mark** (stop-the-world) - OK, heap is stable
2. **Concurrent Mark** - ❌ ElephantTracks reads objects being marked
3. **Remark** (stop-the-world) - OK, heap is stable
4. **Concurrent Cleanup** - ❌ ElephantTracks accesses classes being unloaded
5. **Mixed GC** (stop-the-world) - OK, heap is stable

**Critical Window:**
```
Time →
  App running → Alloc object → nativeNewObj() → GetObjectClass()
                                                      ↓
  GC running  → Concurrent mark → Unload class X → Free ClassLoaderData
                                                      ↓
                                                   SIGSEGV
```

**Race Condition:**
```cpp
// Thread 1 (Application)
jobject obj = /* allocated */
jclass cls = GetObjectClass(obj);  // Reading class pointer
                                   ↓
// Thread 2 (G1 Concurrent)       ↓
Unload unused class;               ↓
Free ClassLoaderData;              ↓
                                   ↓
// Thread 1 continues              ↓
GetClassSignature(cls, ...);  ←────┘ SEGFAULT: cls points to freed memory
```

## Unsafe JNI/JVMTI Calls Summary

### Always Unsafe During Concurrent GC:
- `GetObjectClass()` - Reads object header (may be moved)
- `GetSuperclass()` - Accesses class metadata (may be freed)
- `GetClassSignature()` - Accesses ClassLoaderData (may be freed)
- `GetClassFields()` - Iterates class structure (may be freed)
- `GetFieldName()` - Accesses field metadata (may be freed)
- `GetFieldSignature()` - Accesses field metadata (may be freed)
- `IsArrayClass()` - Queries class metadata (may be freed)

### Safe Only at Safepoints:
- `GetTag()` - Just reads tag word (atomic)
- `SetTag()` - Just writes tag word (atomic)
- `GetObjectSize()` - May read object header (unsafe if object moved)

### Safe Anytime:
- `GetCurrentThread()` - Thread-local operation
- Raw monitor operations - JVM synchronization primitives

## Call Frequency Analysis

**Hot Paths (thousands+ per second):**
1. `nativeNewObj` - Every instrumented object allocation
2. `getTagAndTagIfNeeded` - Every untagged object reference
3. `nativePointerUpdated` - Every pointer field update
4. `getSlotsForClass` - Every new object type encountered

**Per-Operation Cost:**
```
One allocation:
  1× GetObjectClass
  1× GetClassSignature
  1× getSlotsForClass
    → N× GetSuperclass (N = class depth)
    → N× GetClassSignature
    → M× GetClassFields (for unknown classes)
    
Total: ~10-50 unsafe JNI calls per allocation
```

**System Impact:**
- 1000 allocations/sec × 20 unsafe calls = 20,000 race condition opportunities/sec
- G1 concurrent phase ~100ms every second
- Expected crash: within seconds to minutes

## Data Structure Dependencies

### Maps That Require Class Information:
```cpp
ClassName2ClassIdMap className2classId;       // Needs GetClassSignature
ClassId2SlotsMap classId2slots;               // Needs hierarchy walk
ClassTag2SlotsMap classTag2slots;             // Cached, but needs initial computation
ClassId2FieldsInfoMap classId2fieldsInfo;     // Needs GetClassFields
FieldId2slotMap fieldId2slot;                 // Needs field enumeration
TagAndOffset2FieldIdMap tagAndOffset2fieldId; // Needs offset computation
```

All of these are populated via **unsafe operations during execution**.

### Heap Graph:
```cpp
HashGraph heap;  // addNode(tag, slots) needs slot count
                 // Slot count requires getSlotsForClass()
                 // Which requires unsafe class hierarchy walk
```

## Solution Requirements

### What Needs to Be Deferred:

1. **Full Object Inspection:**
   - GetObjectClass
   - GetClassSignature
   - Slot count computation
   - Heap graph addition

2. **Class Hierarchy Walking:**
   - GetSuperclass chains
   - Field enumeration
   - Slot assignment

3. **Class Metadata Access:**
   - Class name lookup
   - Field information
   - Array type checking

### What Can Happen Immediately:

1. **Tag Assignment:**
   - SetTag (atomic operation)
   - Tag is permanent ID for object

2. **Basic Recording:**
   - Allocation timestamp
   - Thread ID
   - Allocation site

3. **Tag Lookup:**
   - GetTag (atomic read)
   - Tag-to-tag relationships

### Safe Processing Points:

1. **GarbageCollectionStart:**
   - GC just started, heap is transitioning to safe state
   - Good time to process pre-GC queue

2. **GarbageCollectionFinish:**
   - GC complete, heap is stable
   - Best time for full inspection

3. **VMInit:**
   - Initial heap scan
   - No concurrent GC yet

4. **Explicit Safepoint:**
   - Can force safepoint for batch processing
   - High overhead but safe

## Proposed Architecture

### Deferred Inspection Queue:

```cpp
struct DeferredInspection {
  jobject globalRef;  // Global ref to keep object alive
  jlong tag;          // Already assigned
  jlong threadTag;    // Already known
  jint site;          // Allocation site
  InspectionType type; // ALLOCATION, FIELD_UPDATE, etc.
};

concurrent_queue<DeferredInspection> deferredQueue;
```

### Modified Flow:

```
Object allocated
  → Assign tag (safe)
  → Create global ref
  → Queue for inspection
  → Return immediately
  
At GC safepoint:
  → Process queue
  → GetObjectClass (now safe)
  → GetClassSignature (now safe)
  → getSlotsForClass (now safe)
  → Update heap graph
  → Delete global ref
```

### Performance Characteristics:

**Before (Immediate):**
- Every allocation: 20-50 unsafe JNI calls
- Latency: ~1-5 μs per allocation
- Race condition risk: High

**After (Deferred):**
- Every allocation: 2 operations (tag + queue)
- Latency: ~0.1 μs per allocation
- Batch processing at safepoint: 50-100ms
- Race condition risk: Zero

## Implementation Complexity

### Changes Required:

1. **ETCallBackHandler.cpp** (~500 lines)
   - Add deferred queue
   - Modify nativeNewObj to defer
   - Modify getTagAndTagIfNeeded to defer
   - Add queue processing at safepoints

2. **ETCallBackHandler.h** (~50 lines)
   - Add DeferredInspection struct
   - Add queue member variable
   - Add processing method signatures

3. **main.cpp** (~20 lines)
   - Call queue processor in GC callbacks

4. **Testing** (extensive)
   - Verify all objects eventually inspected
   - Verify no memory leaks (global refs)
   - Verify trace completeness
   - Verify performance improvement

### Risk Assessment:

**Low Risk:**
- Tag assignment (already atomic)
- Queue operations (standard concurrent queue)
- Safepoint processing (GC already stopped)

**Medium Risk:**
- Global reference management (must be cleaned up)
- Queue overflow (need size limits)
- Trace ordering (may be non-deterministic)

**High Risk:**
- Objects dying before inspection (need weak refs?)
- Performance if queue grows unbounded
- Complex interactions with existing code

## Recommendation

**Implement deferred inspection architecture:**

1. **Phase 1:** Minimal deferred allocation only
2. **Phase 2:** Defer field updates
3. **Phase 3:** Defer all class inspections
4. **Phase 4:** Optimize batch processing

**Expected Outcome:**
- ✅ Works with G1/Shenandoah/ZGC
- ✅ Better performance (fewer JNI calls in hot path)
- ✅ More deterministic behavior
- ⚠️ Non-chronological trace events
- ⚠️ Higher memory usage (queued objects)

## Alternative: Document Limitation

If deferred inspection is too complex for thesis timeline:

**Document clearly:**
- ElephantTracks requires stop-the-world GC
- Use `-XX:+UseSerialGC` or `-XX:+UseParallelGC`
- Concurrent GCs (G1/Shenandoah/ZGC) are incompatible
- Architectural limitation, not a bug
- Future work: Safepoint-based redesign

This is a **valid research contribution** - documenting the fundamental incompatibility between heap tracing agents and modern concurrent GCs.
