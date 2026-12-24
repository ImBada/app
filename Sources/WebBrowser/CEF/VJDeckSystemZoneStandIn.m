#import "VJDeckSystemZoneStandIn.h"
#import <malloc/malloc.h>

/// The system's allocator. Never cleared: a thread may still be in one of the functions below after `load`.
static malloc_zone_t *sSystem;

static size_t StandInSize(malloc_zone_t *zone, const void *pointer) { return sSystem->size(sSystem, pointer); }
static void *StandInMalloc(malloc_zone_t *zone, size_t size) { return sSystem->malloc(sSystem, size); }
static void *StandInCalloc(malloc_zone_t *zone, size_t count, size_t size) { return sSystem->calloc(sSystem, count, size); }
static void *StandInValloc(malloc_zone_t *zone, size_t size) { return sSystem->valloc(sSystem, size); }
static void StandInFree(malloc_zone_t *zone, void *pointer) { sSystem->free(sSystem, pointer); }
static void *StandInRealloc(malloc_zone_t *zone, void *pointer, size_t size) { return sSystem->realloc(sSystem, pointer, size); }
static void StandInDestroy(malloc_zone_t *zone) {}
static void *StandInMemalign(malloc_zone_t *zone, size_t alignment, size_t size) {
    return sSystem->memalign(sSystem, alignment, size);
}
static void StandInFreeDefiniteSize(malloc_zone_t *zone, void *pointer, size_t size) {
    // The zones of the thread and address sanitizers have none.
    if (sSystem->free_definite_size) sSystem->free_definite_size(sSystem, pointer, size);
    else sSystem->free(sSystem, pointer);
}

/// It has no memory of its own to list, check or lock.
static kern_return_t StandInEnumerate(task_t task, void *context, unsigned type, vm_address_t zone, memory_reader_t reader,
                                      vm_range_recorder_t recorder) { return KERN_SUCCESS; }
static size_t StandInGoodSize(malloc_zone_t *zone, size_t size) { return size; }
static boolean_t StandInCheck(malloc_zone_t *zone) { return true; }
static void StandInPrint(malloc_zone_t *zone, boolean_t verbose) {}
static void StandInLog(malloc_zone_t *zone, void *address) {}
static void StandInLock(malloc_zone_t *zone) {}
static void StandInStatistics(malloc_zone_t *zone, malloc_statistics_t *statistics) {
    *statistics = (malloc_statistics_t){0};
}
static boolean_t StandInIsLocked(malloc_zone_t *zone) { return false; }

static malloc_introspection_t sIntrospection = {
    .enumerator = StandInEnumerate,
    .good_size = StandInGoodSize,
    .check = StandInCheck,
    .print = StandInPrint,
    .log = StandInLog,
    .force_lock = StandInLock,
    .force_unlock = StandInLock,
    .statistics = StandInStatistics,
    .zone_locked = StandInIsLocked,
};

static malloc_zone_t sStandIn = {
    .size = StandInSize,
    .malloc = StandInMalloc,
    .calloc = StandInCalloc,
    .valloc = StandInValloc,
    .free = StandInFree,
    .realloc = StandInRealloc,
    .destroy = StandInDestroy,
    .zone_name = "VJDeck stand-in for the system's zone",
    .introspect = &sIntrospection,
    // Has the functions above, and none that came later.
    .version = 6,
    .memalign = StandInMemalign,
    .free_definite_size = StandInFreeDefiniteSize,
};

void VJDeckWithSystemZoneStandIn(dispatch_block_t load) {
    vm_address_t *zones = NULL;
    unsigned count = 0;
    // The first is the default one. `malloc_default_zone()` returns another that forwards to it.
    if (malloc_get_all_zones(mach_task_self(), NULL, &zones, &count) != KERN_SUCCESS || count == 0) return load();
    malloc_zone_t *system = (malloc_zone_t *)zones[0];
    if (sSystem && sSystem != system) return load();
    if (system->version < sStandIn.version || !system->memalign) return load();
    sSystem = system;
    malloc_zone_register(&sStandIn);
    load();
    malloc_zone_unregister(&sStandIn);
}
