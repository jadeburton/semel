//
//  Node+Graph.swift
//  semel
//
//  The engine's side of the node protocols declared in SemelNodeKit: reading input ports,
//  deciding whether a node is ready, applying wire specs, writing outputs and
//  notifying parents. All of it touches the graph, which is why it is here and not in the
//  node-authoring API.
//

import Foundation
import SemelDatabaseModels
import SemelNodeKit

extension Node {

    func buildProcessInput() throws -> ProcessInput {
        var inputValues = [String: [String: NodeValue]]()
        for inputPort in descriptor.staticInputPorts + descriptor.dynamicInputPorts {
            inputValues[inputPort] = try thisNode.readFromInputPort(inputPort)
        }
        // What the node carried out of its last run, when its type carries any (B-172). A
        // node made before its type carried state has no row for the port: no state, which
        // a run starts from clean, never a node that cannot read its inputs.
        let previousState = descriptor.carriedStatePort.flatMap { try? thisNode.readFromOutputPort($0) }
        return .init(inputValues: inputValues, previousState: previousState)
    }

    private func allInputsAreSatisfied(input: ProcessInput) throws -> Bool {
        for inputPort in descriptor.staticInputPorts.filter({ !descriptor.optionalStaticInputPorts.contains($0) }) {

            guard let values = input.inputValues[inputPort] else {
                throw NodeError.inputPortMissing(port: inputPort)
            }

            guard !values.isEmpty else {
                // GraphSpecTableApplier.createNode() validates this at creation time (requiredPortUnwired),
                // so reaching here means a wire was removed after the node was built — a real integrity error.
                throw NodeError.requiredInputPortUnwired(port: inputPort)
            }

            if values.contains(where: { $0.value.isPending }) {
                return false
            }
        }

        // Optional ports with no wires are fine to skip, but if wires ARE connected
        // and any carry a pending value the node must wait — the optional port's data
        // is required for correct processing once it exists.
        for inputPort in descriptor.optionalStaticInputPorts {
            guard let values = input.inputValues[inputPort], !values.isEmpty else { continue }
            if values.contains(where: { $0.value.isPending }) {
                return false
            }
        }

        // Dynamic ports (e.g. source files) with pending values also block processing —
        // a file mid-upload would give the compiler an incomplete input set. A port the
        // node only holds is not waited for: nothing on it is read.
        for inputPort in descriptor.dynamicInputPorts where !descriptor.holdingInputPorts.contains(inputPort) {
            guard let values = input.inputValues[inputPort], !values.isEmpty else { continue }
            if values.contains(where: { $0.value.isPending }) {
                return false
            }
        }

        return true
    }

    /// The state this node publishes without running, or nil when it is to run.
    ///
    /// A wire on a static port carrying a removed source, or the state of a node a removal
    /// or a failure stopped, is a value the node cannot have and says nothing the report
    /// does not already name. Every node meets it the same way: `expectValue` throws, and
    /// the engine publishes the state `NoValueReason.thrownByAConsumer` names. Asked here,
    /// before `process` is entered, the answer is the same and costs no run: no tool is
    /// started against an input that is not there, no key is taken and nothing is stored
    /// (B-149).
    ///
    /// Not a failure's own document. A node below one may have a failure of its own to
    /// say — a compiler and a linker missing their settings beside the preprocessor that
    /// misses its own — and a report that names all of them at once saves a build per
    /// tool; a node that has none meets the document in `expectValue` without starting
    /// its tool, as it always has.
    ///
    /// Static ports only, and of those not the ones the node reads an absent value on
    /// (`inputPortsToleratingAbsentValue`). A dynamic port holds what the node demanded of
    /// itself, and the node has to run to let go of a demand: a compile whose source was
    /// removed from its folder is told so by the walk it makes, and demands the folder's
    /// files without it. A port with no value yet produced (`initializing`, or a node
    /// downstream of one) is not a stop either: a node reading it runs and makes of it
    /// what it can, which is what lets a configuration file nobody wrote mean nothing to
    /// add.
    func stateStoppingProcess(input: ProcessInput) -> NoValueReason? {
        let tolerated = descriptor.inputPortsToleratingAbsentValue
        for inputPort in descriptor.staticInputPorts where !tolerated.contains(inputPort) {
            for value in (input.inputValues[inputPort] ?? [:]).values {
                guard case .noValue(let reason) = value else {
                    continue
                }
                switch reason {
                case .deleted, .inputInError:
                    return reason.thrownByAConsumer.publishedState
                case .pending, .initializing, .inputNotProduced, .error:
                    continue
                }
            }
        }
        return nil
    }

    /// Runs `process` and turns any thrown error into an error result on the node's
    /// output ports — except an unrecoverable one, which stops the build.
    /// Internal rather than private so a test can drive this boundary directly.
    func processWithCatch(input: ProcessInput) -> ProcessOutput {
        do {
            Debug.log("\(type(of: self)), nodeID \(thisNode.id ?? -1)")
            return try process(input: input)
        } catch {
            // Filing a full disk as "node 47 failed" hides the real problem, and every
            // node after this one would fail the same way.
            FatalErrors.check(error)
            return buildErrorOutput(withError: error, input: input)
        }
    }

    func processWithPreCheck() throws {
        guard hasInputPorts() else {
            // Nodes without any input ports (not wires) cannot perform processing. This applies to StaticFiles.
            return
        }

        // Gather all values from input ports
        let input = try buildProcessInput()

        guard try allInputsAreSatisfied(input: input) else {
            //print("Not all inputs are satisfied.")
            return
        }

        if let state = stateStoppingProcess(input: input) {
            try writeToOutputs(output: buildOutput(reason: state))
            recordCacheKey(nil)
            return
        }

        // The material once, and the key from it: the entry this saves is keyed on exactly
        // what it stores beside it. A type that does not cache takes no key at all.
        let keyMaterial = descriptor.cachesOutputs ? try? buildCacheKeyMaterial(input: input) : nil
        let cacheKey    = keyMaterial.flatMap { try? $0.cacheKey() }
        var didWriteCachedOutput = false

        if let cachedOutput = try? loadCachedOutputs(cacheKey: cacheKey) {
            do {
                try writeToOutputs(output: cachedOutput)
                recordCacheKey(keyMaterial)
                didWriteCachedOutput = true
            } catch {
                // Cached output is stale or the graph topology changed — fall
                // through and reprocess so the node does not stay stuck.
                Debug.warn("writeToOutputs failed for cached output, reprocessing: \(error)")
            }
        }

        if !didWriteCachedOutput {
            let startTime = Date.now
            let output  = processWithCatch(input: input)
            let applied = try writeToOutputs(output: output)
            // A run that read its carried state is no build of its key (B-172).
            let storedKey = output.reproducible ? keyMaterial : nil
            recordCacheKey(storedKey)
            // Failing to save a cache entry must not fail a build — unless the failure is
            // the machine's, which no later node will survive either.
            do {
                try saveCacheForAllInputsAndOutputs(keyMaterial: storedKey,
                                                    processingDuration: Date.now.timeIntervalSince(startTime),
                                                    output: applied)
            } catch {
                FatalErrors.check(error)
            }
        }
    }

    /// Records which key the outputs just written are the build of — none, for a type that
    /// does not cache — so that eviction leaves the entry under it alone while the node
    /// stands on it (B-148). Recorded at every write of its outputs, so the record moves
    /// with them; a node scheduled and not yet run again keeps the record of what it last
    /// wrote, which spares one entry for the length of a settle. Best effort: a missed
    /// record leaves the entry evictable, which costs a rebuild and nothing else.
    func recordCacheKey(_ keyMaterial: CacheKeyMaterial?) {
        guard descriptor.cachesOutputs, let nodeID = thisNode.id else {
            return
        }
        FatalErrors.attempt {
            try database.cacheEntry.recordKey(try keyMaterial?.cacheKey(), forNodeID: nodeID)
        }
    }

    /// Phase 1 of two-phase parallel processing: reads inputs and computes the
    /// output without making any graph mutations.  Safe to call concurrently with
    /// other nodes.  Returns nil if this node is not ready to process (no input
    /// ports, inputs pending, required wires missing, etc.). The input it read comes back
    /// with the output, for the write to tell whether the node has answered what it is
    /// scheduled for.
    func tryComputeOutput() -> (output: ComputedOutput, keyMaterial: CacheKeyMaterial?, computeStart: Date,
                                input: ProcessInput)? {
        guard hasInputPorts() else {
            return nil
        }
        // A node that cannot even assemble its input is not "not ready", it is broken —
        // and silently returning nil left it scheduled forever with nothing said. Say why.
        let input: ProcessInput
        do {
            input = try buildProcessInput()
        } catch {
            Debug.warn("\(type(of: self)) nodeID \(thisNode.id ?? -1) cannot read its inputs: \(error)")
            return nil
        }
        do {
            guard try allInputsAreSatisfied(input: input) else {
                let pendingPorts = input.inputValues.filter { $0.value.values.contains { $0.isPending } }.keys.sorted()
                Debug.log("\(type(of: self)) nodeID \(thisNode.id ?? -1) not ready: pending on \(pendingPorts)")
                return nil
            }
        } catch {
            Debug.warn("\(type(of: self)) nodeID \(thisNode.id ?? -1) has an inconsistent input: \(error)")
            return nil
        }

        if let state = stateStoppingProcess(input: input) {
            return (.stopped(buildOutput(reason: state)), nil, .now, input)
        }

        // A type that does not cache takes no key: nothing would look it up or store under it.
        let keyMaterial = descriptor.cachesOutputs ? try? buildCacheKeyMaterial(input: input) : nil
        let cacheKey    = keyMaterial.flatMap { try? $0.cacheKey() }

        if let cached = try? loadCachedOutputs(cacheKey: cacheKey) {
            return (.cached(cached), keyMaterial, .now, input)
        }

        let computeStart = Date.now
        return (.processed(processWithCatch(input: input)), keyMaterial, computeStart, input)
    }
}

extension Node {
    var parentNode: Node? {
        get throws {
            if let parentNodeID = thisNode.parentNodeID {
                return try database.node.select(nodeID: parentNodeID).makeNode()
            }
            return nil
        }
    }

    func notifyParentThisChildAdded() throws {
        try parentNode?.onChildAdded(nodeID: (try thisNode.requireID()))
    }

    func notifyParentOfChildContentChange() throws {
        try parentNode?.onChildContentChanged(nodeID: (try thisNode.requireID()), name: try thisNode.requireName())
    }

    func notifyParentOfChildDeletion() throws {
        // A cascade deletes a folder before its children, so the parent may already be
        // gone by the time a child goes: nothing to notify, and not a failure. (`parentNode`
        // treats a missing parent as an error, which is right everywhere else.)
        guard let parentNodeID = thisNode.parentNodeID,
              let parent = try database.node.find(nodeID: parentNodeID) else {
            return
        }
        try parent.makeNode().onChildDeleted(nodeID: try thisNode.requireID())
    }

    func delete() throws {
        let safeToDelete = try hasNoOutputWires() && hasNoInputWires()
        assert(safeToDelete)

        _ = try database.node.delete(nodeID: (try requireID()))
        try notifyParentOfChildDeletion()
    }

    var database: DatabaseLayer {
        DatabaseLayer.shared
    }

    func hasNoOutputWires() throws -> Bool {
        try database.wire.select(comingFromNodeID: (try requireID())).isEmpty
    }

    func hasNoInputWires() throws -> Bool {
        try database.wire.select(goingToNodeID: (try requireID())).isEmpty
    }

    /// Writes a run's output: its values on the ports, and its demands wired.
    ///
    /// The demands are folded into a table — each node hashed once, children first — and
    /// applied from it exactly as a hit's stored table is, so there is one applier. The
    /// applied output is handed back for the cache entry to store, which is the table it
    /// would otherwise fold a second time.
    @discardableResult
    func writeToOutputs(output: ProcessOutput) throws -> AppliedOutput {
        var rewiring = Rewiring()
        return try writeToOutputs(output: output, rewiring: &rewiring)
    }

    /// The same write, adding to `rewiring` the wires it connected and let go of (B-133).
    func writeToOutputs(output: ProcessOutput, rewiring: inout Rewiring) throws -> AppliedOutput {
        try writeOutputValues(output.outputValues)
        return try failingOutputsOnThrow {
            let applied = try AppliedOutput(folding: output)
            try applySpecTable(applied.specTable, rewiring: &rewiring)
            return applied
        }
    }

    /// Writes an output whose demands are a table already — a cache hit's.
    func writeToOutputs(output: AppliedOutput) throws {
        var rewiring = Rewiring()
        try writeToOutputs(output: output, rewiring: &rewiring)
    }

    func writeToOutputs(output: AppliedOutput, rewiring: inout Rewiring) throws {
        try writeOutputValues(output.outputValues)
        try failingOutputsOnThrow {
            try applySpecTable(output.specTable, rewiring: &rewiring)
        }
    }

    private func writeOutputValues(_ outputValues: [String: NodeValue]) throws {
        let numberOfOutputPorts = try database.outputPort.selectAll(nodeID: (try requireID())).count

        if numberOfOutputPorts != outputValues.count {
            Debug.warn("mismatch between \(outputValues.count) output values and \(numberOfOutputPorts) output ports for node \(thisNode)")
        }

        if numberOfOutputPorts != descriptor.outputPorts.count {
            Debug.warn("descriptor declares \(descriptor.outputPorts.count) outputs but the node has \(numberOfOutputPorts) output ports: \(thisNode)")
        }

        for (outputPort, outputValue) in outputValues {
            if outputValue.isPending {
                Debug.warn("output left pending for node \(thisNode): outputPort \(outputPort)")
            }
            try thisNode.writeToOutputPort(outputPort, value: outputValue)
        }
    }

    /// A demand that cannot be applied fails the node: its error on every output port, in
    /// place of the values just written, and thrown on to the caller — a hit's caller
    /// reprocesses.
    private func failingOutputsOnThrow<Result>(_ work: () throws -> Result) throws -> Result {
        do {
            return try work()
        } catch {
            Debug.warn("applySpecs failed: \(error)")

            let failure = try ErrorDocument.thrown(error, subject: errorSubject(input: try? buildProcessInput())).published()
            for outputPort in descriptor.outputPorts {
                try thisNode.writeToOutputPort(outputPort, value: failure)
            }
            throw error
        }
    }

    /// Every port a table's demands name, in port order, through one applier: a node the
    /// demands of two ports share is found or made once.
    ///
    /// The table is resolved against this node's own wires first (#276): a demand naming
    /// the source of one of them is wired from the node that wire comes from, here, in this
    /// graph. The table handed in is the one stored — by role — so a cache hit replayed in
    /// another graph resolves to that graph's sources. Nothing about the resolution reaches
    /// the node: what it demanded comes back as values on its dynamic port, in its key.
    private func applySpecTable(_ specTable: GraphSpecTable, rewiring: inout Rewiring) throws {
        var sources: [String: NodeRecord] = [:]
        let resolvedTable = try specTable.resolvingOwnWires { port, wire in
            let source = try sourceOfOwnWire(port: port, wire: wire)
            sources[source.reference.identity] = source.node
            return source.reference
        }
        var applier = GraphSpecTableApplier(table: resolvedTable, database: database, found: sources)
        for (inputPort, references) in resolvedTable.inputWireSpecs.sorted(by: { $0.key < $1.key }) {
            try applySpecs(inputPort: inputPort, references: references, applier: &applier, rewiring: &rewiring)
        }
    }

    /// Where this node's static wire `wire` on `port` comes from: the node, and a reference
    /// to it by its identity and the port the wire reads. An error naming both when the
    /// port is not one of this node's static inputs or holds no wire by that name.
    private func sourceOfOwnWire(port: String, wire: String) throws -> (reference: GraphSpecTable.Reference, node: NodeRecord) {
        let notWired = GraphSpecApplierError.ownWireNotWired(typeName: String(describing: type(of: self)),
                                                             portName: port, wireName: wire)
        guard descriptor.staticInputPorts.contains(port) else {
            throw notWired
        }
        let wires = try database.wire.select(goingToNodeID: try requireID(), toSymbolID: port.asSymbolID())
        guard let ownWire = wires.first(where: { $0.name.resolveSymbol() == wire }) else {
            throw notWired
        }
        let source = try database.node.select(nodeID: ownWire.fromNodeID)
        guard let identity = source.identity else {
            throw NodeIdentityError.sourceWithoutIdentity(nodeID: ownWire.fromNodeID)
        }
        return (GraphSpecTable.Reference(identity: identity, outputPort: ownWire.fromSymbolID.resolveSymbol()), source)
    }

    private func applySpecs(inputPort: String,
                            references: [String: GraphSpecTable.Reference],
                            applier: inout GraphSpecTableApplier,
                            rewiring: inout Rewiring) throws {
        // 1. remove any wires that exist but are not in the new configuration (by name)
        // 2. add any wires that are in the new configuration but do not exist yet (by name)
        // 3. keep a wire that exists in both when it already comes from the node and port
        //    demanded; otherwise disconnect it and treat it like a new connection (2)

        let toSymbolID   = inputPort.asSymbolID()
        let existingWires = try database.wire.select(goingToNodeID: (try requireID()), toSymbolID: toSymbolID)

        // Build a lookup from wire name → existing Wire for steps 2 & 3.
        let existingWiresByName: [String: Wire] = Dictionary(
            uniqueKeysWithValues: existingWires.map { ($0.name.resolveSymbol(), $0) }
        )

        // Step 1 — delete wires whose name is absent from the new configuration.
        for (wireName, existingWire) in existingWiresByName.sorted(by: { $0.key < $1.key }) {
            if references[wireName] == nil {
                _ = try existingWire.deleteWire(database: database)
                rewiring.disconnected.append(wireName)
            }
        }

        // Steps 2 & 3 — iterate over the desired configuration. Sorted: the order wires are
        // created in decides the order they are read back in, and a dictionary's is seeded
        // per process (B-04).
        for (wireName, reference) in references.sorted(by: { $0.key < $1.key }) {
            var needsReconnection = true

            if let existingWire = existingWiresByName[wireName] {
                // Step 3 — the wire exists; it is right when the node it comes from is the
                // one demanded and the port is the one named. The reference carries the
                // demanded node's identity and the wire's source carries its own, so this
                // compares two stored values (B-115, B-121): nothing is hashed.
                let source = try database.node.select(nodeID: existingWire.fromNodeID)
                if source.identity == reference.identity,
                   existingWire.fromSymbolID == reference.outputPort?.asSymbolID() {
                    needsReconnection = false
                } else {
                    _ = try existingWire.deleteWire(database: database)
                    rewiring.disconnected.append(wireName)
                }
            }

            guard needsReconnection else { continue }

            // Wrap find-or-create and connectWire in a single transaction so that if
            // connectWire fails the newly-created upstream node is rolled back, preventing
            // it from being left as an orphaned zombie in the database.
            let wireNameSymbolID = wireName.asSymbolID()
            var connected = false
            try database.withTransaction {
                let fromNode = try applier.node(identity: reference.identity)
                // nil when the demand names no output port, which is invalid for wiring — a
                // demanded node is a wire's source, and a source is read at a port.
                guard let fromSymbolID = reference.outputPort?.asSymbolID() else {
                    let typeName = (try? applier.table.row(identity: reference.identity))?.typeName ?? "node"
                    Debug.warn("a demanded \(typeName) \(NodeIdentity.shown(reference.identity))… names no output port — cannot wire")
                    return
                }
                try Wire.connectWire(database: database,
                                     fromNodeID: (try fromNode.requireID()),
                                     fromSymbolID: fromSymbolID,
                                     toNodeID: (try requireID()),
                                     toSymbolID: toSymbolID,
                                     name: wireNameSymbolID)
                connected = true
            }
            if connected {
                rewiring.connected.append(wireName)
            }
        }
    }

    /// The output for a thrown error: the reason it puts on every port, decided here and
    /// nowhere else.
    ///
    /// An error that stopped this node without being its own failure — an input pending, an
    /// input in error, an input that has never been produced — is a state, and each has a
    /// case of its own so that nothing downstream reads a document to tell them apart.
    /// `NodeError.publishedState` is the table. Anything else is the node's own failure,
    /// published as the document its condition names, under what the node says it belongs
    /// to.
    func buildErrorOutput(withError error: Error, input: ProcessInput?) -> ProcessOutput {
        if let state = (error as? NodeError)?.publishedState {
            return buildOutput(reason: state)
        }

        let document = ErrorDocument.thrown(error, subject: errorSubject(input: input))
        // Interning writes the store, and a store that cannot be written stops the build
        // through the fatal handler wherever it is met; the empty hash is what a port holds
        // for an error with no document, which a report says as one it cannot read.
        return buildOutput(reason: (try? document.asReason()) ?? .error(documentHash: ""))
    }

    /// One reason on every output port, and the dynamic wires the graph already holds left
    /// as they are: `writeToOutputs` applies specs only to the ports an output names, so an
    /// output that names none keeps every wire — which is what a node that could not run
    /// wants, and needs no description of those wires to say.
    func buildOutput(reason: NoValueReason) -> ProcessOutput {
        var outputValues = [String: NodeValue]()

        for outputPort in descriptor.outputPorts {
            outputValues[outputPort] = .noValue(reason: reason)
        }
        return .init(outputValues: outputValues, inputWireSpecs: [:])
    }

    fileprivate func hasInputPorts() -> Bool {
        !descriptor.staticInputPorts.isEmpty || !descriptor.dynamicInputPorts.isEmpty
    }
}

protocol MessageType: AnyObject, Codable, PolySerializable {
}

// MARK: - NodeError

extension Node {
    func description() -> String {
        "\(String(describing: Self.self)) (\(type(of: self))), staticInputPorts: \(descriptor.staticInputPorts.count), outputPorts: \(descriptor.outputPorts.count), dynamicInputPorts: \(descriptor.dynamicInputPorts.count)"
    }
}

struct OneNodeValue {
    let dataObjectHash: DataObjectHash
    let originNodeID: ObjectID
}


// MARK: - PolySerializable helper

extension PolySerializable {
    func asDataObjectHash() throws -> DataObjectHash {
        try (try toJSON()).intern()
    }
}
