import Foundation
import Network
import Starscream

// Registration secrets must never follow a redirect to another endpoint.
private final class RegistrationGate: NSObject, URLSessionTaskDelegate {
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
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 12
        cfg.httpShouldSetCookies = false
        cfg.urlCache = nil
        return URLSession(configuration: cfg, delegate: RegistrationGate(), delegateQueue: .main)
    }()
    private var monitor: NWPathMonitor?
    private var pathType = ""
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
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var permitsReconnect: Bool {
        UserDefaults.standard.bool(forKey: "allowRemoteReconnectV6")
    }
    private var permitted: Bool {
        enabled && settings.run_remote && settings.remote_secure && owner?.did_start == true &&
            endpoint == settings.remote_addr
    }
    private var networkAllowed: Bool {
        if pathType == "offline" { return false }
        if settings.override_no_wifi { return true }
        return pathType != "cellular" && Const.getWiFiAddress() != nil
    }

    // Socket state, deadlines and callbacks all run on main. No view owns a retry.
    func begin(_ server: ServerDelegate) {
        DispatchQueue.main.async { [weak self, weak server] in
            guard let self = self, let server = server, server.did_start else { return }
            self.stop()
            guard self.settings.run_remote, self.settings.remote_secure else { return }
            self.enabled = true
            self.owner = server
            self.endpoint = self.settings.remote_addr
            let path = NWPathMonitor()
            self.monitor = path
            path.pathUpdateHandler = { [weak self, weak path] update in
                guard let self = self, let path = path, self.monitor === path else { return }
                let type = update.status != .satisfied ? "offline" :
                    (update.usesInterfaceType(.wifi) ? "wifi" : (update.usesInterfaceType(.cellular) ? "cellular" : "other"))
                let old = self.pathType
                self.pathType = type
                if old != type && !old.isEmpty {
                    self.resetTransport()
                    self.failures = 0
                    self.state(.Disconnected(true))
                }
                self.checkConnection()
            }
            path.start(queue: .main)
            let clock = DispatchSource.makeTimerSource(queue: .main)
            clock.schedule(deadline: .now() + 4, repeating: 4)
            clock.setEventHandler { [weak self] in self?.checkConnection() }
            self.timer = clock
            clock.resume()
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
        generation = UUID()
        registration?.cancel()
        registration = nil
        socket?.delegate = nil
        socket?.disconnect()
        socket = nil
        settings.remote_id = nil
        deadline = 0
        request_manager.resetRemote()
    }

    private func state(_ next: SocketState) {
        socket_state = next
        NotificationCenter.default.post(name: Notification.Name(Const.ss_changed_notification), object: next)
    }

    private func recover(_ reason: String) {
        resetTransport()
        guard permitted else { stop(); return }
        let delay = min(120.0, 5.0 * pow(2.0, Double(min(failures, 5))))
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
        guard !pathType.isEmpty, networkAllowed else {
            if socket != nil || registration != nil {
                resetTransport()
                state(.Disconnected(true))
            }
            return
        }
        switch socket_state {
        case .Connected:
            if now - lastSignal > 95 { recover("No heartbeat. Retrying.") }
            else if now - connectedAt >= 50 { failures = 0 }
        case .Connecting:
            if now >= deadline { recover("Handshake timed out. Retrying.") }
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
        state(.Connecting)
        deadline = now + 14
        let token = generation
        // A relay restart may invalidate the old registration. Always obtain a
        // fresh ID. A cancelled connection must not close a newer host session.
        let task = session.dataTask(with: addr) { [weak self] data, response, _ in
            DispatchQueue.main.async {
                guard let self = self, self.generation == token, self.permitted else { return }
                self.registration = nil
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let bytes = data, bytes.count > 0, bytes.count <= 128,
                      let id = String(data:bytes,encoding:.utf8),
                      id.range(of:"^[a-zA-Z0-9_-]+$",options:.regularExpression) != nil,
                      let addr = self.url("connect",id:id) else {
                    self.recover("Registration failed. Retrying.")
                    return
                }
                self.settings.remote_id = id
                var req = URLRequest(url:addr)
                req.timeoutInterval = 8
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
            lastSignal = now
            owner?.last_remote_error = nil
            state(.Connected)
        case .disconnected(_, _), .cancelled, .error(_), .reconnectSuggested(true):
            recover("Remote connection lost. Retrying.")
        case .text(let string):
            guard case .Connected = socket_state else { return }
            lastSignal = now
            if !manage(string) { request_manager.handleString(string) }
        case .ping(_), .pong(_):
            lastSignal = now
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
            let plugin = now - pluginAt > 90 ? "unknown" : (pluginOK ? "connected" : "disconnected")
            let status: [String:Any] = ["health":6, "plugin":plugin, "canReconnect":permitsReconnect]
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

    func sendNewMessage(_ msg: [String:Any]) {
        guard let group = msg["chat_identifier"] as? String, RemoteGroup.allowed(group),
              let safe = RemoteMedia.outgoing(msg, group:group) else { return }
        self.sendData(data:SocketMessage.newMessage(safe).json())
    }

    func sendData(data: Any) {
        guard permitted, case .Connected = socket_state else { return }
        socket?.write(string:Const.encodeToJson(object:data,title:nil))
    }
}

enum SocketState {
    case Connected, Connecting, Disconnected(Bool), Reconnecting, FailedConnect
}
