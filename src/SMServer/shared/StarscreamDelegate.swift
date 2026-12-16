import Foundation
import Darwin
import Network
#if os(iOS)
import CoreTelephony
#endif
import Starscream

// Registration secrets must never follow a redirect to another endpoint.
private final class RegistrationGate: NSObject, URLSessionTaskDelegate {
    let waiting: (URLSessionTask) -> Void

    init(waiting: @escaping (URLSessionTask) -> Void) {
        self.waiting = waiting
        super.init()
    }

    func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        waiting(task)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

class StarscreamDelegate: NSObject, WebSocketDelegate {
    let settings = Settings.shared()
    static let sharedDelegate = StarscreamDelegate()
    private let request_manager = RequestManager.sharedManager
    private(set) var socket_state: SocketState = .Disconnected(false)
    private var socket: WebSocket?
    private weak var owner: ServerDelegate?
    private var registration: URLSessionDataTask?
    private var registrationSession: URLSession?
    private var retryConnectivity = false
    private var didWaitForConnectivity = false

    // Make the first attempt immediately. If it failed offline, give the next
    // attempt time to observe the user's network choice on a new session.
    private func makeRegistrationSession(_ token: UUID, wait: Bool) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = wait ? 45 : 12
        cfg.waitsForConnectivity = wait
        cfg.allowsCellularAccess = settings.override_no_wifi
        cfg.httpShouldSetCookies = false
        cfg.urlCache = nil
        let gate = RegistrationGate { [weak self] task in
            guard let self = self, self.generation == token, self.permitted,
                  self.registration === task, self.socket == nil else { return }
            self.didWaitForConnectivity = true
            self.owner?.last_remote_error = self.waitingMessage()
            self.state(.Connecting)
        }
        return URLSession(configuration: cfg, delegate: gate, delegateQueue: .main)
    }

    private func waitingMessage() -> String {
        if let path = monitor?.currentPath, path.status == .unsatisfied {
            switch path.unsatisfiedReason {
            case .wifiDenied: return "iOS denies Wi-Fi access. Waiting for permission."
            case .cellularDenied: return "Cellular access denied. Waiting for Wi-Fi."
            case .localNetworkDenied: return "Local network access denied. Check the server address."
            default: break
            }
        }
        return "Waiting for a usable network. Registration will resume automatically."
    }
    private var monitor: NWPathMonitor?
    private var pathType = ""
    private var lastWirelessCheck: TimeInterval = -100
    #if os(iOS)
    private var cellularPolicy: CTCellularData?
    private var cellularLimited: Bool?
    #endif

    private func observeWirelessPolicy() {
        #if os(iOS)
        guard settings.override_no_wifi, cellularPolicy == nil else { return }
        let policy = CTCellularData()
        cellularPolicy = policy
        policy.cellularDataRestrictionDidUpdateNotifier = { [weak self, weak policy] value in
            DispatchQueue.main.async {
                guard let self = self, let policy = policy, self.cellularPolicy === policy, self.permitted else { return }
                let previous = self.cellularLimited
                switch value {
                case .restricted: self.cellularLimited = true
                case .notRestricted: self.cellularLimited = false
                default: self.cellularLimited = nil
                }
                if previous == true && self.cellularLimited == false {
                    self.wirelessSettingsChanged()
                }
            }
        }
        #endif
    }

    private func wirelessError() -> String {
        if let path = monitor?.currentPath, path.status == .unsatisfied {
            switch path.unsatisfiedReason {
            case .wifiDenied:
                return "Wi-Fi denied by iOS (-1009). Review Wireless Data for SMServer in Settings."
            case .cellularDenied:
                return "Cellular denied by iOS (-1009). Check Settings or connect to Wi-Fi."
            case .localNetworkDenied:
                return "Local network denied by iOS (-1009). Check the server address and local network access."
            default: break
            }
        }
        #if os(iOS)
        if cellularLimited == true && Const.getWiFiAddress() == nil {
            return "Cellular data restricted (-1009). Review Settings or connect to Wi-Fi."
        }
        #endif
        return "Network unavailable (-1009). Check wireless data for SMServer in iOS Settings."
    }

    // Preserve HTTP backoff, in-flight registrations, live sessions and manual Stop.
    func wirelessSettingsChanged() {
        guard owner?.last_remote_error?.contains("(-1009)") == true else { return }
        _ = checkWirelessNow()
    }

    func checkWirelessNow() -> String {
        guard permitted else { return "Start the server with secure remote access enabled first." }
        if registration != nil && didWaitForConnectivity {
            return waitingMessage()
        }
        guard registration == nil, socket == nil else { return "Remote connection active or in progress." }
        guard networkAllowed else { return "Waiting for Wi-Fi. The app is set to Wi-Fi only." }
        observeWirelessPolicy()
        guard now - lastWirelessCheck >= 5 else { return "Check already requested. See Home for the result." }
        if owner?.last_remote_error?.contains("(-1009)") == true {
            lastWirelessCheck = now
            deadline = 0
        } else if deadline > now {
            return "A retry is already scheduled. See Home for details."
        }
        checkConnection()
        return "Check requested. See Home for the connection status."
    }
    private var timer: DispatchSourceTimer?
    private var generation = UUID()
    private var endpoint = ""
    private var enabled = false
    private var failures = 0
    private var deadline: TimeInterval = 0
    private var lastSignal: TimeInterval = 0
    private var connectedAt: TimeInterval = 0
    private var lastRequest: TimeInterval = -100
    private var pluginAt: TimeInterval = -100
    private var pluginOK = false
    // Include device sleep in the age of the transport and retry deadlines.
    private var now: TimeInterval { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000 }
    private var resumeProbe: Data?
    private var probeDue: TimeInterval = 0
    private var lastResume: TimeInterval = -10
    private var lastHealthCommand: TimeInterval = 0
    var checkingRemote: Bool { resumeProbe != nil }

    func verifyRemoteOnResume() {
        guard permitted, networkAllowed else { return }
        guard case .Connected = socket_state, let current = socket else {
            checkConnection()
            return
        }
        guard !checkingRemote, now - lastResume >= 5 else { return }
        lastResume = now
        let challenge = Data(UUID().uuidString.utf8)
        resumeProbe = challenge
        probeDue = now + 8
        // Only change presentation. A real packet may arrive while the probe is pending.
        NotificationCenter.default.post(name: Notification.Name(Const.ss_changed_notification),
                                        object: SocketState.Reconnecting)
        current.write(ping: challenge)
        let token = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self = self, self.generation == token, self.resumeProbe == challenge else { return }
            self.checkConnection()
        }
    }
    private var permitsReconnect: Bool {
        UserDefaults.standard.bool(forKey: "allowRemoteReconnectV6")
    }
    private var permitted: Bool {
        enabled && settings.run_remote && settings.remote_secure && owner?.did_start == true &&
            endpoint == settings.remote_addr
    }
    private var networkAllowed: Bool {
        // NWPathMonitor is a hint, not an authorization check. On startup it
        // may report an unsatisfied path until an actual request is made.
        if settings.override_no_wifi { return true }
        if pathType == "cellular" { return false }
        return pathType == "wifi" || Const.getWiFiAddress() != nil
    }

    // Socket state, deadlines and callbacks all run on main. No view owns a retry.
    func begin(_ server: ServerDelegate) {
        DispatchQueue.main.async { [weak self, weak server] in
            guard let self = self, let server = server, server.did_start else { return }
            self.stop()
            guard self.settings.run_remote else { return }
            self.owner = server
            guard self.settings.remote_secure else {
                server.last_remote_error = "Enable Connect securely for remote access."
                self.state(.Disconnected(false))
                return
            }
            self.enabled = true
            self.endpoint = self.settings.remote_addr
            self.observeWirelessPolicy()
            let path = NWPathMonitor()
            self.monitor = path
            path.pathUpdateHandler = { [weak self, weak path] update in
                guard let self = self, let path = path, self.monitor === path else { return }
                let type = update.status != .satisfied ? "offline" :
                    (update.usesInterfaceType(.wifi) ? "wifi" : (update.usesInterfaceType(.cellular) ? "cellular" : "other"))
                let old = self.pathType
                self.pathType = type
                if old == "offline" && type != "offline" {
                    self.verifyRemoteOnResume()
                }
                if old != type && type != "offline" {
                    // A fresh route can wake a waiting retry. Only reset a
                    // live transport on a confirmed change of interface.
                    if !old.isEmpty && old != "offline" {
                        self.resetTransport()
                        self.state(.Disconnected(true))
                    }
                    if self.socket == nil && self.registration == nil {
                        self.failures = 0
                        self.deadline = 0
                    }
                }
                self.checkConnection()
            }
            path.start(queue: .main)
            let clock = DispatchSource.makeTimerSource(queue: .main)
            clock.schedule(deadline: .now() + 4, repeating: 4)
            clock.setEventHandler { [weak self] in self?.checkConnection() }
            self.timer = clock
            clock.resume()
            self.checkConnection()
        }
    }

    func notePlugin(_ ok: Bool) {
        pluginOK = ok
        pluginAt = now
    }

    func disconnect() {
        if Thread.isMainThread { stop() }
        else { DispatchQueue.main.async { [weak self] in self?.stop() } }
    }

    private func stop() {
        enabled = false
        retryConnectivity = false
        lastWirelessCheck = -100
        #if os(iOS)
        cellularPolicy?.cellularDataRestrictionDidUpdateNotifier = nil
        cellularPolicy = nil
        cellularLimited = nil
        #endif
        timer?.cancel()
        timer = nil
        monitor?.cancel()
        monitor = nil
        pathType = ""
        resetTransport()
        failures = 0
        owner?.last_remote_error = nil
        owner = nil
        state(.Disconnected(false))
    }

    private func resetTransport() {
        resumeProbe = nil
        lastResume = -10
        lastHealthCommand = 0
        generation = UUID()
        registration?.cancel()
        registration = nil
        registrationSession?.invalidateAndCancel()
        registrationSession = nil
        didWaitForConnectivity = false
        socket?.delegate = nil
        socket?.disconnect()
        socket = nil
        settings.remote_id = nil
        deadline = 0
        clearGroups()
        request_manager.resetRemote()
    }

    private func state(_ next: SocketState) {
        socket_state = next
        NotificationCenter.default.post(name: Notification.Name(Const.ss_changed_notification), object: next)
    }

    private func recover(_ reason: String) {
        resetTransport()
        guard permitted else { stop(); return }
        let ceiling = retryConnectivity ? 30.0 : 120.0
        let delay = min(ceiling, 5.0 * pow(2.0, Double(min(failures, 5))))
        failures = min(20, failures + 1)
        owner?.last_remote_error = reason
        deadline = now + delay
        state(.Disconnected(true))
        let token = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, self.generation == token else { return }
            self.checkConnection()
        }
    }

    func checkConnection() {
        guard enabled else { return }
        guard permitted else { stop(); return }
        guard networkAllowed else {
            if socket != nil || registration != nil { resetTransport() }
            let reason = "Waiting for Wi-Fi. Check Allow operation off Wi-Fi."
            if owner?.last_remote_error != reason {
                owner?.last_remote_error = reason
                state(.Disconnected(true))
            }
            return
        }
        switch socket_state {
        case .Connected:
            if checkingRemote && now >= probeDue {
                recover("Remote check timed out. Retrying.")
            } else if now - lastSignal > 65 || now - lastHealthCommand > 80 {
                recover("No recent server heartbeat. Retrying.")
            }
            else if now - connectedAt >= 50 { failures = 0 }
        case .Connecting:
            if now >= deadline {
                if registration != nil {
                    recover("Registration timed out. Retrying.")
                } else {
                    recover("Handshake timed out. Retrying.")
                }
            }
        default:
            if now >= deadline { register() }
        }
    }

    private func url(_ suffix: String, id: String? = nil) -> URL? {
        guard var u = URLComponents(string: "https://" + endpoint),
              u.host != nil, u.user == nil, u.password == nil, u.fragment == nil, u.query == nil else { return nil }
        let base = u.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        u.path = "/" + (base.isEmpty ? "" : base + "/") + suffix
        var q = [URLQueryItem(name:"key",value:settings.password)]
        if let id = id {
            u.scheme = "wss"
            q += [URLQueryItem(name:"id",value:id), URLQueryItem(name:"sock_type",value:"host")]
        } else {
            q += [URLQueryItem(name:"host_key",value:settings.password), URLQueryItem(name:"reg_type",value:"hostclient")]
        }
        u.queryItems = q
        u.percentEncodedQuery = u.percentEncodedQuery?.replacingOccurrences(of:"+",with:"%2B")
        return u.url
    }

    private func register() {
        guard registration == nil, socket == nil, permitted else { return }
        guard let addr = url("register") else { recover("Check remote address."); return }
        let wait = retryConnectivity
        let token = generation
        let session = makeRegistrationSession(token, wait: wait)
        registrationSession = session
        didWaitForConnectivity = false
        owner?.last_remote_error = nil
        state(.Connecting)
        deadline = now + (wait ? 50 : 14)
        // A relay restart may invalidate the old registration. Always obtain a
        // fresh ID. A cancelled connection must not close a newer host session.
        var request = URLRequest(url: addr)
        request.allowsCellularAccess = settings.override_no_wifi
        let task = session.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self = self, self.generation == token, self.permitted else { return }
                let waited = self.didWaitForConnectivity
                self.registration = nil
                self.registrationSession?.finishTasksAndInvalidate()
                self.registrationSession = nil
                self.didWaitForConnectivity = false
                guard self.networkAllowed else { self.checkConnection(); return }
                self.retryConnectivity = false
                // Codes only. An error description may contain the authenticated URL.
                if let failure = error as NSError? {
                    if failure.domain == NSURLErrorDomain && failure.code == -1009 {
                        self.retryConnectivity = true
                        self.recover(self.wirelessError())
                    } else if waited && failure.domain == NSURLErrorDomain && failure.code == NSURLErrorTimedOut {
                        self.retryConnectivity = true
                        self.recover("Network wait expired. Retrying.")
                    } else {
                        self.recover("Registration failed (\(failure.code)). Retrying.")
                    }
                    return
                }
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                    self.recover("Registration failed (HTTP \(code)). Retrying.")
                    return
                }
                guard let bytes = data, bytes.count > 0, bytes.count <= 128,
                      let id = String(data:bytes,encoding:.utf8),
                      id.range(of:"^[a-zA-Z0-9_-]+$",options:.regularExpression) != nil,
                      let addr = self.url("connect",id:id) else {
                    self.recover("Registration failed. Retrying.")
                    return
                }
                self.owner?.last_remote_error = nil
                self.settings.remote_id = id
                var req = URLRequest(url:addr)
                req.timeoutInterval = 8
                req.allowsCellularAccess = self.settings.override_no_wifi
                let ws = WebSocket(request:req,certPinner:FoundationSecurity(allowSelfSigned:false))
                self.socket = ws
                ws.callbackQueue = .main
                ws.respondToPingWithPong = true
                ws.delegate = self
                self.deadline = self.now + 12
                ws.connect()
            }
        }
        registration = task
        task.resume()
    }

    func didReceive(event: WebSocketEvent, client: WebSocket) {
        guard client === socket else { return }
        guard permitted else { stop(); return }
        switch event {
        case .connected(_):
            connectedAt = now
            lastHealthCommand = now
            lastSignal = now
            owner?.last_remote_error = nil
            state(.Connected)
        case .disconnected(_, _), .cancelled, .error(_), .reconnectSuggested(true):
            recover("Remote connection lost. Retrying.")
        case .text(let string):
            guard case .Connected = socket_state else { return }
            lastSignal = now
            if !manage(string) && !handleGroupControl(string) { request_manager.handleString(string) }
        case .ping(_):
            lastSignal = now
        case .pong(let data):
            lastSignal = now
            if let challenge = resumeProbe, data == challenge {
                resumeProbe = nil
                state(.Connected)
            }
        default: break
        }
    }

    // No shell, app launch, settings changes, history, or arbitrary URL requests.
    private func manage(_ text: String) -> Bool {
        guard text.utf8.count <= 512, let packet = Const.jsonToDict(string:text),
              let command = packet["command"] as? String, command == "reconnect-remote" || command == "ping",
              let id = packet["id"] as? String, id.utf8.count == 32,
              id.range(of:"^[0-9a-f]{32}$",options:.regularExpression) != nil,
              let params = packet["params"] as? [String:Any],
              params.count == 1, params["health"] as? Int == 6 else { return false }
        if command == "ping" {
            lastHealthCommand = now
            let plugin = now - pluginAt > 90 ? "unknown" : (pluginOK ? "connected" : "disconnected")
            let status: [String:Any] = ["health":6, "plugin":plugin, "canReconnect":permitsReconnect,"groupDiscovery":7,"autoGroups":TrustedGroups.enabled]
            sendData(data:["command":"pong","id":id,"data":status])
            return true
        }
        let ok = permitsReconnect && now - lastRequest >= 60
        sendData(data:["command":"reconnect-ack","id":id,"data":["accepted":ok]])
        if ok {
            lastRequest = now
            let token = generation
            DispatchQueue.main.asyncAfter(deadline:.now()+0.5) { [weak self] in
                guard let self = self, self.generation == token, self.permitted, self.permitsReconnect else { return }
                self.resetTransport()
                self.failures = 0
                self.state(.Reconnecting)
                self.checkConnection()
            }
        }
        return true
    }

    func sendBattery() {}
    func sendTyping(_ chat: String, typing: Bool) {}

private struct Invitation {
        let id: String
        let roster: [String]
        var events: [[String:Any]]
    }
    private var invitations = [String:Invitation]()
    private var offeredSession = false
    private var knownGroups = Set<String>()
    private var typing = [String:String]()
    private var recent = [String:(String,TimeInterval)]()
    private var remembered: Set<String> {
        let saved = UserDefaults.standard.string(forKey:"enrolledGroupsV7") ?? ""
        return RemoteGroup.selection(saved)
    }

    private func stopTyping(_ group: String) {
        if typing.removeValue(forKey:group) != nil {
            ServerDelegate.sender.sendTyping(false, forChat:group)
        }
    }
    private func clearGroups() {
        for group in Array(typing.keys) { stopTyping(group) }
        invitations.removeAll()
        offeredSession = false
        knownGroups.removeAll()
        recent.removeAll()
        TrustedGroups.reset()
    }
    private func handleGroupControl(_ text: String) -> Bool {
        guard text.utf8.count <= 1024, let object = Const.jsonToDict(string:text),
              let command = object["command"] as? String,
              let params = object["params"] as? [String:Any] else { return false }
        if command == "group-mode" {
            offeredSession = params["version"] as? Int == 7
            if offeredSession && TrustedGroups.enabled {
                for group in remembered where !RemoteGroup.manual(group) {
                    guard let ids = TrustedGroups.roster(group) else { continue }
                    offerGroup(group,ids:ids,events:[])
                }
            }
            return true
        }
        guard let group = params["conversation"] as? String, RemoteGroup.validID(group) else { return false }
        if command == "group-accepted" {
            guard offeredSession, let offer = invitations[group], object["id"] as? String == offer.id else { return true }
            invitations.removeValue(forKey:group)
            guard params["allowed"] as? Bool == true, TrustedGroups.roster(group) == offer.roster else {
                TrustedGroups.reset(group)
                return true
            }
            TrustedGroups.allow(group,roster:offer.roster)
            let keep = remembered.union([group])
            if keep.count <= RemoteGroup.maxGroups {
                UserDefaults.standard.set(keep.sorted().joined(separator:","), forKey:"enrolledGroupsV7")
            }
            for event in offer.events { forward(event, group:group) }
            return true
        }
        if command == "group-typing" {
            guard offeredSession, let guid = params["guid"] as? String, UUID(uuidString:guid) != nil,
                  let active = params["active"] as? Bool else { return true }
            if !active {
                if typing[group] == guid { stopTyping(group) }
                return true
            }
            guard settings.send_typing, let origin = recent[guid],
                  origin.0 == group, now - origin.1 < 120, RemoteGroup.allowed(group),
                  TrustedGroups.roster(group,requireTrust:false) != nil else { return true }
            recent.removeValue(forKey:guid)
            typing[group] = guid
            ServerDelegate.sender.sendTyping(true,forChat:group)
            DispatchQueue.main.asyncAfter(deadline:.now()+8) { [weak self] in
                if self?.typing[group] == guid { self?.stopTyping(group) }
            }
            return true
        }
        if command == "get-name", offeredSession, TrustedGroups.enabled,
           !RemoteGroup.manual(group), let query = object["id"] as? String {
            guard knownGroups.contains(group) || remembered.contains(group), query.utf8.count == 32 else { return true }
            let ids = TrustedGroups.roster(group) ?? []
            if ids.isEmpty { TrustedGroups.reset(group); stopTyping(group) }
            let data: [String:Any] = ["chat_identifier":group,"is_group":true,
                "members":ids.map { ["chat_identifier":$0] },"group_protocol":2,"auto_protocol":7]
            sendData(data:["command":"get-name","id":query,"data":data,"last":true])
            return true
        }
        return false
    }

    private func forward(_ msg: [String:Any], group:String) {
        guard RemoteGroup.allowed(group), let safe=RemoteMedia.outgoing(msg,group:group) else { return }
        if safe["is_from_me"] as? Bool == false, let guid=safe["guid"] as? String {
            let t = now
            recent = recent.filter { t - $0.value.1 < 120 }
            if recent.count < 256 { recent[guid] = (group,t) }
        }
        sendData(data:SocketMessage.newMessage(safe).json())
    }

    func sendNewMessage(_ msg: [String:Any]) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.sendNewMessage(msg) }
            return
        }
        guard permitted, case .Connected = socket_state,
              let group = msg["chat_identifier"] as? String, RemoteGroup.validID(group),
              msg["is_group"] as? Bool == true, msg["imessage"] as? Bool == true else { return }
        if RemoteGroup.manual(group) { forward(msg,group:group); return }
        guard offeredSession, TrustedGroups.enabled else { return }
        guard let ids = TrustedGroups.roster(group) else {
            invitations.removeValue(forKey:group)
            TrustedGroups.reset(group)
            stopTyping(group)
            return
        }
        if TrustedGroups.valid(group,ids) {
            if msg["is_from_me"] as? Bool == true { forward(msg,group:group); return }
        } else { TrustedGroups.reset(group) }
        if (msg["group_action_type"] as? Int ?? 0) != 0 {
            if invitations[group] == nil { offerGroup(group,ids:ids,events:[]) }
            return
        }
        // Hold only eligible new text in memory. No history replay or attachment opt-in.
        guard msg["is_from_me"] as? Bool == false, let safe = RemoteGroup.message(msg,inGroup:group),
              let who = safe["id"] as? String, let address = TrustedGroups.address(who),
              ids.contains(address), (safe["date_edited"] as? Int ?? 0) == 0,
              (safe["date_retracted"] as? Int ?? 0) == 0 else { return }
        if var offer = invitations[group], offer.roster == ids {
            if offer.events.count < 20 { offer.events.append(safe); invitations[group] = offer }
            return
        }
        offerGroup(group,ids:ids,events:[safe])
    }
    private func offerGroup(_ group:String, ids:[String], events:[[String:Any]]) {
        guard invitations.count < 20, knownGroups.contains(group) || knownGroups.count < 20 else { return }
        let id = UUID().uuidString.lowercased()
        knownGroups.insert(group)
        invitations[group] = Invitation(id:id,roster:ids,events:events)
        sendData(data:["command":"group-offer","id":id,"data":["conversation":group,"version":7] as [String:Any]])
        DispatchQueue.main.asyncAfter(deadline:.now()+45) { [weak self] in
            if self?.invitations[group]?.id == id { self?.invitations.removeValue(forKey:group) }
        }
    }

    func sendData(data: Any) {
        guard permitted, case .Connected = socket_state else { return }
        socket?.write(string:Const.encodeToJson(object:data,title:nil))
    }
}

enum SocketState {
    case Connected, Connecting, Disconnected(Bool), Reconnecting, FailedConnect
}
