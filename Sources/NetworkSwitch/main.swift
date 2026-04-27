import AppKit
import Foundation
import Darwin

struct ManualConfig: Codable, Equatable {
    let ip: String
    let subnet: String
    let router: String
}

struct ServiceStatus: Equatable {
    enum Mode: String {
        case dhcp = "DHCP"
        case manual = "Manual"
        case unknown = "Unknown"
    }

    let mode: Mode
    let ip: String?
    let subnet: String?
    let router: String?
}

struct NetworkAdapter: Hashable {
    enum Kind: Int {
        case wifi = 0
        case ethernet = 1

        var title: String {
            switch self {
            case .wifi:
                return "Wi-Fi"
            case .ethernet:
                return "Ethernet"
            }
        }
    }

    let serviceName: String
    let hardwarePort: String
    let device: String
    let kind: Kind

    var menuTitle: String {
        "\(kind.title): \(serviceName) (\(device))"
    }
}

enum ShellCommandError: LocalizedError {
    case failed(command: String, code: Int32, output: String)

    var errorDescription: String? {
        switch self {
        case let .failed(command, code, output):
            let trimmedOutput = output.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedOutput.isEmpty {
                return "Command failed (\(code)): \(command)"
            }
            return "Command failed (\(code)): \(trimmedOutput)"
        }
    }
}

enum NetworkPrivilegeError: LocalizedError {
    case passwordlessSudoNotConfigured

    var errorDescription: String? {
        switch self {
        case .passwordlessSudoNotConfigured:
            return "Passwordless mode is not configured. Run one-time setup."
        }
    }
}

enum ShellCommandRunner {
    static func run(_ executable: String, arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        try process.run()
        process.waitUntilExit()

        let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(decoding: outputData, as: UTF8.self)
        let errorOutput = String(decoding: errorData, as: UTF8.self)
        let mergedOutput = [output, errorOutput]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")

        guard process.terminationStatus == 0 else {
            let fullCommand = ([executable] + arguments).joined(separator: " ")
            throw ShellCommandError.failed(command: fullCommand, code: process.terminationStatus, output: mergedOutput)
        }

        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func runWithAdminPrivileges(_ shellCommand: String) throws -> String {
        let escaped = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let appleScript = "do shell script \"\(escaped)\" with administrator privileges"
        return try run("/usr/bin/osascript", arguments: ["-e", appleScript])
    }

    static func shellQuote(_ value: String) -> String {
        guard !value.isEmpty else { return "''" }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

final class SettingsStore {
    static let shared = SettingsStore()

    private let defaults = UserDefaults.standard
    private let selectedServiceKey = "selectedServiceName"
    private let manualHistoryMapKey = "manualHistoryByService"
    private let legacyManualMapKey = "lastManualConfigByService"
    private let maxManualHistoryCount = 6

    func selectedServiceName() -> String? {
        defaults.string(forKey: selectedServiceKey)
    }

    func setSelectedServiceName(_ name: String) {
        defaults.set(name, forKey: selectedServiceKey)
    }

    func manualHistory(for serviceName: String) -> [ManualConfig] {
        sanitizeHistory(loadManualHistoryMap()[serviceName] ?? [])
    }

    func latestManualConfig(for serviceName: String) -> ManualConfig? {
        manualHistory(for: serviceName).first
    }

    func addManualConfig(_ config: ManualConfig, for serviceName: String) {
        var map = loadManualHistoryMap()
        var list = map[serviceName] ?? []
        let normalizedNewIP = normalizeIP(config.ip)
        list.removeAll { normalizeIP($0.ip) == normalizedNewIP }
        list.insert(config, at: 0)
        map[serviceName] = sanitizeHistory(list)
        saveManualHistoryMap(map)
    }

    private func loadManualHistoryMap() -> [String: [ManualConfig]] {
        if let data = defaults.data(forKey: manualHistoryMapKey),
           let map = try? JSONDecoder().decode([String: [ManualConfig]].self, from: data)
        {
            return map
        }

        if let legacyData = defaults.data(forKey: legacyManualMapKey),
           let legacyMap = try? JSONDecoder().decode([String: ManualConfig].self, from: legacyData)
        {
            let migrated = legacyMap.mapValues { [$0] }
            saveManualHistoryMap(migrated)
            return migrated
        }

        return [:]
    }

    private func saveManualHistoryMap(_ map: [String: [ManualConfig]]) {
        if let data = try? JSONEncoder().encode(map) {
            defaults.set(data, forKey: manualHistoryMapKey)
        }
    }

    private func normalizeIP(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func sanitizeHistory(_ list: [ManualConfig]) -> [ManualConfig] {
        var seen: Set<String> = []
        var result: [ManualConfig] = []

        for entry in list {
            let ip = normalizeIP(entry.ip)
            guard !ip.isEmpty else { continue }
            guard !seen.contains(ip) else { continue }
            seen.insert(ip)
            result.append(entry)
            if result.count == maxManualHistoryCount {
                break
            }
        }

        return result
    }
}

final class NetworkManager {
    func fetchAdapters() throws -> [NetworkAdapter] {
        let output = try ShellCommandRunner.run("/usr/sbin/networksetup", arguments: ["-listnetworkserviceorder"])
        let lines = output.components(separatedBy: .newlines)

        var result: [NetworkAdapter] = []
        var index = 0

        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("("), let closeParenIndex = line.firstIndex(of: ")") else {
                index += 1
                continue
            }

            var serviceName = String(line[line.index(after: closeParenIndex)...]).trimmingCharacters(in: .whitespaces)
            let isDisabled = serviceName.hasPrefix("*")
            if isDisabled {
                serviceName = String(serviceName.dropFirst()).trimmingCharacters(in: .whitespaces)
            }

            let nextLine = index + 1 < lines.count ? lines[index + 1].trimmingCharacters(in: .whitespaces) : ""
            if !isDisabled,
               let parsed = parseHardwareLine(nextLine),
               let kind = kindFor(hardwarePort: parsed.hardwarePort, serviceName: serviceName, device: parsed.device),
               isAdapterActive(serviceName: serviceName, device: parsed.device)
            {
                result.append(
                    NetworkAdapter(
                        serviceName: serviceName,
                        hardwarePort: parsed.hardwarePort,
                        device: parsed.device,
                        kind: kind
                    )
                )
            }

            index += 1
        }

        return result.sorted { lhs, rhs in
            if lhs.kind != rhs.kind {
                return lhs.kind.rawValue < rhs.kind.rawValue
            }
            return lhs.serviceName.localizedCaseInsensitiveCompare(rhs.serviceName) == .orderedAscending
        }
    }

    func fetchStatus(serviceName: String) throws -> ServiceStatus {
        let output = try ShellCommandRunner.run("/usr/sbin/networksetup", arguments: ["-getinfo", serviceName])
        return parseStatus(output)
    }

    func currentIP(for adapter: NetworkAdapter) -> String? {
        if let ip = try? ShellCommandRunner.run("/usr/sbin/ipconfig", arguments: ["getifaddr", adapter.device]), !ip.isEmpty {
            return ip
        }
        if let status = try? fetchStatus(serviceName: adapter.serviceName), let ip = status.ip {
            return ip
        }
        return nil
    }

    func setDHCP(serviceName: String) throws {
        try runNetworkSetupWithAdmin(arguments: ["-setdhcp", serviceName])
    }

    func setManual(serviceName: String, config: ManualConfig) throws {
        try runNetworkSetupWithAdmin(arguments: ["-setmanual", serviceName, config.ip, config.subnet, config.router])
    }

    private func runNetworkSetupWithAdmin(arguments: [String]) throws {
        do {
            _ = try ShellCommandRunner.run("/usr/bin/sudo", arguments: ["-n", "/usr/sbin/networksetup"] + arguments)
        } catch let ShellCommandError.failed(command: _, code: _, output: output) {
            let lower = output.lowercased()
            if lower.contains("a password is required")
                || lower.contains("a terminal is required")
                || lower.contains("is not allowed to execute")
                || lower.contains("sudoers")
            {
                throw NetworkPrivilegeError.passwordlessSudoNotConfigured
            }
            throw ShellCommandError.failed(command: "/usr/bin/sudo -n /usr/sbin/networksetup ...", code: 1, output: output)
        }
    }

    func setupPasswordlessSudo() throws {
        let username = NSUserName()
        let safeUsername = username.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
        let sudoersFile = "/etc/sudoers.d/networkswitch-\(safeUsername)"
        let rule = "\(username) ALL=(root) NOPASSWD: /usr/sbin/networksetup"

        let command = [
            "/bin/mkdir -p /etc/sudoers.d",
            "/usr/bin/printf '%s\\n' \(ShellCommandRunner.shellQuote(rule)) > \(ShellCommandRunner.shellQuote(sudoersFile))",
            "/bin/chmod 440 \(ShellCommandRunner.shellQuote(sudoersFile))",
            "/usr/sbin/visudo -cf \(ShellCommandRunner.shellQuote(sudoersFile))"
        ].joined(separator: " && ")

        _ = try ShellCommandRunner.runWithAdminPrivileges(command)
    }

    private func parseHardwareLine(_ line: String) -> (hardwarePort: String, device: String)? {
        let prefix = "(Hardware Port: "
        let suffix = ")"
        guard line.hasPrefix(prefix), line.hasSuffix(suffix) else {
            return nil
        }

        let bodyStart = line.index(line.startIndex, offsetBy: prefix.count)
        let bodyEnd = line.index(before: line.endIndex)
        let body = String(line[bodyStart..<bodyEnd])

        guard let separatorRange = body.range(of: ", Device: ") else {
            return nil
        }

        let hardwarePort = String(body[..<separatorRange.lowerBound]).trimmingCharacters(in: .whitespaces)
        let device = String(body[separatorRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !hardwarePort.isEmpty, !device.isEmpty else {
            return nil
        }
        return (hardwarePort, device)
    }

    private func kindFor(hardwarePort: String, serviceName: String, device: String) -> NetworkAdapter.Kind? {
        let lower = "\(hardwarePort) \(serviceName)".lowercased()
        let wifiKeywords = ["wi-fi", "wifi", "wlan", "airport"]
        if wifiKeywords.contains(where: { lower.contains($0) }) {
            return .wifi
        }

        let ethernetKeywords = ["ethernet", "lan", "thunderbolt", "usb", "gigabit", "10gbe", "2.5g", "5gbase"]
        if ethernetKeywords.contains(where: { lower.contains($0) }) {
            return .ethernet
        }

        // Some external adapters are exposed as `enX` but with custom port names.
        if device.lowercased().hasPrefix("en") {
            return .ethernet
        }

        return nil
    }

    private func isAdapterActive(serviceName: String, device: String) -> Bool {
        guard isServiceEnabled(serviceName) else {
            return false
        }

        if let ifconfigOutput = try? ShellCommandRunner.run("/sbin/ifconfig", arguments: [device]) {
            let lower = ifconfigOutput.lowercased()
            if lower.contains("status: active") {
                return true
            }
            if lower.contains("status: inactive") {
                return false
            }
        }

        if let ip = try? ShellCommandRunner.run("/usr/sbin/ipconfig", arguments: ["getifaddr", device]), !ip.isEmpty {
            return true
        }

        return false
    }

    private func isServiceEnabled(_ serviceName: String) -> Bool {
        guard let output = try? ShellCommandRunner.run("/usr/sbin/networksetup", arguments: ["-getnetworkserviceenabled", serviceName]) else {
            return false
        }
        return output.lowercased().contains("enabled")
    }

    private func parseStatus(_ output: String) -> ServiceStatus {
        let lines = output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let header = lines.first?.lowercased() ?? ""
        let mode: ServiceStatus.Mode
        if header.contains("dhcp configuration") {
            mode = .dhcp
        } else if header.contains("manual configuration") {
            mode = .manual
        } else {
            mode = .unknown
        }

        var map: [String: String] = [:]
        for line in lines where line.contains(":") {
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let key = String(parts[0]).trimmingCharacters(in: .whitespaces)
            let value = String(parts[1]).trimmingCharacters(in: .whitespaces)
            map[key] = value
        }

        func normalize(_ value: String?) -> String? {
            guard let value else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()
            guard !trimmed.isEmpty, lower != "none", lower != "null", lower != "(null)" else {
                return nil
            }
            return trimmed
        }

        return ServiceStatus(
            mode: mode,
            ip: normalize(map["IP address"]),
            subnet: normalize(map["Subnet mask"]),
            router: normalize(map["Router"])
        )
    }
}

enum SingleInstanceLock {
    private static var lockFileDescriptor: Int32 = -1
    private static let lockPath = "/tmp/com.networkswitch.single-instance.lock"

    static func acquire() -> Bool {
        let fd = open(lockPath, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return true }

        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            lockFileDescriptor = fd
            return true
        }

        close(fd)
        return false
    }
}

private struct AppSnapshot: Equatable {
    let adapters: [NetworkAdapter]
    let selectedServiceName: String?
    let currentStatus: ServiceStatus?
    let currentIP: String
    let lastError: String?
}

final class AdapterMenuRowView: NSView {
    private let serviceName: String
    private let onSelect: (String) -> Void
    private let radioButton: NSButton

    init(adapter: NetworkAdapter, isSelected: Bool, onSelect: @escaping (String) -> Void) {
        self.serviceName = adapter.serviceName
        self.onSelect = onSelect
        self.radioButton = NSButton(radioButtonWithTitle: adapter.menuTitle, target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: 24))

        radioButton.translatesAutoresizingMaskIntoConstraints = false
        radioButton.state = isSelected ? .on : .off
        radioButton.font = .systemFont(ofSize: 13)
        radioButton.lineBreakMode = .byTruncatingTail
        radioButton.target = self
        radioButton.action = #selector(didTapRadio)
        addSubview(radioButton)

        NSLayoutConstraint.activate([
            radioButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            radioButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            radioButton.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            radioButton.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2)
        ])
    }

    @objc
    private func didTapRadio() {
        onSelect(serviceName)
    }

    required init?(coder: NSCoder) {
        return nil
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let networkManager = NetworkManager()
    private let settings = SettingsStore.shared

    private let menu = NSMenu()
    private var statusItem: NSStatusItem?
    private let refreshQueue = DispatchQueue(label: "com.networkswitch.refresh", qos: .utility)

    private var adapters: [NetworkAdapter] = []
    private var selectedServiceName: String?
    private var currentStatus: ServiceStatus?
    private var currentIP: String = "Not connected"
    private var lastError: String?
    private var refreshTimer: Timer?
    private var isRefreshing = false
    private var pendingRefreshRequested = false
    private var pendingRefreshForceRebuild = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        guard SingleInstanceLock.acquire() else {
            NSApp.terminate(nil)
            return
        }

        setupStatusItem()
        rebuildMenu()
        requestRefresh(forceRebuild: true)
        startAutoRefresh()
    }

    func applicationWillTerminate(_ notification: Notification) {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    func menuWillOpen(_ menu: NSMenu) {
        rebuildMenu()
        requestRefresh(forceRebuild: true)
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let statusItem else { return }

        if let button = statusItem.button {
            button.image = makeNetworkStatusIcon()
            button.toolTip = "Network Switch"
        }

        menu.delegate = self
        statusItem.menu = menu
    }

    private func startAutoRefresh() {
        refreshTimer?.invalidate()
        let timer = Timer(timeInterval: 6.0, repeats: true) { [weak self] _ in
            self?.periodicRefresh()
        }
        refreshTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func periodicRefresh() {
        requestRefresh(forceRebuild: false)
    }

    private func requestRefresh(forceRebuild: Bool) {
        if isRefreshing {
            pendingRefreshRequested = true
            pendingRefreshForceRebuild = pendingRefreshForceRebuild || forceRebuild
            return
        }
        performRefresh(forceRebuild: forceRebuild)
    }

    private func performRefresh(forceRebuild: Bool) {
        isRefreshing = true
        let oldSnapshot = currentSnapshot()
        let preferredSelection = selectedServiceName ?? settings.selectedServiceName()

        refreshQueue.async { [weak self] in
            guard let self else { return }
            let newSnapshot = self.buildSnapshot(preferredSelectedServiceName: preferredSelection)

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isRefreshing = false
                self.applySnapshot(newSnapshot)

                if forceRebuild || oldSnapshot != newSnapshot {
                    self.rebuildMenu()
                }

                if self.pendingRefreshRequested {
                    let pendingForce = self.pendingRefreshForceRebuild
                    self.pendingRefreshRequested = false
                    self.pendingRefreshForceRebuild = false
                    self.performRefresh(forceRebuild: pendingForce)
                }
            }
        }
    }

    private func currentSnapshot() -> AppSnapshot {
        AppSnapshot(
            adapters: adapters,
            selectedServiceName: selectedServiceName,
            currentStatus: currentStatus,
            currentIP: currentIP,
            lastError: lastError
        )
    }

    private func buildSnapshot(preferredSelectedServiceName: String?) -> AppSnapshot {
        do {
            let loadedAdapters = try networkManager.fetchAdapters()
            let resolvedSelection: String?
            if let preferredSelectedServiceName,
               loadedAdapters.contains(where: { $0.serviceName == preferredSelectedServiceName })
            {
                resolvedSelection = preferredSelectedServiceName
            } else {
                resolvedSelection = loadedAdapters.first?.serviceName
            }

            if let resolvedSelection,
               let adapter = loadedAdapters.first(where: { $0.serviceName == resolvedSelection })
            {
                let status = try? networkManager.fetchStatus(serviceName: adapter.serviceName)
                let ip = networkManager.currentIP(for: adapter) ?? "Not connected"
                return AppSnapshot(
                    adapters: loadedAdapters,
                    selectedServiceName: resolvedSelection,
                    currentStatus: status,
                    currentIP: ip,
                    lastError: nil
                )
            }

            return AppSnapshot(
                adapters: loadedAdapters,
                selectedServiceName: resolvedSelection,
                currentStatus: nil,
                currentIP: "Not connected",
                lastError: nil
            )
        } catch {
            return AppSnapshot(
                adapters: [],
                selectedServiceName: nil,
                currentStatus: nil,
                currentIP: "Not connected",
                lastError: error.localizedDescription
            )
        }
    }

    private func applySnapshot(_ snapshot: AppSnapshot) {
        adapters = snapshot.adapters
        currentStatus = snapshot.currentStatus
        currentIP = snapshot.currentIP
        lastError = snapshot.lastError

        if selectedServiceName != snapshot.selectedServiceName {
            selectedServiceName = snapshot.selectedServiceName
            if let selectedServiceName {
                settings.setSelectedServiceName(selectedServiceName)
            }
        }
    }

    private var selectedAdapter: NetworkAdapter? {
        guard let selectedServiceName else { return nil }
        return adapters.first(where: { $0.serviceName == selectedServiceName })
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        if let lastError {
            let errorItem = NSMenuItem(title: "Error: \(lastError)", action: nil, keyEquivalent: "")
            errorItem.isEnabled = false
            menu.addItem(errorItem)
            menu.addItem(.separator())
        }

        let adapterTitle: String
        if let selectedAdapter {
            adapterTitle = "Adapter: \(selectedAdapter.kind.title) - \(selectedAdapter.serviceName)"
        } else {
            adapterTitle = "Adapter: not selected"
        }
        let adapterInfoItem = NSMenuItem(title: adapterTitle, action: nil, keyEquivalent: "")
        adapterInfoItem.isEnabled = false
        menu.addItem(adapterInfoItem)

        let ipItem = NSMenuItem(title: "IP: \(currentIP)", action: nil, keyEquivalent: "")
        ipItem.isEnabled = false
        menu.addItem(ipItem)

        let modeTitle = "Mode: \(currentStatus?.mode.rawValue ?? ServiceStatus.Mode.unknown.rawValue)"
        let modeItem = NSMenuItem(title: modeTitle, action: nil, keyEquivalent: "")
        modeItem.isEnabled = false
        menu.addItem(modeItem)
        menu.addItem(.separator())

        let adaptersItem = NSMenuItem(title: "Adapter", action: nil, keyEquivalent: "")
        let adaptersMenu = NSMenu(title: "Adapter")
        if adapters.isEmpty {
            let emptyItem = NSMenuItem(title: "No active Wi-Fi/Ethernet adapters found", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            adaptersMenu.addItem(emptyItem)
        } else {
            for adapter in adapters {
                let item = NSMenuItem()
                item.view = AdapterMenuRowView(
                    adapter: adapter,
                    isSelected: adapter.serviceName == selectedServiceName,
                    onSelect: { [weak self] serviceName in
                        self?.selectAdapter(serviceName: serviceName)
                    }
                )
                adaptersMenu.addItem(item)
            }
        }
        menu.setSubmenu(adaptersMenu, for: adaptersItem)
        menu.addItem(adaptersItem)
        menu.addItem(.separator())

        let dhcpItem = NSMenuItem(title: "DHCP", action: #selector(switchToDHCP), keyEquivalent: "")
        dhcpItem.target = self
        dhcpItem.isEnabled = selectedAdapter != nil
        dhcpItem.state = currentStatus?.mode == .dhcp ? .on : .off
        menu.addItem(dhcpItem)

        if let selectedAdapter {
            let history = settings.manualHistory(for: selectedAdapter.serviceName)
                .compactMap(sanitizeManualConfig)
            if history.isEmpty {
                let noLastManualItem = NSMenuItem(title: "Last Manual: not saved", action: nil, keyEquivalent: "")
                noLastManualItem.isEnabled = false
                menu.addItem(noLastManualItem)
            } else {
                let historyItem = NSMenuItem(title: "Last Manual", action: nil, keyEquivalent: "")
                let historyMenu = NSMenu(title: "Last Manual")

                for config in history.prefix(6) {
                    let title = config.ip
                    let item = NSMenuItem(title: title, action: #selector(applyManualFromHistory(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = config
                    item.state = isCurrentManualConfig(config) ? .on : .off
                    historyMenu.addItem(item)
                }

                menu.setSubmenu(historyMenu, for: historyItem)
                menu.addItem(historyItem)
            }
        } else {
            let noLastManualItem = NSMenuItem(title: "Last Manual: not saved", action: nil, keyEquivalent: "")
            noLastManualItem.isEnabled = false
            menu.addItem(noLastManualItem)
        }

        let manualItem = NSMenuItem(title: "Manual...", action: #selector(openManualDialog), keyEquivalent: "")
        manualItem.target = self
        manualItem.isEnabled = selectedAdapter != nil
        menu.addItem(manualItem)
        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit", action: #selector(quitApplication), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func selectAdapter(serviceName: String) {
        guard selectedServiceName != serviceName else { return }
        selectedServiceName = serviceName
        settings.setSelectedServiceName(serviceName)
        rebuildMenu()
        requestRefresh(forceRebuild: true)
    }

    @objc
    private func switchToDHCP() {
        guard let adapter = selectedAdapter else { return }
        do {
            if let status = try? networkManager.fetchStatus(serviceName: adapter.serviceName),
               status.mode == .manual,
               let ip = status.ip,
               let subnet = status.subnet,
               let router = status.router
            {
                settings.addManualConfig(ManualConfig(ip: ip, subnet: subnet, router: router), for: adapter.serviceName)
            }

            try networkManager.setDHCP(serviceName: adapter.serviceName)
            requestRefresh(forceRebuild: true)
        } catch NetworkPrivilegeError.passwordlessSudoNotConfigured {
            promptPasswordlessSetupAndRetry { [weak self] in
                self?.switchToDHCP()
            }
        } catch {
            showError(error.localizedDescription)
        }
    }

    @objc
    private func applyManualFromHistory(_ sender: NSMenuItem) {
        guard let adapter = selectedAdapter else { return }
        guard let config = sender.representedObject as? ManualConfig else {
            return
        }
        applyManualConfig(config, for: adapter.serviceName)
    }

    private func applyManualConfig(_ config: ManualConfig, for serviceName: String) {
        guard let safeConfig = sanitizeManualConfig(config) else {
            showError("Invalid manual configuration: IP address is not valid.")
            return
        }
        do {
            try networkManager.setManual(serviceName: serviceName, config: safeConfig)
            settings.addManualConfig(safeConfig, for: serviceName)
            requestRefresh(forceRebuild: true)
        } catch NetworkPrivilegeError.passwordlessSudoNotConfigured {
            promptPasswordlessSetupAndRetry { [weak self] in
                self?.applyManualConfig(safeConfig, for: serviceName)
            }
        } catch {
            showError(error.localizedDescription)
        }
    }

    @objc
    private func openManualDialog() {
        guard let adapter = selectedAdapter else { return }
        let defaultIP = currentManualConfig(for: adapter)?.ip
            ?? settings.latestManualConfig(for: adapter.serviceName)?.ip
            ?? ""
        guard let ip = promptManualIP(serviceName: adapter.serviceName, defaultIP: defaultIP) else {
            return
        }
        let config = resolveManualConfig(for: adapter, newIP: ip)
        applyManualConfig(config, for: adapter.serviceName)
    }

    private func promptPasswordlessSetupAndRetry(_ retryAction: () -> Void) {
        let alert = NSAlert()
        alert.messageText = "Enable Passwordless Mode?"
        alert.informativeText = "This app can configure sudo once so switching DHCP/Manual no longer asks for your password every time."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Enable")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else {
            return
        }

        do {
            try networkManager.setupPasswordlessSudo()
            retryAction()
        } catch {
            showError("Failed to enable passwordless mode: \(error.localizedDescription)")
        }
    }

    private func currentManualConfig(for adapter: NetworkAdapter) -> ManualConfig? {
        guard let status = try? networkManager.fetchStatus(serviceName: adapter.serviceName),
              status.mode == .manual,
              let ip = status.ip,
              let subnet = status.subnet,
              let router = status.router
        else {
            return nil
        }
        return ManualConfig(ip: ip, subnet: subnet, router: router)
    }

    private func resolveManualConfig(for adapter: NetworkAdapter, newIP: String) -> ManualConfig {
        if let current = currentManualConfig(for: adapter) {
            if let safe = sanitizeManualConfig(ManualConfig(ip: newIP, subnet: current.subnet, router: current.router)) {
                return safe
            }
        }
        if let saved = settings.latestManualConfig(for: adapter.serviceName) {
            if let safe = sanitizeManualConfig(ManualConfig(ip: newIP, subnet: saved.subnet, router: saved.router)) {
                return safe
            }
        }
        return ManualConfig(ip: newIP, subnet: "255.255.255.0", router: guessDefaultRouter(from: newIP))
    }

    private func isCurrentManualConfig(_ config: ManualConfig) -> Bool {
        guard currentStatus?.mode == .manual else { return false }
        return currentStatus?.ip == config.ip
            && currentStatus?.subnet == config.subnet
            && currentStatus?.router == config.router
    }

    private func guessDefaultRouter(from ip: String) -> String {
        let components = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 4 else { return "192.168.0.1" }
        return "\(components[0]).\(components[1]).\(components[2]).1"
    }

    private func promptManualIP(serviceName: String, defaultIP: String) -> String? {
        let alert = NSAlert()
        alert.messageText = "Manual IP (\(serviceName))"
        alert.informativeText = ""
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Cancel")
        alert.icon = NSImage(size: NSSize(width: 1, height: 1))

        let ipField = NSTextField(string: defaultIP)

        ipField.placeholderString = "192.168.0.10"
        ipField.font = .systemFont(ofSize: 13)
        NSLayoutConstraint.activate([ipField.widthAnchor.constraint(equalToConstant: 240)])

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        ipField.frame = container.bounds
        ipField.autoresizingMask = [.width, .height]
        container.addSubview(ipField)
        alert.accessoryView = container

        while true {
            let response = alert.runModal()
            if response != .alertFirstButtonReturn {
                return nil
            }

            let ip = ipField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)

            guard isValidIPv4(ip) else {
                showError("Invalid IP address: \(ip)")
                continue
            }

            return ip
        }
    }

    private func isValidIPv4(_ value: String) -> Bool {
        let components = value.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 4 else { return false }
        return components.allSatisfy { part in
            guard !part.isEmpty, part.count <= 3, let number = Int(part), (0...255).contains(number) else {
                return false
            }
            return true
        }
    }

    private func normalizePotentialIPv4(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        guard !trimmed.isEmpty, lowered != "none", lowered != "null", lowered != "(null)" else {
            return nil
        }
        return trimmed
    }

    private func sanitizeManualConfig(_ config: ManualConfig) -> ManualConfig? {
        guard let normalizedIP = normalizePotentialIPv4(config.ip), isValidIPv4(normalizedIP) else {
            return nil
        }

        let normalizedSubnet = normalizePotentialIPv4(config.subnet)
        let subnet: String
        if let normalizedSubnet, isValidIPv4(normalizedSubnet) {
            subnet = normalizedSubnet
        } else {
            subnet = "255.255.255.0"
        }

        let normalizedRouter = normalizePotentialIPv4(config.router)
        let router: String
        if let normalizedRouter, isValidIPv4(normalizedRouter) {
            router = normalizedRouter
        } else {
            router = guessDefaultRouter(from: normalizedIP)
        }

        return ManualConfig(ip: normalizedIP, subnet: subnet, router: router)
    }

    private func makeNetworkStatusIcon() -> NSImage {
        if let symbol = NSImage(systemSymbolName: "globe", accessibilityDescription: "Network") {
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
            let image = symbol.withSymbolConfiguration(config) ?? symbol
            image.isTemplate = true
            return image
        }

        // Fallback for older systems without SF Symbols.
        let size = NSSize(width: 16, height: 16)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.labelColor.setStroke()

        let outer = NSBezierPath(ovalIn: NSRect(x: 1.5, y: 1.5, width: 13, height: 13))
        outer.lineWidth = 1.4
        outer.stroke()

        let vertical = NSBezierPath()
        vertical.lineWidth = 1.1
        vertical.move(to: NSPoint(x: 8, y: 2.5))
        vertical.curve(to: NSPoint(x: 8, y: 13.5), controlPoint1: NSPoint(x: 4.8, y: 4.5), controlPoint2: NSPoint(x: 11.2, y: 11.5))
        vertical.stroke()

        let horizontal = NSBezierPath()
        horizontal.lineWidth = 1.1
        horizontal.move(to: NSPoint(x: 2.5, y: 8))
        horizontal.line(to: NSPoint(x: 13.5, y: 8))
        horizontal.stroke()

        image.unlockFocus()
        image.isTemplate = true
        return image
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Network Switch"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    @objc
    private func quitApplication() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
