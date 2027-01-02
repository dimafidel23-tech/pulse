// Pulse для iPhone: показывает index.html и даёт ему системный Bluetooth, в том числе в фоне.
import UIKit
import WebKit
import CoreBluetooth
import UserNotifications
import BackgroundTasks

typealias Reply = (Any?, String?) -> Void

// MARK: - Bluetooth

final class Band: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let shared = Band()

    var js: ((String) -> Void)?          // выполнить код на странице
    var background = true

    private var central: CBCentralManager!
    private var band: CBPeripheral?
    private var wanted = UserDefaults.standard.bool(forKey: "wanted")   // держать связь, пока человек сам не отключил
    private let bandServices = [CBUUID(string: "F0080001-0451-4000-B000-000000000000"), CBUUID(string: "FEE7")]

    private var onState: [() -> Void] = []
    private var onConnect: [Reply] = []
    private var onServices: [(CBUUID?, Reply)] = []
    private var onChars: [String: [Reply]] = [:]
    private var onNotify: [String: [Reply]] = [:]
    private var onRead: [String: [Reply]] = [:]
    private var onWrite: [String: [Reply]] = [:]

    private var scanReply: Reply?
    private var scanNames: [String] = []
    private var scanBest: (CBPeripheral, String, Int)?
    private var lastWake = Date.distantPast

    // Уведомления iPhone на браслете (ANCS): включает человек. Если браслет или iPhone откажут, связь остаётся обычной.
    private var ancs = UserDefaults.standard.bool(forKey: "ancs")
    private var ancsWasOK = UserDefaults.standard.bool(forKey: "ancsWasOK")
    private var ancsTry = 0
    private var linkedAt = Date.distantPast
    private var switching = false

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: nil,
                                   options: [CBCentralManagerOptionRestoreIdentifierKey: "pulse-band"])
    }

    // MARK: команды со страницы

    func handle(_ m: [String: Any], _ reply: @escaping Reply) {
        let svc = m["svc"] as? String ?? "", uuid = m["uuid"] as? String ?? ""
        switch m["op"] as? String {
        case "devices":
            whenReady { _ in
                guard let id = UserDefaults.standard.string(forKey: "bandId") else { return reply([], nil) }
                reply([["id": id, "name": UserDefaults.standard.string(forKey: "bandName") ?? ""]], nil)
            }
        case "request":
            whenReady { hint in
                if let hint = hint { return reply(nil, "HintError|" + hint) }
                self.scan(m["names"] as? [String] ?? [], reply)
            }
        case "connect":
            whenReady { hint in
                if let hint = hint { return reply(nil, "HintError|" + hint) }
                self.connect(m["id"] as? String ?? "", reply)
            }
        case "disconnect":
            keep(false); Remind.shared.linked()
            if let p = band { central.cancelPeripheralConnection(p) }
            reply(true, nil)
        case "ancs":
            guard let p = linked(reply) else { return }
            if p.ancsAuthorized { setAncs(true); tellAncs(); return reply(true, nil) }
            setAncs(true); keep(true)
            switching = true                       // переподключаемся уже с просьбой о доступе
            central.cancelPeripheralConnection(p)
            reply(true, nil)
        case "services":
            guard let p = linked(reply) else { return }
            let u = uuid.isEmpty ? nil : CBUUID(string: uuid)
            if let u = u, let s = p.services?.first(where: { $0.uuid == u }) { return reply([Band.full(s.uuid)], nil) }
            onServices.append((u, reply))
            p.discoverServices(u.map { [$0] })
        case "chars":
            guard let p = linked(reply) else { return }
            guard let s = p.services?.first(where: { Band.full($0.uuid) == svc }) else { return reply(nil, "NotFoundError|Нет сервиса") }
            if let c = s.characteristics, !c.isEmpty { return reply(c.map(Band.describe), nil) }
            onChars[svc, default: []].append(reply)
            p.discoverCharacteristics(nil, for: s)
        case "notify":
            guard let p = linked(reply), let c = char(svc, uuid, reply) else { return }
            let on = m["on"] as? Bool ?? true
            if c.isNotifying == on { return reply(true, nil) }
            onNotify[svc + "|" + uuid, default: []].append(reply)
            p.setNotifyValue(on, for: c)
        case "read":
            guard let p = linked(reply), let c = char(svc, uuid, reply) else { return }
            onRead[svc + "|" + uuid, default: []].append(reply)
            p.readValue(for: c)
        case "write":
            guard let p = linked(reply), let c = char(svc, uuid, reply) else { return }
            guard let d = Data(base64Encoded: m["data"] as? String ?? "") else { return reply(nil, "DataError|Пустая команда") }
            if m["resp"] as? Bool ?? true {
                onWrite[svc + "|" + uuid, default: []].append(reply)
                p.writeValue(d, for: c, type: .withResponse)
            } else {
                p.writeValue(d, for: c, type: .withoutResponse)
                reply(true, nil)
            }
        default:
            reply(nil, "NotSupportedError|Неизвестная команда")
        }
    }

    // Ждёт, пока система сообщит состояние Bluetooth (до 4 секунд). hint == nil — можно работать.
    private func whenReady(_ go: @escaping (String?) -> Void) {
        func hint() -> String? {
            switch central.state {
            case .poweredOn: return nil
            case .poweredOff: return "Включи Bluetooth в настройках iPhone"
            case .unauthorized: return "Разреши Pulse доступ к Bluetooth в настройках iPhone"
            case .unsupported: return "Bluetooth здесь недоступен"
            default: return "Bluetooth ещё не готов, попробуй снова"
            }
        }
        if central.state != .unknown && central.state != .resetting { return go(hint()) }
        var done = false
        let finish = { if !done { done = true; go(hint()) } }
        onState.append(finish)
        // первый запуск: человек читает вопрос про Bluetooth, поэтому ждём дольше
        let wait: Double = CBCentralManager.authorization == .notDetermined ? 60 : 4
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: finish)
    }

    private func linked(_ reply: Reply) -> CBPeripheral? {
        if let p = band, p.state == .connected { return p }
        reply(nil, "NetworkError|Браслет не подключён")
        return nil
    }

    private func char(_ svc: String, _ uuid: String, _ reply: Reply) -> CBCharacteristic? {
        let s = band?.services?.first { Band.full($0.uuid) == svc }
        if let c = s?.characteristics?.first(where: { Band.full($0.uuid) == uuid }) { return c }
        reply(nil, "NotFoundError|Нет характеристики")
        return nil
    }

    private func keep(_ on: Bool) {
        wanted = on
        UserDefaults.standard.set(on, forKey: "wanted")
    }

    // MARK: поиск и связь

    private func scan(_ names: [String], _ reply: @escaping Reply) {
        if let old = scanReply { old(nil, "AbortError|Новый поиск"); endScan() }
        // браслет, который iPhone уже держит подключённым (уведомления, G Band), в эфире не виден — берём его напрямую
        if let p = central.retrieveConnectedPeripherals(withServices: bandServices).first {
            return found(p, p.name ?? names.first ?? "", reply)
        }
        scanNames = names; scanBest = nil; scanReply = reply
        central.scanForPeripherals(withServices: nil, options: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in self?.finishScan() }
    }

    private func finishScan() {
        guard let reply = scanReply else { return }
        let best = scanBest
        endScan()
        if let (p, name, _) = best { found(p, name, reply) }
        else { reply(nil, "HintError|Браслет не найден. Закрой G Band и поднеси браслет ближе") }
    }

    private func endScan() { central.stopScan(); scanReply = nil; scanBest = nil }

    private func found(_ p: CBPeripheral, _ name: String, _ reply: Reply) {
        if let old = band, old.identifier != p.identifier { central.cancelPeripheralConnection(old) }
        band = p; p.delegate = self
        UserDefaults.standard.set(p.identifier.uuidString, forKey: "bandId")
        UserDefaults.standard.set(name, forKey: "bandName")
        reply(["id": p.identifier.uuidString, "name": name], nil)
    }

    private func connect(_ id: String, _ reply: @escaping Reply) {
        if band?.identifier.uuidString != id {
            guard let u = UUID(uuidString: id), let p = central.retrievePeripherals(withIdentifiers: [u]).first
            else { return reply(nil, "NetworkError|Браслет неизвестен") }
            band = p; p.delegate = self
        }
        guard let p = band else { return reply(nil, "NetworkError|Нет браслета") }
        keep(true)
        if p.state == .connected { tellAncs(); return reply(true, nil) }
        var done = false
        onConnect.append { v, e in if !done { done = true; reply(v, e) } }
        link(p)
        // страница перестаёт ждать, но система продолжает: как только браслет окажется рядом, свяжется сама
        DispatchQueue.main.asyncAfter(deadline: .now() + (ancs && !ancsWasOK ? 60 : 15)) { if !done { done = true; reply(nil, "NetworkError|Браслет не отвечает") } }
    }

    private func relink() {
        guard wanted, central.state == .poweredOn else { return }
        if band == nil, let id = UserDefaults.standard.string(forKey: "bandId"), let u = UUID(uuidString: id) {
            band = central.retrievePeripherals(withIdentifiers: [u]).first
            band?.delegate = self
        }
        if let p = band, p.state != .connected { link(p) }
    }

    private func link(_ p: CBPeripheral) {
        guard ancs else { return central.connect(p, options: nil) }
        central.connect(p, options: [CBConnectPeripheralOptionRequiresANCS: true])
        guard !ancsWasOK else { return }
        ancsTry += 1
        let n = ancsTry
        DispatchQueue.main.asyncAfter(deadline: .now() + 70) { [weak self] in
            guard let self = self, n == self.ancsTry, self.ancs, !self.ancsWasOK, self.band?.ancsAuthorized != true else { return }
            self.dropAncs()
        }
    }

    private func setAncs(_ on: Bool) { ancs = on; UserDefaults.standard.set(on, forKey: "ancs") }

    // Доступ не дали: возвращаем обычную связь без уведомлений
    private func dropAncs() {
        setAncs(false); ancsTry += 1
        js?("__pulse.ancs(false,true)")
        if let p = band, p.state != .connected { central.cancelPeripheralConnection(p); relink() }
    }

    private func tellAncs() {
        let ok = band?.state == .connected && band?.ancsAuthorized == true
        if ok && !ancsWasOK { ancsWasOK = true; UserDefaults.standard.set(true, forKey: "ancsWasOK") }
        if ok && !ancs { setAncs(true) }
        js?("__pulse.ancs(\(ok),false)")
    }

    func centralManager(_ c: CBCentralManager, didUpdateANCSAuthorizationFor p: CBPeripheral) { tellAncs() }

    // MARK: ответы системы

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .unknown || c.state == .resetting { return }
        let w = onState; onState = []
        w.forEach { $0() }
        if c.state == .poweredOn { relink() } else { drop() }
    }

    func centralManager(_ c: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let p = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first else { return }
        band = p; p.delegate = self
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData ad: [String: Any], rssi: NSNumber) {
        guard scanReply != nil else { return }
        let name = (ad[CBAdvertisementDataLocalNameKey] as? String) ?? p.name ?? ""
        guard scanNames.contains(where: { !$0.isEmpty && name.lowercased().hasPrefix($0.lowercased()) }) else { return }
        let first = scanBest == nil
        if first || rssi.intValue > scanBest!.2 { scanBest = (p, name, rssi.intValue) }
        // ещё полторы секунды: вдруг рядом есть браслет поближе
        if first { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.finishScan() } }
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        let w = onConnect; onConnect = []
        w.forEach { $0(true, nil) }
        linkedAt = Date()
        Remind.shared.linked()
        tellAncs()
        wake(force: true)        // связь вернулась сама — страница подхватит и заберёт данные
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        let w = onConnect; onConnect = []
        w.forEach { $0(nil, "NetworkError|" + (error?.localizedDescription ?? "Не удалось подключиться")) }
        if ancs && !ancsWasOK { dropAncs() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.relink() }
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        drop()
        if wanted && !switching { Remind.shared.lost() }
        if switching { switching = false }
        else if ancs && !ancsWasOK && Date().timeIntervalSince(linkedAt) < 40 { dropAncs() }
        if p.identifier == band?.identifier { relink() }
    }

    private func drop() {
        let e = "NetworkError|Связь прервалась"
        let a = onServices.map { $0.1 } + [onChars, onNotify, onRead, onWrite].flatMap { $0.values.flatMap { $0 } }
        onServices = []; onChars = [:]; onNotify = [:]; onRead = [:]; onWrite = [:]
        a.forEach { $0(nil, e) }
        if let id = band?.identifier.uuidString { js?("__pulse.lost('\(id)')") }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        let w = onServices; onServices = []
        let all = p.services ?? []
        for (u, reply) in w {
            let s = u == nil ? all : all.filter { $0.uuid == u }
            if s.isEmpty { reply(nil, "NotFoundError|" + (error?.localizedDescription ?? "Нет сервиса")) }
            else { reply(s.map { Band.full($0.uuid) }, nil) }
        }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        let w = onChars.removeValue(forKey: Band.full(s.uuid)) ?? []
        let list = (s.characteristics ?? []).map(Band.describe)
        w.forEach { error == nil ? $0(list, nil) : $0(nil, "NetworkError|" + error!.localizedDescription) }
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        answer(&onNotify, c, true, error)
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        answer(&onWrite, c, true, error, one: true)
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        let b64 = c.value?.base64EncodedString() ?? ""
        answer(&onRead, c, b64, error)
        guard error == nil, c.isNotifying, let s = c.service else { return }
        if let v = c.value, let pct = Charge.percent([UInt8](v)), Band.full(s.uuid) == Band.main { Remind.shared.charge(pct) }
        js?("__pulse.value('\(Band.full(s.uuid))','\(Band.full(c.uuid))','\(b64)')")
        wake(force: false)
    }

    func peripheral(_ p: CBPeripheral, didModifyServices s: [CBService]) {}

    private func answer(_ box: inout [String: [Reply]], _ c: CBCharacteristic, _ v: Any, _ error: Error?, one: Bool = false) {
        let k = (c.service.map { Band.full($0.uuid) } ?? "") + "|" + Band.full(c.uuid)
        guard var w = box.removeValue(forKey: k), !w.isEmpty else { return }
        if one && w.count > 1 { let f = w.removeFirst(); box[k] = w; w = [f] }
        w.forEach { error == nil ? $0(v, nil) : $0(nil, "NetworkError|" + error!.localizedDescription) }
    }

    // В фоне iOS даёт несколько секунд после каждого сообщения браслета: раз в полчаса забираем за это время свежие данные
    private func wake(force: Bool) {
        if !background { if force { js?("__pulse.wake()") }; return }
        guard force || Date().timeIntervalSince(lastWake) > 30 * 60 else { return }
        lastWake = Date()
        askCharge()
        var task = UIBackgroundTaskIdentifier.invalid
        let end = { if task != .invalid { UIApplication.shared.endBackgroundTask(task); task = .invalid } }
        task = UIApplication.shared.beginBackgroundTask(withName: "band") { end() }
        js?("__pulse.wake()")
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { end() }
    }

    // Заряд спрашиваем напрямую, не через страницу: в фоне она может спать
    func askCharge() {
        guard let p = band, p.state == .connected, let s = p.services?.first(where: { Band.full($0.uuid) == Band.main }),
              let c = s.characteristics?.first(where: { Band.full($0.uuid) == Band.main.replacingOccurrences(of: "f0080001", with: "f0080003") })
        else { return }
        p.writeValue(Data([0xA0] + [UInt8](repeating: 0, count: 19)), for: c, type: c.properties.contains(.write) ? .withResponse : .withoutResponse)
    }

    // Проверка по расписанию iOS: браслет мог долго молчать
    func check() { relink(); wake(force: true) }

    // MARK: мелочи

    static let main = "f0080001-0451-4000-b000-000000000000"

    static func full(_ u: CBUUID) -> String {
        let s = u.uuidString.lowercased(), tail = "-0000-1000-8000-00805f9b34fb"
        return s.count == 4 ? "0000" + s + tail : s.count == 8 ? s + tail : s
    }

    static func describe(_ c: CBCharacteristic) -> [String: Any] {
        let p = c.properties
        return ["uuid": full(c.uuid), "props": ["read": p.contains(.read), "write": p.contains(.write),
                "writeWithoutResponse": p.contains(.writeWithoutResponse), "notify": p.contains(.notify), "indicate": p.contains(.indicate)]]
    }
}

// MARK: - Напоминания Pulse

final class Remind: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Remind()
    private let center = UNUserNotificationCenter.current()

    func start() { center.delegate = self }

    func permit(_ reply: @escaping Reply) {
        center.requestAuthorization(options: [.alert, .sound]) { ok, _ in reply(ok, nil) }
    }

    func bedtime(_ at: [String: Any], _ reply: @escaping Reply) {
        center.removePendingNotificationRequests(withIdentifiers: ["bed"])
        guard let h = at["h"] as? Int, let m = at["m"] as? Int else { return reply(true, nil) }
        add("bed", at, UNCalendarNotificationTrigger(dateMatching: DateComponents(hour: h, minute: m), repeats: true), reply)
    }

    // MARK: заряд браслета. Тексты присылает страница, пороги — Charge.swift
    private let store = UserDefaults.standard
    private var texts: [String: String]? { store.dictionary(forKey: "batTexts") as? [String: String] }

    func battery(_ t: [String: Any], _ reply: @escaping Reply) {
        guard t["on"] as? Bool == true else {
            store.removeObject(forKey: "batTexts"); linked()
            return reply(true, nil)
        }
        let first = texts == nil
        store.set(t.compactMapValues { $0 as? String }, forKey: "batTexts")
        if first { store.set(0, forKey: "batLast"); Band.shared.askCharge() }
        reply(true, nil)
    }

    func charge(_ pct: Int) {
        store.set(pct, forKey: "batPct")
        guard let t = texts else { return }
        let r = Charge.next(pct, last: store.integer(forKey: "batLast"))
        store.set(r.last, forKey: "batLast")
        if r.warn { add("bat", ["title": t["low"] ?? "", "body": (t["left"] ?? "").replacingOccurrences(of: "#", with: "\(pct)")], nil) { _, _ in } }
        else if r.last == 0 { center.removeDeliveredNotifications(withIdentifiers: ["bat"]) }
    }

    // Связь пропала: если за 10 минут не вернётся, iPhone сам покажет предупреждение, даже если приложение спит
    func lost() {
        guard let t = texts else { return }
        let pct = store.integer(forKey: "batPct"), dead = pct > 0 && pct <= 10
        add("lost", ["title": t[dead ? "dead" : "lost"] ?? "", "body": t[dead ? "deadText" : "lostText"] ?? ""],
            UNTimeIntervalNotificationTrigger(timeInterval: 600, repeats: false)) { _, _ in }
    }

    func linked() {
        center.removePendingNotificationRequests(withIdentifiers: ["lost"])
        center.removeDeliveredNotifications(withIdentifiers: ["lost"])
    }

    private func add(_ id: String, _ m: [String: Any], _ t: UNNotificationTrigger?, _ reply: @escaping Reply) {
        let c = UNMutableNotificationContent()
        c.title = m["title"] as? String ?? "Pulse"
        c.body = m["body"] as? String ?? ""
        c.sound = .default
        center.add(UNNotificationRequest(identifier: id, content: c, trigger: t)) { e in
            reply(e == nil ? true : nil, e.map { "NetworkError|" + $0.localizedDescription })
        }
    }

    // показывать и когда Pulse открыт
    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) { done([.banner, .sound]) }
}

// MARK: - Файл с копией данных

enum Vault {
    static let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("pulse-data.json")
    static func save(_ s: String) -> Bool { (try? Data(s.utf8).write(to: url, options: .atomic)) != nil }
    static func load() -> String? { (try? Data(contentsOf: url)).flatMap { String(data: $0, encoding: .utf8) } }
}

// MARK: - Экран

final class PageLoader: NSObject, WKURLSchemeHandler {
    func webView(_ w: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, let file = Bundle.main.url(forResource: "index", withExtension: "html"),
              let data = try? Data(contentsOf: file) else { return task.didFailWithError(URLError(.fileDoesNotExist)) }
        let r = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                headerFields: ["Content-Type": "text/html; charset=utf-8", "Content-Length": "\(data.count)"])!
        task.didReceive(r); task.didReceive(data); task.didFinish()
    }
    func webView(_ w: WKWebView, stop task: WKURLSchemeTask) {}
}

final class Screen: UIViewController, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
    private var web: WKWebView!
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        let bg = UIColor(red: 11/255, green: 15/255, blue: 18/255, alpha: 1)
        view.backgroundColor = bg
        let conf = WKWebViewConfiguration()
        conf.setURLSchemeHandler(PageLoader(), forURLScheme: "pulse")
        conf.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "pulse")
        addScripts(conf.userContentController)
        web = WKWebView(frame: view.bounds, configuration: conf)
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        web.navigationDelegate = self
        web.isOpaque = false
        web.backgroundColor = bg
        web.scrollView.backgroundColor = bg
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.showsVerticalScrollIndicator = false
        view.addSubview(web)
        Band.shared.js = { [weak self] code in self?.web.evaluateJavaScript(code, completionHandler: nil) }
        open()
    }

    private func open() { web.load(URLRequest(url: URL(string: "pulse://app/index.html")!)) }

    private func addScripts(_ c: WKUserContentController) {
        c.removeAllUserScripts()
        var code = ""
        if let saved = Vault.load(), let q = try? JSONSerialization.data(withJSONObject: [saved]), let s = String(data: q, encoding: .utf8) {
            code = "window.__pulseSaved = \(s)[0];\n"
        }
        if let f = Bundle.main.url(forResource: "native", withExtension: "js"), let s = try? String(contentsOf: f, encoding: .utf8) { code += s }
        c.addUserScript(WKUserScript(source: code, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard let m = message.body as? [String: Any] else { return replyHandler(nil, "DataError|Не понял команду") }
        switch m["op"] as? String {
        case "save": replyHandler(Vault.save(m["data"] as? String ?? ""), nil)
        case "copy": UIPasteboard.general.string = m["data"] as? String; replyHandler(true, nil)
        case "paste": replyHandler(UIPasteboard.general.string ?? "", nil)
        case "permit": Remind.shared.permit { v, e in DispatchQueue.main.async { replyHandler(v, e) } }
        case "bedtime": Remind.shared.bedtime(m["at"] as? [String: Any] ?? [:]) { v, e in DispatchQueue.main.async { replyHandler(v, e) } }
        case "battery": Remind.shared.battery(m["t"] as? [String: Any] ?? [:]) { v, e in DispatchQueue.main.async { replyHandler(v, e) } }
        case "settings":
            if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
            replyHandler(true, nil)
        default: Band.shared.handle(m) { v, e in DispatchQueue.main.async { replyHandler(v, e) } }
        }
    }

    // если iOS выгрузила страницу из памяти — открыть заново со свежей копией данных
    func webViewWebContentProcessDidTerminate(_ w: WKWebView) { addScripts(w.configuration.userContentController); open() }
}

// MARK: - Запуск

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ app: UIApplication, didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        Remind.shared.start()
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Later.task, using: .main) { t in
            Later.plan()
            var done = false
            let end = { (ok: Bool) in if !done { done = true; t.setTaskCompleted(success: ok) } }
            t.expirationHandler = { end(false) }
            Band.shared.check()
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { end(true) }
        }
        _ = Band.shared            // сразу: iOS может поднять приложение в фоне ради браслета
        return true
    }
}

enum Later {
    static let task = "app.pulse.loop.check"
    // просим iOS разбудить нас примерно через час; точное время она выбирает сама
    static func plan() {
        let r = BGAppRefreshTaskRequest(identifier: task)
        r.earliestBeginDate = Date(timeIntervalSinceNow: 3600)
        try? BGTaskScheduler.shared.submit(r)
    }
}

@objc(SceneDelegate)
final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let s = scene as? UIWindowScene else { return }
        let w = UIWindow(windowScene: s)
        w.overrideUserInterfaceStyle = .dark
        w.rootViewController = Screen()
        w.makeKeyAndVisible()
        window = w
    }
    func sceneDidBecomeActive(_ scene: UIScene) { Band.shared.background = false }
    func sceneDidEnterBackground(_ scene: UIScene) { Band.shared.background = true; Later.plan() }
}
