import XCTest

/// Loading the Chromium library takes the system's allocator out of the list of malloc zones for a
/// moment. What other threads free or resize then must still belong to a zone.
final class SystemZoneStandInTests: XCTestCase {

    private var zones: [vm_address_t] {
        var list: UnsafeMutablePointer<vm_address_t>?
        var count: UInt32 = 0
        malloc_get_all_zones(mach_task_self_, nil, &list, &count)
        return Array(UnsafeBufferPointer(start: list, count: Int(count)))
    }

    func testMemoryBelongsToAZoneWhileTheSystemsIsAway() throws {
        let before = zones
        let system = try XCTUnwrap(UnsafeMutablePointer<malloc_zone_t>(bitPattern: try XCTUnwrap(before.first)))
        let small = malloc(100), large = malloc(3_000_000)
        memset(small, 7, 100)
        var isKnown: [Bool] = [], sizes: [Int] = [], lastByte: UInt8?

        VJDeckWithSystemZoneStandIn {
            // As Chromium does it, but without an allocator of its own.
            malloc_zone_unregister(system)
            isKnown = [small, large].map { malloc_zone_from_ptr($0) != nil }
            sizes = [malloc_size(small), malloc_size(large)]
            if isKnown == [true, true] {
                let grown = realloc(small, 50_000)
                lastByte = grown?.load(fromByteOffset: 99, as: UInt8.self)
                free(grown)
                free(large)
                free(calloc(10, 1000))
                free(aligned_alloc(4096, 8192))
            }
            malloc_zone_register(system)
        }

        XCTAssertEqual(isKnown, [true, true])
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(sizes.first), 100)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(sizes.last), 3_000_000)
        XCTAssertEqual(lastByte, 7)
        XCTAssertEqual(zones, before, "The stand-in is gone, and the system's zone is the default again.")
    }

    func testItRunsTheLoadOnceEachTime() {
        var count = 0
        VJDeckWithSystemZoneStandIn { count += 1 }
        VJDeckWithSystemZoneStandIn { count += 1 }
        XCTAssertEqual(count, 2)
    }
}
