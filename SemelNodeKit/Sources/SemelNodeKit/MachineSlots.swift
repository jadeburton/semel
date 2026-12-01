//
//  MachineSlots.swift
//  SemelNodeKit
//
//  One budget of tool processes for every engine of this user on this Mac (B-172). Each
//  engine computes `SEMEL_JOBS` nodes at once, its own count; several engines — one per
//  agent's worktree — each counting the cores would run that many times too many tools. So
//  a tool launch takes one of `SEMEL_MACHINE_JOBS` slots, the core count unless set, shared
//  by every engine through lock files in the user's temporary folder, and holds it until
//  the tool exits. The kernel lets a lock go with its process, so an engine that dies
//  frees what it held. A single engine waits for nothing it did not wait for before.

import Foundation

public enum MachineSlots {

    /// The environment variable: a positive integer, the tools every engine of this user
    /// runs at once between them. Unset, the machine's core count.
    public static let variable = "SEMEL_MACHINE_JOBS"

    /// How many slots there are.
    public static var count: Int {
        let declared = ProcessInfo.processInfo.environment[variable].flatMap(Int.init) ?? 0
        return declared > 0 ? declared : MachineQuery.activeProcessorCount
    }

    /// Where the slots' lock files are: the user's temporary folder, which every process of
    /// the user is given, so every engine finds the same ones.
    public static var folder: URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("semel-machine-slots", isDirectory: true)
    }

    /// A slot taken: released when the tool it was taken for has exited.
    public final class Slot {
        private let descriptor: Int32

        fileprivate init(descriptor: Int32) {
            self.descriptor = descriptor
        }

        public func release() {
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
    }

    /// Takes the first free slot of `count`, waiting while every one is held. Nil when the
    /// slots cannot be made — a folder that cannot be written — in which case the tool runs
    /// as it did before there were slots: a budget that cannot be kept stops no build.
    public static func take(of count: Int = MachineSlots.count, in folder: URL = MachineSlots.folder) -> Slot? {
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else {
            return nil
        }
        let descriptors: [Int32] = (0..<count).map { index in
            open(folder.appendingPathComponent("slot-\(index)").path, O_CREAT | O_RDWR, 0o600)
        }
        guard descriptors.allSatisfy({ $0 >= 0 }) else {
            descriptors.filter { $0 >= 0 }.forEach { close($0) }
            return nil
        }
        // Poll rather than block on one slot: whichever frees first is the one taken.
        while true {
            for (index, descriptor) in descriptors.enumerated() where flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                for (other, unused) in descriptors.enumerated() where other != index {
                    close(unused)
                }
                return Slot(descriptor: descriptor)
            }
            usleep(20_000)
        }
    }
}
