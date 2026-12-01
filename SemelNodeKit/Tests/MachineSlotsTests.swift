//
//  MachineSlotsTests.swift
//  SemelNodeKit
//
//  One budget of tool processes for every engine of the user (B-172).
//

import Foundation
import SemelNodeKit
import XCTest

final class MachineSlotsTests: XCTestCase {

    private var folder: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("semel-machine-slots-tests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
        try super.tearDownWithError()
    }

    /// With every slot held a take waits, and takes the slot the first release frees.
    func test_aTakeWaitsWhileEverySlotIsHeldAndTakesTheOneFreed() throws {
        let first = try XCTUnwrap(MachineSlots.take(of: 2, in: folder))
        let second = try XCTUnwrap(MachineSlots.take(of: 2, in: folder))
        let taken = expectation(description: "the third take")
        let state = TakeState()
        Thread.detachNewThread { [folder] in
            let third = MachineSlots.take(of: 2, in: folder ?? URL(fileURLWithPath: "/"))
            state.finished = true
            third?.release()
            taken.fulfill()
        }

        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertFalse(state.finished, "a take with every slot held went ahead")
        second.release()
        wait(for: [taken], timeout: 10)
        first.release()
    }

    /// A slot freed by its holder's exit is free: the lock goes with the descriptor.
    func test_aReleasedSlotIsTakenAgainAtOnce() throws {
        let slot = try XCTUnwrap(MachineSlots.take(of: 1, in: folder))
        slot.release()
        let again = try XCTUnwrap(MachineSlots.take(of: 1, in: folder))
        again.release()
    }
}

private final class TakeState: @unchecked Sendable {
    var finished = false
}
