// SemelRust.swift
// SemelRust
//
// What this package contributes, and how a host installs it: the node types that build a
// Rust crate (B-172), the cargo they run, and the `rust.cargo` namespace they read. A
// crate is reached through a Swift package that declares it in a `semel.rust` beside its
// manifest, so `semel-swift prepare` writes this namespace's machine settings.

import SemelNodeKit

public enum SemelRust {

    /// The command, outside Semel, that writes this toolchain's machine settings.
    public static let machineFileWriter = MachineFileWriter(command: "semel-swift prepare")

    /// The cargo namespace's name, for a converter that names it in a formula.
    public static let cargoNamespace = CargoConfiguration.settingNamespace

    /// The toolchain's cargo on this machine, as `prepare` runs it to vendor crates; nil
    /// when Rust is not installed.
    public static func cargoPath() -> String? {
        CargoToolDiscovery.locate()
    }

    /// Installs this toolchain's node types, the tool they run and the namespace they read.
    /// Idempotent, so a host may call it more than once and every test calls it again.
    public static func register() throws {
        try TypeRegistry.register(types: [
            CargoLibrary.self,
            UniffiBindgen.self,
        ])

        ToolDiscovery.register(CargoToolDiscovery.finder)

        // The rustc cargo is told to run is the one beside the cargo found, a fact about the
        // machine as an SDK's path is.
        ToolNamespaceRegistry.register(.init(namespace: CargoConfiguration.settingNamespace, toolName: "cargo",
                                             machineSettingKeys: CargoConfiguration.machineSettingKeys,
                                             machineSettings: { _ in
                                                 CargoToolDiscovery.locate().map { ["rustcPath": CargoToolDiscovery.rustcPath(besideCargoAt: $0)] } ?? [:]
                                             },
                                             machineFileWriter: machineFileWriter))
    }
}
