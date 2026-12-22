import SwiftUI
import Network

// What survives a restart: the e-mail shown in Settings and the refresh token.
// The password is never stored.
// The unit used on the local network without sign-in. Saved from GET_THING_INFO after a
// sign-in, or typed by the user (the Device Key from the Daikin app's Home Assistant screen).
struct LocalDevice: Codable, Equatable {
    var name: String
    var apn: String?
    var key: String
}

struct StoredSession: Codable {
    var email: String
    var refreshToken: String
}

@MainActor final class ACStore: ObservableObject {
    // The panel shell resizes itself whenever this changes.
    @Published var preferredPanelHeight: CGFloat = 600
    @Published private(set) var tokens: CognitoTokens?
    @Published private(set) var accountEmail: String?
    @Published private(set) var signingIn = false
    @Published private(set) var loadingDevices = false
    @Published private(set) var thingInfo: ThingInfo?
    @Published private(set) var selectedThingID = Keychain.readString(.selectedThing)
    @Published var state: Port1?
    @Published private(set) var pendingDesired: Port1?
    @Published private(set) var lastRead: Date?
    @Published private(set) var reading = false
    @Published private(set) var channel: StateChannel?
    @Published private(set) var localStatus: String?
    // On by default: the local network is tried first, the cloud is the fallback.
    @Published var preferLocal = UserDefaults.standard.object(forKey: "preferLocal") as? Bool ?? true {
        didSet { UserDefaults.standard.set(preferLocal, forKey: "preferLocal"); if panelVisible { disconnectAll(); Task { await connectBest() } } }
    }
    @Published private(set) var unitType: String?
    @Published private(set) var sendingCommand: Port1?
    @Published var notice: String?
    @Published private(set) var energy: HouseholdEnergy?
    @Published private(set) var energyErrors: [String: String] = [:]
    @Published private var energySyncID: UUID?
    var syncingEnergy: Bool { energySyncID != nil }
    @Published private(set) var errorTranslations: [String: String] = [:]
    @Published private(set) var health: [String: UnitHealth] = [:]
    @Published private(set) var comfortProfiles: [ComfortProfile]?
    @Published private(set) var executionLogs: [ExecutionLog] = []
    @Published private(set) var logsNextToken: String?
    @Published private(set) var loadingSchedules = false
    // On by default (the user's choice); Settings can turn commands off.
    @Published var commandsAllowed = UserDefaults.standard.object(forKey: "commandsAllowed") as? Bool ?? true {
        didSet { UserDefaults.standard.set(commandsAllowed, forKey: "commandsAllowed") }
    }
    @Published var status = "Not signed in"
    @Published var error: String?

    private var sessionID = UUID()
    var signedIn: Bool { tokens != nil }
    var things: [Thing] { thingInfo?.things ?? [] }
    var selectedThing: Thing? { things.first { $0.id == selectedThingID } ?? things.first }
    var deviceName: String { (signedIn ? selectedThing?.name : localDevice?.name) ?? "Daikin AC" }
    @Published private(set) var localDevice: LocalDevice? = Keychain.read(.localDevice).flatMap { try? JSONDecoder().decode(LocalDevice.self, from: $0) }
    var canUseLocalOnly: Bool { !signedIn && localDevice != nil }
    var accent: Color { state?.isOn == true ? Theme.accent(for: state?.acMode) : Theme.neutralAccent }

    // Restores the saved session with a single refresh. A rejected refresh token
    // signs out; a network failure keeps the session for the next launch.
    func start() async {
        guard tokens == nil, let data = Keychain.read(.session),
              let saved = try? JSONDecoder().decode(StoredSession.self, from: data) else { return }
        accountEmail = saved.email
        status = "Restoring session…"
        do {
            let placeholder = CognitoTokens(idToken: "", accessToken: "", refreshToken: saved.refreshToken, expiresAt: .distantPast)
            tokens = try await CognitoAuth.refresh(placeholder)
            resetControl()
            status = "Signed in"
            await refreshDevices()
        } catch let failure as CognitoFailure where failure.type == "NotAuthorizedException" {
            forgetSession()
            error = "Your session expired. Sign in again. (\(failure.localizedDescription))"
        } catch {
            status = "Not signed in"
            self.error = "Could not restore the session: \(error.localizedDescription)"
        }
    }

    // Exactly one InitiateAuth request per call; the button is disabled while it runs.
    func signIn(email: String, password: String) async {
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !signingIn, !email.isEmpty, !password.isEmpty else { return }
        signingIn = true; error = nil; status = "Signing in…"
        defer { signingIn = false }
        do {
            let result = try await CognitoAuth.signIn(username: email, password: password)
            tokens = result
            resetControl()
            accountEmail = result.email ?? email
            try Keychain.save(JSONEncoder().encode(StoredSession(email: accountEmail ?? email, refreshToken: result.refreshToken)), as: .session)
            status = "Signed in"
            await refreshDevices()
        } catch {
            tokens = nil
            status = "Sign-in failed"
            self.error = error.localizedDescription
        }
    }

    func signOut() {
        forgetSession()
        select(nil)
        status = "Not signed in"
    }

    func refreshDevices() async {
        guard signedIn, !loadingDevices else { return }
        let session = sessionID
        loadingDevices = true
        defer { if session == sessionID { loadingDevices = false } }
        do {
            let info = try await DaikinAPI.thingInfo(try await validTokens())
            guard session == sessionID else { return }
            let ids = Set(info.things.map(\.id))
            if ids != Set(things.map(\.id)) {
                energySyncID = nil
                energy = nil
                energyErrors = [:]
                health = health.filter { ids.contains($0.key) }
            }
            thingInfo = info
            if selectedThingID == nil || !info.things.contains(where: { $0.id == selectedThingID }) {
                select(info.things.first)
            }
            status = info.things.isEmpty ? "No devices on this account" : "Signed in"
            if panelVisible { await connectBest() }
        } catch {
            guard session == sessionID else { return }
            self.error = "Could not load devices: \(error.localizedDescription)"
        }
    }

    // Remembers the selected unit for local control without sign-in.
    private func rememberLocalDevice(_ thing: Thing?) {
        guard let thing, let key = thing.secretKey else { return }
        let device = LocalDevice(name: thing.name, apn: thing.apn, key: key)
        guard device != localDevice, let data = try? JSONEncoder().encode(device) else { return }
        try? Keychain.save(data, as: .localDevice)
        localDevice = device
    }

    // Saves a typed Device Key and tries it on the local network; it is kept only if the unit answers.
    func useLocalDevice(key text: String, name: String) async {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard LocalChannel.key(fromDeviceKey: text) != nil else { error = "That is not a valid device key (base64 of 16, 24 or 32 bytes)."; return }
        let previous = localDevice
        localDevice = LocalDevice(name: name.isEmpty ? "Daikin AC" : name, apn: nil, key: text)
        disconnectAll()
        await connectBest()
        if channel == .local, let device = localDevice, let data = try? JSONEncoder().encode(device) {
            try? Keychain.save(data, as: .localDevice)
        } else {
            localDevice = previous
            error = "The key did not open any Daikin unit on this network. " + (localStatus ?? "")
        }
    }

    func forgetLocalDevice() {
        Keychain.delete(.localDevice)
        localDevice = nil
        if !signedIn { disconnectAll(); state = nil }
    }

    func select(_ thing: Thing?) {
        rememberLocalDevice(thing)
        let changed = thing?.id != selectedThingID
        selectedThingID = thing?.id
        if let id = thing?.id { try? Keychain.save(id, as: .selectedThing) } else { Keychain.delete(.selectedThing) }
        guard changed else { return }
        resetControl()
        if panelVisible { Task { await connectBest() } }
    }

    private func resetControl() {
        disconnectAll()
        state = nil; pendingDesired = nil; lastRead = nil; unitType = nil
        localStatus = nil; notice = nil
    }

    // MARK: Shadow state

    private var credentials: AWSCredentials?
    // Published so controls update the moment a channel opens or closes.
    @Published private var connection: ShadowConnection?
    @Published private(set) var panelVisible = false

    // The shadow connection is open only while the panel is visible. A failed attempt is
    // not retried on its own; reopening the panel tries once more.
    func setPanelVisible(_ visible: Bool) {
        guard visible != panelVisible else { return }
        panelVisible = visible
        if visible { Task { await connectBest() } } else { disconnectAll() }
    }

    // MARK: Local network

    @Published private var localEndpoint: NWEndpoint?
    private var localKey: Data?
    private var localPoll: Task<Void, Never>?
    private var connecting = false
    // Invalidate suspended discovery, polling and command results on a device switch.
    private var connectionID = UUID()
    static let localPollInterval: Duration = .seconds(10)

    // Opens the cloud shadow (when signed in) and tries the unit on the local network at the
    // same time, so the controls never wait for the slower one. A decrypted GET /acstatus proves
    // the local unit is this device; once it answers, the cloud connection is dropped.
    func connectBest() async {
        guard panelVisible, connection == nil, localEndpoint == nil, !connecting else { return }
        // Signed in: the selected device from GET_THING_INFO. Signed out: the saved local device.
        let target: (apn: String?, key: String?)
        if signedIn, let thing = selectedThing {
            let savedKey = thing.apn?.nonEmpty != nil && thing.apn == localDevice?.apn ? localDevice?.key : nil
            target = (thing.apn, thing.secretKey ?? savedKey)
        }
        else if !signedIn, let device = localDevice { target = (device.apn, device.key) }
        else { return }
        let attempt = connectionID
        connecting = true
        defer { if attempt == connectionID { connecting = false } }
        if signedIn { Task { await self.connectShadow() } }
        if preferLocal || !signedIn, let text = target.key, let key = LocalChannel.key(fromDeviceKey: text) {
            if state == nil { reading = true }
            let units = await LocalDiscovery.browse()
            guard attempt == connectionID else { return }
            var failures: [String] = []
            for unit in LocalDiscovery.candidates(units, apn: target.apn) {
                do {
                    // The unit's hostname (thing_apn + ".local", as the HA integration documents) is the fallback.
                    var resolved = await LocalDiscovery.localAPIEndpoint(for: unit.endpoint)
                    guard attempt == connectionID else { return }
                    if resolved == nil, let apn = target.apn, !apn.isEmpty, let port = NWEndpoint.Port(rawValue: LocalChannel.port) {
                        resolved = .hostPort(host: .name(apn + ".local", nil), port: port)
                    }
                    guard let endpoint = resolved else { throw DaikinError.message("Could not resolve the unit's address.") }
                    let reported = try await LocalChannel.status(at: endpoint, key: key)
                    guard attempt == connectionID else { return }
                    localEndpoint = endpoint; localKey = key
                    disconnectShadow(keepCommand: true)
                    channel = .local
                    localStatus = "Connected on the local network."
                    applyLocal(reported)
                    startLocalPolling()
                    await flushQueuedCommand()
                    return
                } catch {
                    guard attempt == connectionID else { return }
                    failures.append(error.localizedDescription)
                }
            }
            reading = false
            localStatus = units.isEmpty ? "No Daikin unit found on this network\(signedIn ? "; using the cloud." : ".")"
                : "Found \(units.count) unit\(units.count == 1 ? "" : "s") but could not read it: \(failures.joined(separator: " / "))"
            if let data = try? JSONSerialization.data(withJSONObject: ["found": units.count, "errors": failures]) {
                ResponseShapes.record("local-attempt", data: data, status: 0)
            }
        }
    }

    private func applyLocal(_ reported: Port1) {
        reading = false
        state = reported; pendingDesired = nil; lastRead = Date()
        if let id = selectedThing?.id { recordFirmware(reported.fwVer, for: id) }
        // A command sent over the cloud just before switching to local is confirmed here.
        if let command = sendingCommand, queuedCommand == nil, reported.satisfies(command) { finishCommand(notice: "Applied by the AC.") }
    }

    private func startLocalPolling() {
        localPoll?.cancel()
        localPoll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: ACStore.localPollInterval)
                guard !Task.isCancelled else { return }
                await self?.pollLocal()
            }
        }
    }

    private var localFailures = 0

    // One failed poll is tolerated (Wi-Fi blips, sleep); two in a row fall back to the cloud.
    private func pollLocal() async {
        guard let endpoint = localEndpoint, let key = localKey, sendingCommand == nil else { return }
        let attempt = connectionID
        do {
            let reported = try await LocalChannel.status(at: endpoint, key: key)
            guard attempt == connectionID else { return }
            applyLocal(reported)
            localFailures = 0
        } catch {
            guard attempt == connectionID else { return }
            localFailures += 1
            guard localFailures >= 2 else { return }
            localFailures = 0
            stopLocal()
            localStatus = "Lost the AC on the local network\(signedIn ? "; using the cloud" : ""). Reopen the panel to try again."
            self.error = "Lost the AC on the local network\(signedIn ? "; using the cloud" : ""). (\(error.localizedDescription))"
            if signedIn { await connectShadow() }
        }
    }

    private func stopLocal() {
        localPoll?.cancel(); localPoll = nil
        localEndpoint = nil; localKey = nil
        if channel == .local { channel = nil }
    }

    func disconnectAll() {
        connectionID = UUID()
        connecting = false
        localFailures = 0
        stopLocal()
        disconnectShadow()
        channel = nil
    }

    func connectShadow() async {
        guard signedIn, panelVisible, connection == nil, localEndpoint == nil, let thing = selectedThing else { return }
        let connection = ShadowConnection(thingID: thing.id)
        self.connection = connection
        reading = true
        connection.onDocument = { [weak self, weak connection] document in
            // Ignore a late cloud document once the local channel has taken over.
            guard let self, let connection, self.connection === connection else { return }
            self.reading = false
            self.channel = .cloud
            self.state = document.reported
            self.recordFirmware(document.reported?.fwVer, for: thing.id)
            self.pendingDesired = document.desired
            self.unitType = document.unitType ?? self.unitType
            self.lastRead = Date()
            if let command = self.sendingCommand, document.desired == nil, document.reported?.satisfies(command) == true {
                self.finishCommand(notice: "Applied by the AC.")
            }
            if document.reported == nil { self.error = "The shadow has no reported port1 state yet." }
        }
        connection.onClose = { [weak self, weak connection] error in
            guard let self, let connection, self.connection === connection else { return }
            self.connection = nil
            self.reading = false
            if let error { self.error = "Shadow connection: \(error.localizedDescription)" }
        }
        do {
            let credentials = try await validCredentials()
            guard self.connection === connection else { return }
            guard let sub = tokens?.sub else { throw DaikinError.message("The ID token has no sub claim.") }
            // A client ID of our own: reusing the phone app's (the bare sub) would disconnect it.
            try await connection.open(clientID: sub + "-mac", credentials: credentials)
            if self.connection === connection { await flushQueuedCommand() }
        } catch {
            connection.close(error)
        }
    }

    func disconnectShadow(keepCommand: Bool = false) {
        let current = connection
        connection = nil
        if !keepCommand { reading = false }
        if sendingCommand != nil, !keepCommand { finishCommand(notice: nil) }
        current?.close()
    }

    // MARK: Energy

    // Show every cached meter first. Sync only units that are due, independently of Control.
    func loadEnergy() async {
        guard signedIn, !things.isEmpty, !syncingEnergy else { return }
        let sync = UUID()
        energySyncID = sync
        defer { if energySyncID == sync { energySyncID = nil } }

        let ids = things.map(\.id)
        await syncMeters(ids, sync: sync)

        // Only look up missing versions after a successful, empty meter sync.
        for id in ids {
            guard energySyncID == sync else { return }
            let unit = health[id]
            if energy?.metersWithoutReadings.contains(id) == true, energyErrors[id] == nil,
               unit?.version == nil, unit?.diagnostics == nil, unit?.diagnosticsError == nil {
                await runDiagnostics(for: id)
            }
        }
    }

    private func syncMeters(_ ids: [String], sync: UUID) async {
        var caches = await Energy.loadCaches(for: ids)
        guard energySyncID == sync else { return }
        energy = HouseholdEnergy(caches: caches)
        let due = ids.filter { caches[$0]?.needsSync() == true }
        guard !due.isEmpty else { return }

        let tokens: CognitoTokens
        do {
            tokens = try await validTokens()
        } catch {
            guard energySyncID == sync else { return }
            for id in due { energyErrors[id] = error.localizedDescription }
            return
        }
        for id in due {
            guard energySyncID == sync, var cache = caches[id] else { return }
            do {
                let rows = try await Energy.fetch(tokens, thingID: id, lastRecordDate: cache.latestRecordDate)
                guard energySyncID == sync else { return }
                cache.merge(rows, at: Date())
                caches[id] = cache
                try Energy.saveCache(cache, thingID: id)
                energyErrors[id] = nil
            } catch {
                guard energySyncID == sync else { return }
                energyErrors[id] = error.localizedDescription
            }
        }
        energy = HouseholdEnergy(caches: caches)
    }

    // MARK: Health

    // Translates each reported code once per session (pt-BR, as the official app does).
    func translateErrors() async {
        guard signedIn, let info = thingInfo else { return }
        let session = sessionID
        for item in info.errors where errorTranslations[item.code] == nil && item.description == nil {
            errorTranslations[item.code] = ""
            do {
                let text = try await DeviceHealth.translateError(code: item.manufacturerCode ?? item.code, tokens: try await validTokens())
                guard session == sessionID else { return }
                errorTranslations[item.code] = text ?? ""
            } catch {
                guard session == sessionID else { return }
                self.error = "Could not translate error \(item.code): \(error.localizedDescription)"
            }
        }
    }

    private func recordFirmware(_ version: String?, for id: String) {
        guard let version, !version.isEmpty, health[id]?.version != version else { return }
        health[id, default: UnitHealth()].recordVersion(version)
    }

    func checkFirmware(for id: String) async {
        guard signedIn, let version = health[id]?.version, health[id]?.checkingFirmware != true else { return }
        let session = sessionID
        health[id]?.checkingFirmware = true
        health[id]?.firmwareError = nil
        defer { if session == sessionID, health[id]?.version == version { health[id]?.checkingFirmware = false } }
        do {
            let latest = try await DeviceHealth.latestFirmware(tokens: try await validTokens(), thingID: id, firmwareVersion: version)
            guard session == sessionID, health[id]?.version == version else { return }
            health[id]?.firmware = latest
            if latest == nil { health[id]?.firmwareError = "No firmware status returned." }
        } catch {
            guard session == sessionID, health[id]?.version == version else { return }
            health[id]?.firmwareError = error.localizedDescription
        }
    }

    func runDiagnostics(for id: String) async {
        guard signedIn, things.contains(where: { $0.id == id }), health[id]?.runningDiagnostics != true else { return }
        let session = sessionID
        health[id, default: UnitHealth()].runningDiagnostics = true
        health[id]?.diagnosticsError = nil
        defer { if session == sessionID { health[id]?.runningDiagnostics = false } }
        do {
            let credentials = try await validCredentials()
            guard let cognitoID = credentials.identityID else { throw DaikinError.message("The Identity Pool returned no IdentityId.") }
            let tokens = try await validTokens()
            guard session == sessionID, health[id] != nil else { return }
            let report = try await DeviceHealth.runDiagnostics(tokens: tokens, cognitoID: cognitoID, thingID: id,
                                                               localReachable: selectedThing?.id == id && channel == .local)
            guard session == sessionID, health[id] != nil else { return }
            health[id]?.diagnostics = report
            recordFirmware(report.firmwareVersion, for: id)
        } catch {
            guard session == sessionID else { return }
            health[id]?.diagnosticsError = error.localizedDescription
        }
    }

    // MARK: Schedules (read-only)

    var schedules: [ComfortRule] { comfortProfiles?.filter { $0.thingID == selectedThing?.id }.flatMap(\.rules) ?? [] }
    // The logs cover the whole account; keep the ones whose rule belongs to this device.
    var deviceLogs: [ExecutionLog] {
        guard let id = selectedThing?.id, let comfortProfiles else { return [] }
        return Schedules.logs(executionLogs, for: id, profiles: comfortProfiles)
    }

    // Loaded once when the tab opens; Reload asks again.
    func loadSchedules(force: Bool = false) async {
        guard signedIn, !loadingSchedules, force || comfortProfiles == nil else { return }
        let session = sessionID
        loadingSchedules = true
        defer { if session == sessionID { loadingSchedules = false } }
        do {
            let tokens = try await validTokens()
            let profiles = try await Schedules.profiles(tokens: tokens)
            guard session == sessionID else { return }
            comfortProfiles = profiles
            let page = try await Schedules.executionLogs(tokens: tokens, nextToken: nil)
            guard session == sessionID else { return }
            executionLogs = page.logs; logsNextToken = page.nextToken
        } catch {
            guard session == sessionID else { return }
            self.error = "Could not load schedules: \(error.localizedDescription)"
        }
    }

    func loadMoreLogs() async {
        guard signedIn, !loadingSchedules, let token = logsNextToken else { return }
        let session = sessionID
        loadingSchedules = true
        defer { if session == sessionID { loadingSchedules = false } }
        do {
            let page = try await Schedules.executionLogs(tokens: try await validTokens(), nextToken: token)
            guard session == sessionID else { return }
            executionLogs += page.logs; logsNextToken = page.nextToken
        } catch {
            guard session == sessionID else { return }
            self.error = "Could not load more history: \(error.localizedDescription)"
        }
    }

    // MARK: Commands

    private var commandTimeout: Task<Void, Never>?
    // The current state need not be known (the user's choice): a command sent before the first
    // read overrides whatever the unit is doing. If no channel is open yet, it waits for one.
    var canSendCommands: Bool { commandsAllowed && sendingCommand == nil && (signedIn ? selectedThing != nil : localDevice != nil) }
    private var queuedCommand: Port1?

    private func flushQueuedCommand() async {
        guard let change = queuedCommand else { return }
        queuedCommand = nil
        commandTimeout?.cancel(); commandTimeout = nil
        sendingCommand = nil
        await send(change)
    }
    var availableModes: [ACMode] { unitType?.uppercased() == "COOL_ONLY" ? ACMode.allCases.filter { $0 != .heat } : ACMode.allCases }

    // Sends one change. The command counts as applied once the
    // shadow's `desired` is cleared and `reported` shows the new values (10 s, like the app).
    func send(_ change: Port1) async {
        guard canSendCommands else { return }
        let attempt = connectionID
        sendingCommand = change; notice = nil; error = nil
        // On the local network the reply is the unit's new state.
        if let endpoint = localEndpoint, let key = localKey {
            do {
                let reported = try await LocalChannel.command(change, at: endpoint, key: key)
                guard attempt == connectionID else { return }
                applyLocal(reported)
                finishCommand(notice: reported.satisfies(change) ? "Applied by the AC (local network)." : nil)
                if !reported.satisfies(change) { error = "The AC answered but did not apply the change." }
            } catch {
                guard attempt == connectionID else { return }
                finishCommand(notice: nil)
                self.error = "Could not send the command on the local network: \(error.localizedDescription)"
            }
            return
        }
        guard let connection, connection.ready else {
            // No channel yet: keep the command until the local or cloud connection opens.
            queuedCommand = change
            commandTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled, let self, self.queuedCommand != nil else { return }
                self.finishCommand(notice: nil)
                self.error = "Could not reach the AC to send the command."
            }
            return
        }
        do {
            try await connection.publishDesired(change)
            guard attempt == connectionID, sendingCommand != nil else { return }
        } catch {
            guard attempt == connectionID else { return }
            finishCommand(notice: nil)
            self.error = "Could not send the command: \(error.localizedDescription)"
            return
        }
        commandTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, let self, self.sendingCommand != nil else { return }
            self.finishCommand(notice: nil)
            self.error = "The AC did not confirm the command within 10 s. It may still apply it."
        }
    }

    private func finishCommand(notice: String?) {
        commandTimeout?.cancel(); commandTimeout = nil
        sendingCommand = nil; queuedCommand = nil
        self.notice = notice
    }

    func readState() async {
        if localEndpoint != nil { await pollLocal() }
        else if let connection { try? await connection.requestDocument() } else { await connectBest() }
    }

    private func validCredentials() async throws -> AWSCredentials {
        if let credentials, !credentials.needsRefresh() { return credentials }
        let session = sessionID
        let fresh = try await IdentityPool.credentials(idToken: try await validTokens().idToken)
        guard session == sessionID else { throw CancellationError() }
        credentials = fresh
        return fresh
    }

    func stop() { disconnectAll() }

    private func validTokens() async throws -> CognitoTokens {
        guard let current = tokens else { throw DaikinError.message("Not signed in.") }
        guard current.needsRefresh() else { return current }
        let session = sessionID
        let refreshed = try await CognitoAuth.refresh(current)
        guard session == sessionID else { throw CancellationError() }
        tokens = refreshed
        return refreshed
    }

    private func forgetSession() {
        sessionID = UUID()
        resetControl()
        tokens = nil; accountEmail = nil; thingInfo = nil; credentials = nil; loadingDevices = false
        energy = nil; energyErrors = [:]; energySyncID = nil
        health = [:]; errorTranslations = [:]
        comfortProfiles = nil; executionLogs = []; logsNextToken = nil; loadingSchedules = false
        Keychain.delete(.session)
    }
}

enum StateChannel: String {
    case local = "the local network", cloud = "the cloud"
}
