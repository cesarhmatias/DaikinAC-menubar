import SwiftUI

struct HealthPanel: View {
    @ObservedObject var store: ACStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let info = store.thingInfo {
                if !info.unassignedErrors.isEmpty {
                    PanelCard {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Errors without a known AC").fontWeight(.semibold)
                            errorRows(info.unassignedErrors)
                        }
                    }
                }
                ForEach(info.things) { thing in
                    unitCard(thing, errors: info.errors(for: thing), health: store.health[thing.id] ?? UnitHealth())
                }
                HStack {
                    Text("Diagnostics run without sharing data.")
                        .font(.system(size: 10)).foregroundStyle(Theme.mutedInk)
                    Spacer()
                    if store.loadingDevices { ProgressView().controlSize(.mini) }
                    else { Button("Reload") { Task { await store.refreshDevices() } }.controlSize(.small) }
                }
            }
        }
        .onChange(of: store.thingInfo?.errors, initial: true) { _, _ in Task { await store.translateErrors() } }
    }

    private func unitCard(_ thing: Thing, errors: [ThingError], health: UnitHealth) -> some View {
        PanelCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(thing.name).font(.system(size: 14, weight: .semibold)).lineLimit(1).help(thing.name)
                    Spacer()
                    Button("Run diagnostics") { Task { await store.runDiagnostics(for: thing.id) } }
                        .controlSize(.small).disabled(health.runningDiagnostics)
                }
                if let model = thing.model {
                    Text(model).font(.system(size: 10)).foregroundStyle(Theme.mutedInk)
                }
                if thing.isAuthorized == false { warning("Not authorized") }
                if errors.isEmpty {
                    Label("No reported errors", systemImage: "checkmark.circle").font(.system(size: 11))
                        .foregroundStyle(Theme.homeAccent)
                } else { errorRows(errors) }
                if let message = DeviceHealth.subscriptionWarning(thing.subscription) { warning(message) }
                Divider().opacity(0.3)
                detail("Cloud subscription", subscriptionText(thing.subscription))
                HStack {
                    detail("Firmware", health.version ?? "Not read yet")
                    if health.checkingFirmware { ProgressView().controlSize(.mini) }
                    else if health.version != nil {
                        Button("Check for update") { Task { await store.checkFirmware(for: thing.id) } }.controlSize(.small)
                    }
                }
                if let firmware = health.firmware {
                    detail("Update status", firmware.summary)
                    if firmware.status.uppercased() == "UPGRADE_AVAILABLE" {
                        note("Install updates in the Daikin Smart AC app.")
                    }
                } else if health.version == nil {
                    note("Run diagnostics or open this AC in Control to read its firmware.")
                }
                if let error = health.firmwareError { warning("Firmware check failed. \(error)") }
                if health.runningDiagnostics {
                    HStack { ProgressView().controlSize(.mini); note("Running diagnostics…") }
                } else if let error = health.diagnosticsError {
                    warning("Diagnostics failed. \(error)")
                } else if let report = health.diagnostics {
                    Divider().opacity(0.3)
                    Text("Diagnostics").fontWeight(.semibold)
                    if let mode = report.accessMode { detail("Access", mode) }
                    ForEach(Array(report.results.enumerated()), id: \.offset) { _, result in
                        detail(result.label, result.status.capitalized)
                    }
                    ForEach(report.statusTexts, id: \.self) { text in note(text) }
                    if let code = report.deviceErrorCode { warning("Device error \(code)") }
                }
            }
        }
        .onChange(of: health.version, initial: true) { _, version in
            if version != nil, health.firmware == nil { Task { await store.checkFirmware(for: thing.id) } }
        }
    }

    private func errorRows(_ errors: [ThingError]) -> some View {
        ForEach(errors) { item in
            let translation = store.errorTranslations[item.code].map { $0.nonEmpty ?? "Description unavailable" }
            warning("\(item.code) · \(item.description ?? translation ?? "Translating…")")
        }
    }

    private func subscriptionText(_ subscription: CloudSubscription?) -> String {
        let expiry = subscription?.expiry?.formatted(date: .abbreviated, time: .omitted) ?? subscription?.expiryDate
        return [subscription?.status?.capitalized, expiry].compactMap { $0 }.joined(separator: " · ").nonEmpty ?? "Not reported"
    }

    private func detail(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(Theme.mutedInk)
            Spacer()
            Text(value).fontWeight(.medium)
        }.font(.system(size: 11))
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 10)).foregroundStyle(Theme.mutedInk).fixedSize(horizontal: false, vertical: true)
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle").font(.system(size: 11))
            .foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
    }
}
