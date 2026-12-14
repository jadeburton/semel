// GraphSpecOwnWire.swift
// SemelNodeKit
//
// A demand may name the source of the demander's own wire (#276, milestone 0).
//
// A node that demands a subgraph sometimes has to wire into it something that reached the
// node itself on a static wire: a module build reads the trees the importer was given.
// The node holds that wire's value, not the tree that made it, so it cannot spell the
// source out. It can name it by role instead — "what feeds my port X, wire W" — and the
// engine's applier resolves the role against the demander's own wires when it applies the
// demand. The identity of the tree above the leaf is then exactly the identity the fully
// spelled tree would have had, since an identity is taken over its sources' identities
// (B-115), and two demanders wired to one source demand one node.
//
// The invariant this file exists to keep: a node's output is never influenced by the
// graph's structure except through its inputs, and everything it reads is in its key. The
// leaf lets a node *name* a structural position and never *see* one:
//
// - A leaf is made from the two names the node passes and nothing else. It does not read
//   the graph, or even the `ProcessInput` it is asked of, so no form of it — its fields,
//   `==`, its rendering — can differ between two graphs, whatever feeds the wire.
// - Its public fields are blank, it renders as one fixed text whatever it names, it has no
//   encoded form, and the role it holds is internal to this module and mirrors as nothing.
// - What a demand returns reaches the demander only as values on its dynamic port, which
//   are in its key like every other input. How a leaf was resolved — which node, how many
//   demanders share it — is the applier's and is never handed to a node.
// - A demand is stored by role, not by identity: a cache entry's table keeps the leaf, so
//   a hit replayed in another graph — one with equal values and other source nodes —
//   resolves to that graph's sources.

import Foundation

/// What a leaf names: one wire of one of the demander's static input ports.
///
/// Internal, with no description and no mirror of its fields: a node holding a leaf can
/// place it in a demand and do nothing else with it.
struct GraphSpecOwnWire: Equatable, Hashable, Codable, CustomStringConvertible, CustomReflectable {
    let port: String
    let wire: String

    /// What every leaf renders as, whatever it names: text is for a person, and a person
    /// reading a demand learns from it that the wire comes from the demander's own, which
    /// is all the tree says.
    static let shown = "‹the source of a wire of the demander›"

    var description: String {
        Self.shown
    }

    var customMirror: Mirror {
        Mirror(self, children: [])
    }
}

extension ProcessInput {

    /// A spec leaf for whatever feeds this node's static input `port` on the wire `wire`:
    /// placed in a demanded tree where a wire's source belongs, or as a demand of its own,
    /// it stands for that source read at the port the wire reads it at.
    ///
    /// The leaf is a function of the two names alone. It is made without reading the graph
    /// or this input, so it carries nothing about the source — not its identity, its kind,
    /// its properties or where it is — and two graphs feeding the wire from different
    /// nodes hand the node the same leaf. The applier resolves it when it applies the
    /// demand; a port the node's type does not declare static, or a wire it does not have
    /// there, fails the demand with an error naming both.
    public func source(ofWire wire: String, onPort port: String) -> GraphSpecNode {
        GraphSpecNode(ownWire: GraphSpecOwnWire(port: port, wire: wire))
    }
}

extension NodeIdentity {

    /// The key a leaf is filed under in a table (`GraphSpecTable`), and the source identity
    /// of a wire from it in the key of a row above it. Hashed from a material of its own
    /// kind, so no node's identity can equal it: a table's rows above a leaf are filed
    /// under keys no node in the graph carries until the applier resolves them.
    static func ownWireKey(_ ownWire: GraphSpecOwnWire) -> String {
        hashed("semel-own-wire 1\nport \(framed(ownWire.port))\nwire \(framed(ownWire.wire))\n")
    }
}
