import Testing
@testable import SheafCore

private let gibibyte: UInt64 = 1_024 * 1_024 * 1_024

@Test func thumbnailCachePolicyClampsExplicitLimits() {
    let tiny = PDFThumbnailCachePolicy(byteLimit: -1, entryLimit: 0)
    #expect(tiny.byteLimit == PDFThumbnailCachePolicy.largestThumbnailBytes)
    #expect(tiny.entryLimit == 1)
    let ordinary = PDFThumbnailCachePolicy(byteLimit: 8 * 1_024 * 1_024, entryLimit: 24)
    #expect(ordinary.byteLimit == 8 * 1_024 * 1_024 && ordinary.entryLimit == 24)
}

@Test func thumbnailCachePolicyIsBoundedForEveryDevice() {
    for memory: UInt64 in [0, 1, 2 * gibibyte, 6 * gibibyte, 8 * gibibyte, 12 * gibibyte,
                           16 * gibibyte, 128 * gibibyte, .max] {
        let policy = PDFThumbnailCachePolicy(physicalMemory: memory)
        // Holds at least one rendered tile, and never becomes a second document cache.
        #expect(policy.byteLimit >= PDFThumbnailCachePolicy.largestThumbnailBytes)
        #expect(policy.byteLimit <= 64 * 1_024 * 1_024)
        #expect((1...256).contains(policy.entryLimit))
    }
}

@Test func thumbnailCachePolicyNeverShrinksWithMoreMemory() {
    let sizes: [UInt64] = [2, 4, 6, 8, 12, 16, 32, 64, 128].map { $0 * gibibyte }
    let policies = sizes.map { PDFThumbnailCachePolicy(physicalMemory: $0) }
    for (smaller, larger) in zip(policies, policies.dropFirst()) {
        #expect(smaller.byteLimit <= larger.byteLimit)
        #expect(smaller.entryLimit <= larger.entryLimit)
    }
}
