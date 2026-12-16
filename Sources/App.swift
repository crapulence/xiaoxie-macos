import AppKit
import SwiftUI
import UserNotifications
import ServiceManagement

private enum ReminderNotification {
    static func trigger(for date: Date) -> UNCalendarNotificationTrigger {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        var components = utc.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        components.calendar = utc
        components.timeZone = utc.timeZone
        return UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
    }

    static func schedule(id: String, title: String, body: String, trigger: UNNotificationTrigger?,
                         center: UNUserNotificationCenter) async throws {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
    }
}

@MainActor
final class ReminderStore: ObservableObject {
    @Published private(set) var entries: [Reminder]
    @Published private(set) var authorization = UNAuthorizationStatus.notDetermined
    @Published private(set) var queued = 0
    @Published private(set) var next: Date?
    @Published private(set) var login = SMAppService.Status.notRegistered
    @Published private(set) var notice = ""
    @Published private(set) var loginNotice = ""
    private let center = UNUserNotificationCenter.current()
    private let defaults: UserDefaults
    private let key = "reminders.v1"
    private var refreshTask: Task<Void, Never>?
    private var revision = 0
    private var saveAllowed = true
    private var rolloverTask: Task<Void, Never>?
    private var rolloverAt: Date?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key) {
            do {
                entries = try JSONDecoder().decode([Reminder].self, from: data)
            } catch {
                entries = []
                notice = "无法读取已保存的提醒。为保留原数据，暂不覆盖。"
                saveAllowed = false
            }
        } else {
            entries = []
        }
    }

    var permitted: Bool { [.authorized, .provisional].contains(authorization) }
    var authorizationLabel: String {
        if permitted { return "通知已开启" }
        return authorization == .denied ? "通知未获允许" : "通知尚未开启"
    }

    func save(_ item: Reminder) {
        var updated = entries
        if let index = updated.firstIndex(where: { $0.id == item.id }) { updated[index] = item }
        else { updated.append(item) }
        commit(updated)
    }

    func remove(_ id: UUID) { commit(entries.filter { $0.id != id }) }

    private func commit(_ reminders: [Reminder]) {
        guard saveAllowed else { return }
        do {
            defaults.set(try JSONEncoder().encode(reminders), forKey: key)
            entries = reminders
            refresh()
        } catch { notice = "提醒未保存：\(error.localizedDescription)" }
    }

    func refresh() {
        revision += 1
        guard refreshTask == nil else { return }
        refreshTask = Task {
            var current: Int
            repeat {
                current = revision
                await reconcile()
            } while revision != current
            refreshTask = nil
        }
    }

    private func reconcile() async {
        login = SMAppService.mainApp.status
        authorization = await center.notificationSettings().authorizationStatus
        let now = Date()
        let batch = Schedule.nextBatch(entries, after: now)
        guard permitted, saveAllowed else {
            rolloverTask?.cancel()
            rolloverTask = nil
            rolloverAt = nil
            next = batch.first?.fire
            queued = 0
            return
        }

        // Let a due rollover finish instead of cancelling it during activation.
        if let due = rolloverAt, (0...2).contains(now.timeIntervalSince(due)) { return }

        let first = batch.first
        let pending = await center.pendingNotificationRequests().filter { $0.identifier.hasPrefix("reminder.") }
        let existing = pending.first { $0.identifier == first?.key }
        let reusable = existing.map { request in
            guard let first else { return false }
            return request.content.title == first.reminder.message
                && request.content.body == notificationBody(for: first.reminder)
                && request.content.attachments.isEmpty
        } ?? false
        let stale = pending.filter { !reusable || $0.identifier != first?.key }
        if !stale.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: stale.map(\.identifier))
        }
        if let first, !reusable, first.fire.timeIntervalSinceNow > 1 {
            let trigger = ReminderNotification.trigger(for: first.fire)
            if let date = trigger.nextTriggerDate(), abs(date.timeIntervalSince(first.fire)) < 1 {
                try? await ReminderNotification.schedule(id: first.key, title: first.reminder.message,
                                                         body: notificationBody(for: first.reminder),
                                                         trigger: trigger, center: center)
            }
        }
        let confirmed = await center.pendingNotificationRequests()
        let armedKey = first.flatMap { entry in confirmed.contains { $0.identifier == entry.key } ? entry.key : nil }
        queued = armedKey == nil ? 0 : 1
        next = first?.fire
        let queueNotice = "系统未保留排程，小歇运行时会按时发送"
        if first != nil && armedKey == nil { notice = queueNotice }
        else if notice == queueNotice { notice = "" }

        rolloverTask?.cancel()
        rolloverTask = nil
        rolloverAt = first?.fire
        guard let first else { return }
        rolloverTask = Task { [weak self] in
            let delay = max(0, first.fire.timeIntervalSinceNow + 0.5)
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            defer {
                if !Task.isCancelled {
                    self.rolloverAt = nil
                    self.rolloverTask = nil
                    self.refresh()
                }
            }
            guard Date().timeIntervalSince(first.fire) < 15 else { return }
            let delivered = Set(await self.center.deliveredNotifications().map { $0.request.identifier })
            for entry in batch where entry.key != armedKey && !delivered.contains(entry.key) {
                guard !Task.isCancelled, self.entries.contains(entry.reminder) else { continue }
                do {
                    try await ReminderNotification.schedule(id: entry.key, title: entry.reminder.message,
                                                             body: self.notificationBody(for: entry.reminder),
                                                             trigger: nil, center: self.center)
                } catch { self.notice = "系统未能显示一条提醒" }
            }
        }
    }

    private func notificationBody(for item: Reminder) -> String {
        item.lead > 0 ? "预定 \(item.clock) · 提前 \(item.lead) 分钟" : item.repeatLabel
    }

    func requestNotifications() {
        if authorization == .denied { openNotificationSettings(); return }
        Task {
            do {
                _ = try await center.requestAuthorization(options: [.alert, .sound])
                notice = ""
            } catch { notice = "无法开启通知：\(error.localizedDescription)" }
            refresh()
        }
    }

    func openNotificationSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
    }

    func toggleLogin() {
        let service = SMAppService.mainApp
        loginNotice = ""
        do {
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval:
                SMAppService.openSystemSettingsLoginItems()
                loginNotice = "请在系统设置的登录项里确认。"
            default: try service.register()
            }
        } catch { loginNotice = "登录项未更改：\(error.localizedDescription)" }
        login = service.status
    }
}

struct RemindersView: View {
    @ObservedObject var store: ReminderStore
    let openSettings: () -> Void
    @State private var editor: Reminder?
    @State private var removing: Reminder?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("小歇").font(.title.bold())
                    if let next = store.next {
                        Text("下次提醒：\(next.formatted(.dateTime.month().day().weekday(.abbreviated).hour().minute()))")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("没有启用的提醒").foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button { editor = Reminder() } label: { Label("新增提醒", systemImage: "plus") }
                    .keyboardShortcut("n").buttonStyle(.borderedProminent)
                Button(action: openSettings) {
                    Image(systemName: "gearshape")
                }.accessibilityLabel("设置").help("设置").keyboardShortcut(",", modifiers: .command)
            }
            HStack {
                Label(store.authorizationLabel, systemImage: store.permitted ? "bell.badge.fill" : "bell.slash")
                Spacer()
                if store.permitted {
                    Text("已排程 \(store.queued) 条").foregroundStyle(.secondary)
                } else if store.authorization == .notDetermined {
                    Button("开启通知", action: store.requestNotifications)
                }
            }
            .padding(10)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            if !store.notice.isEmpty {
                Text(store.notice).font(.caption).foregroundStyle(.secondary)
            }

            if store.entries.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "bell").font(.system(size: 28)).foregroundStyle(.secondary)
                    Text("还没有提醒")
                    Text("点击「新增提醒」开始。").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(store.entries) { item in
                        HStack(spacing: 12) {
                            Text(item.clock).font(.title3.monospacedDigit()).frame(width: 67, alignment: .leading)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.message).lineLimit(1).font(.body.weight(.medium))
                                Text(item.repeatLabel + (item.lead > 0 ? " · 提前 \(item.lead) 分钟" : ""))
                                    .font(.caption).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            Button { editor = item } label: { Image(systemName: "pencil") }
                                .help("编辑").accessibilityLabel("编辑 \(item.message)")
                            Button { removing = item } label: { Image(systemName: "trash") }
                                .help("删除").accessibilityLabel("删除 \(item.message)")
                            Toggle("启用 \(item.message)", isOn: Binding(get: { item.enabled }, set: { value in
                                var change = item; change.enabled = value; store.save(change)
                            })).labelsHidden().toggleStyle(.switch).controlSize(.small)
                        }.padding(.vertical, 5)
                    }
                }.listStyle(.inset)
            }
        }
        .padding(17)
        .frame(minWidth: 490, minHeight: 530)
        .sheet(item: $editor) { item in
            EditorView(reminder: item) { store.save($0); editor = nil }
        }
        .alert("删除这条提醒？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { item in
            Button("删除", role: .destructive) { store.remove(item.id); removing = nil }
            Button("取消", role: .cancel) { removing = nil }
        } message: { Text($0.clock + "  " + $0.message) }

    }
}

struct ReminderSettingsView: View {
    @ObservedObject var store: ReminderStore

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("设置").font(.title2.bold())
            HStack {
                Text("登录后启动")
                Spacer()
                if store.login == .requiresApproval {
                    Button("前往登录项") { store.toggleLogin() }
                } else {
                    Toggle("登录后启动", isOn: Binding(
                        get: { store.login == .enabled },
                        set: { enabled in
                            if enabled != (store.login == .enabled) { store.toggleLogin() }
                        }
                    )).labelsHidden().toggleStyle(.switch)
                }
            }
            if !store.loginNotice.isEmpty {
                Text(store.loginNotice).font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Text("系统通知")
                Spacer()
                Button("通知设置", action: store.openNotificationSettings)
            }
        }.padding(22).frame(width: 390)
    }
}

struct EditorView: View {
    @Environment(\.dismiss) private var dismiss
    @State var reminder: Reminder
    let onSave: (Reminder) -> Void
    @State private var leadText: String

    init(reminder: Reminder, onSave: @escaping (Reminder) -> Void) {
        _reminder = State(initialValue: reminder)
        _leadText = State(initialValue: String(reminder.lead))
        self.onSave = onSave
    }

    private var date: Binding<Date> {
        Binding(get: {
            Schedule.localCalendar().date(bySettingHour: reminder.hour, minute: reminder.minute, second: 0,
                                          of: Date()) ?? Date()
        }, set: { value in
            let cal = Schedule.localCalendar()
            reminder.hour = cal.component(.hour, from: value)
            reminder.minute = cal.component(.minute, from: value)
        })
    }
    private var lead: Int? {
        Int(leadText.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { (0...1440).contains($0) ? $0 : nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("编辑提醒").font(.headline)
            TextField("提醒内容", text: $reminder.message, prompt: Text("例如：起身走两分钟"))
                .textFieldStyle(.roundedBorder).onSubmit {}
            DatePicker("提醒时间", selection: date, displayedComponents: .hourAndMinute)
            Picker("重复", selection: $reminder.mode) {
                ForEach(RepeatMode.allCases) { Text($0.label).tag($0) }
            }.pickerStyle(.segmented)
            if reminder.mode == .weekly {
                HStack(spacing: 8) {
                    ForEach(Reminder.weekdays, id: \.0) { day, name in
                        Toggle(name, isOn: Binding(get: { reminder.weekdays.contains(day) }, set: { selected in
                            if selected { reminder.weekdays.insert(day) } else { reminder.weekdays.remove(day) }
                        })).toggleStyle(.button).accessibilityLabel("周" + name)
                    }
                    Button("工作日") { reminder.weekdays = Reminder.workdays }
                        .buttonStyle(.link)
                }
            }
            if reminder.mode == .monthly {
                Stepper("每月 \(reminder.monthDay) 日", value: $reminder.monthDay, in: 1...31)
                Text("当月没有这个日期就跳过。例如每月 31 日不会在 2 月响。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Text("提前")
                TextField("0", text: $leadText).textFieldStyle(.roundedBorder).frame(width: 70)
                    .accessibilityLabel("提前分钟数")
                Text("分钟")
            }
            Text("0 表示准点。提前提醒只响一次；如果跨过午夜，会在前一天响。")
                .font(.caption).foregroundStyle(.secondary)
            if lead == nil { Text("请输入 0–1440 的整数。").font(.caption).foregroundStyle(.red) }
            Divider()
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    guard let lead else { return }
                    reminder.lead = lead
                    reminder.message = reminder.message.trimmingCharacters(in: .whitespacesAndNewlines)
                    if reminder.isValid { onSave(reminder) }
                }.keyboardShortcut(.defaultAction)
                    .disabled(!reminder.isValid || lead == nil)
            }
        }.padding(20).frame(width: 420)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    private let store = ReminderStore()
    private var status: NSStatusItem?
    private var window: NSWindow?
    private var settingsWindow: NSWindow?
    private let contextMenu = NSMenu()
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        if let icon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: icon) {
            NSApp.applicationIconImage = image
        }
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.status = status
        status.button?.image = NSImage(systemSymbolName: "bell", accessibilityDescription: "小歇")
        status.button?.toolTip = "小歇"
        for (label, action) in [("打开小歇", #selector(showWindow)), ("退出小歇", #selector(quit))] {
            let item = NSMenuItem(title: label, action: action, keyEquivalent: "")
            item.target = self
            contextMenu.addItem(item)
        }
        if let button = status.button {
            button.target = self
            button.action = #selector(statusClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        timer = Timer.scheduledTimer(withTimeInterval: 900, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.store.refresh() }
        }
        for name in [Notification.Name.NSSystemTimeZoneDidChange, .NSSystemClockDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.store.refresh() }
            })
        }
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
             object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.store.refresh() } })
        store.refresh()
        showWindow()
    }

    @objc private func statusClicked(_ button: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            button.highlight(true)
            defer { button.highlight(false) }
            let bottom = button.isFlipped ? button.bounds.maxY + 3 : button.bounds.minY - 3
            contextMenu.popUp(positioning: nil, at: NSPoint(x: button.bounds.minX, y: bottom), in: button)
        } else {
            showWindow()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) { store.refresh() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    @objc private func showWindow() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 565),
                styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            w.title = "小歇"
            w.delegate = self
            w.collectionBehavior = [.managed, .fullScreenNone, .fullScreenDisallowsTiling]
            w.level = .normal
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: RemindersView(store: store, openSettings: { [weak self] in
                self?.showSettings()
            }))
            w.minSize = NSSize(width: 500, height: 550)
            w.center()
            window = w
        }
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        if let window { bringToDesktop(window) }
        store.refresh()
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        NSApp.setActivationPolicy(.accessory)
    }

    private func showSettings() {
        if settingsWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 390, height: 190),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
            w.title = "小歇设置"
            w.collectionBehavior = [.managed, .fullScreenNone, .fullScreenDisallowsTiling]
            w.level = .normal
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: ReminderSettingsView(store: store))
            w.center()
            settingsWindow = w
        }
        if let settingsWindow { bringToDesktop(settingsWindow) }
        store.refresh()
    }

    private func bringToDesktop(_ window: NSWindow) {
        // Order the managed window first so activation can follow its Space.
        // Do not join other apps' full-screen Spaces or move into the active Space.
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func quit() { NSApp.terminate(nil) }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification)
        async -> UNNotificationPresentationOptions {
        return [.banner, .list, .sound]
    }
}

@main
struct Launch {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let mainMenu = NSMenu()
        // AppKit reserves the first main-menu item for the application menu.
        let appItem = NSMenuItem()
        appItem.submenu = NSMenu(title: "小歇")
        mainMenu.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "编辑")
        for (title, selector, key) in [("剪切", #selector(NSText.cut(_:)), "x"),
                                       ("复制", #selector(NSText.copy(_:)), "c"),
                                       ("粘贴", #selector(NSText.paste(_:)), "v"),
                                       ("全选", #selector(NSText.selectAll(_:)), "a")] {
            // Leaving target nil routes the command to the focused text field.
            edit.addItem(withTitle: title, action: selector, keyEquivalent: key)
        }
        editItem.submenu = edit
        mainMenu.addItem(editItem)
        app.mainMenu = mainMenu
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
