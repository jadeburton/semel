//
//  Convergence.swift
//  SemelCore
//
//  A node whose demands do not converge (B-133). Design:
//  docs/superpowers/specs/2026-12-06-semel-non-convergence-design.md.
//
//  A static graph cannot loop: a wire that would close a cycle is refused. A value can only
//  come back round through a node that rewires itself — what it demands changes what it
//  reads, and what it reads changes what it demands back. Such a node is a function of its
//  inputs like any other, so over inputs it has already rewired itself from it makes the
//  same change again, and the settle never ends.
//
//  The engine therefore remembers one thing: per node, the inputs a write rewired it from.
//  A write that connects and disconnects nothing is not looked at: every write of a node
//  with no dynamic port, and every later write of one whose demands stand — which leaves a
//  node's first runs, over the few wires it has before it has asked for the rest.
//

import Foundation
import SemelDatabaseModels
import SemelNodeKit

/// The wires one write connected to a node's own ports and let go of, by name.
struct Rewiring: Equatable {

    var connected:    [String] = []
    var disconnected: [String] = []

    var isEmpty: Bool {
        connected.isEmpty && disconnected.isEmpty
    }

    /// Every wire the write touched, once each, sorted: what a report names.
    var wireNames: [String] {
        Set(connected).union(disconnected).sorted()
    }
}

/// What the loop remembers of the rewirings it has written since the graph was last
/// changed from outside, and the nodes it has stopped for repeating one.
///
/// Read and written on the loop's task only.
struct ConvergenceWatch {

    /// How many times a node rewires itself over the same inputs before it is stopped.
    ///
    /// One repeat is not proof. A node is a function of its inputs, so it makes the same
    /// change to its wires the second time; whether that is a loop depends on whether the
    /// graph round it answers as it did the first time, and an input still on its way to
    /// its value can bring a node past the same state twice. Nothing in a settle that
    /// converges is known to do so eight times, and a loop reaches eight in as many of its
    /// own rounds.
    static let repeatLimit = 8

    /// Per node, how many writes rewired it from each input it read. The input is kept as
    /// its hash: the count is all that is asked of it, and a collision adds one to a count
    /// that needs eight.
    private var rewiringsByNode: [ObjectID: [Int: Int]] = [:]

    /// The nodes stopped, each with the error it stands on, and whether something has
    /// scheduled it since — a run it was refused.
    private var stopped: [ObjectID: (failure: NodeValue, refusedARun: Bool)] = [:]

    /// The count of changes from outside this memory was gathered under.
    private var outsideChanges = 0

    /// Forgets everything when the graph has been changed from outside since it was
    /// gathered, and hands back the stopped nodes that were refused a run: what they are
    /// scheduled for has not been answered, and after the change it may have an answer.
    mutating func forget(unlessGatheredUnder currentOutsideChanges: Int) -> [ObjectID] {
        guard currentOutsideChanges != outsideChanges else {
            return []
        }
        let refused = stopped.filter(\.value.refusedARun).keys.sorted()
        outsideChanges  = currentOutsideChanges
        rewiringsByNode = [:]
        stopped         = [:]
        return refused
    }

    /// Records a write that rewired `nodeID` from `input`, and says how many have.
    mutating func noteRewiring(nodeID: ObjectID, from input: ProcessInput) -> Int {
        let fingerprint = Self.fingerprint(of: input)
        let times = (rewiringsByNode[nodeID]?[fingerprint] ?? 0) + 1
        rewiringsByNode[nodeID, default: [:]][fingerprint] = times
        return times
    }

    mutating func stop(nodeID: ObjectID, publishing failure: NodeValue) {
        stopped[nodeID] = (failure, false)
    }

    /// The error a stopped node stands on, noting that it was scheduled and not run; nil
    /// for a node that is not stopped.
    mutating func failureRefusingARun(nodeID: ObjectID) -> NodeValue? {
        guard let failure = stopped[nodeID]?.failure else {
            return nil
        }
        stopped[nodeID] = (failure, true)
        return failure
    }

    var isWatchingNothing: Bool {
        rewiringsByNode.isEmpty && stopped.isEmpty
    }

    /// Everything a run is a function of: the wires by port and name with their values,
    /// and the state the node carried in. Seeded per process, and never stored, ordered by
    /// or sent anywhere.
    static func fingerprint(of input: ProcessInput) -> Int {
        var hasher = Hasher()
        hasher.combine(input.inputValues)
        hasher.combine(input.previousState)
        return hasher.finalize()
    }
}
