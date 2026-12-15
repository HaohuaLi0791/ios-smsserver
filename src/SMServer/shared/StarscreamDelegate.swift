import Foundation

import Starscream

class StarscreamDelegate : NSObject, WebSocketDelegate {
	let settings = Settings.shared()
	var socket: WebSocket? = nil
	var socket_state: SocketState = SocketState.Disconnected(false)
	var request_manager = RequestManager.sharedManager
	static let sharedDelegate = StarscreamDelegate()

	private(set) var registrationIssue: String?
	func registerAndConnect() -> Bool {
		registrationIssue = nil
        guard settings.remote_secure else {
            registrationIssue = "Enable Connect securely for remote groups."
            return false
        }
		guard let id = (settings.remote_id ?? getID()) else {
			return false
		}


		settings.remote_id = id
		let url_encoded = settings.password.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) ?? settings.password

		guard let conn_str = URL(string: "wss://\(settings.remote_addr)/connect?id=\(id)&key=\(url_encoded)&sock_type=host") else {
			return false
		}
		var req = URLRequest(url: conn_str)
		req.timeoutInterval = 5

		let pinner = FoundationSecurity(allowSelfSigned: false)

		socket?.delegate = nil
		socket?.disconnect()
		socket = WebSocket(request: req, certPinner: pinner)
		socket?.respondToPingWithPong = true
		socket?.delegate = self

		setSocketState(new_state: .Connecting)
        lastSignal = Date()
        socket?.connect()
        let attempt = socket
        DispatchQueue.main.asyncAfter(deadline: .now()+12) { [weak self, weak attempt] in
            guard let self = self, let attempt = attempt, self.socket === attempt else { return }
            if case .Connecting = self.socket_state { self.socketDisconnected() }
        }

		return true
	}

	func disconnect() {
		// need to set disconnected state before actually disconnecting
		// or else it'll think we accidentally disconnected and will try to reconnect
		setSocketState(new_state: .Disconnected(false))

		socket?.delegate = nil
        socket?.disconnect()
        socket = nil
        if settings.remote_secure { _ = self.deregister() }

		settings.remote_id = nil
	}

	func getID() -> String? {
		let url_encoded = settings.password.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) ?? settings.password

		let id_req = settings.remote_id != nil ? "&id_req=\(settings.remote_id ?? "")" : ""

		guard let url = URL(string: "http\(settings.remote_secure ? "s" : "")://\(settings.remote_addr)/register?key=\(url_encoded)&host_key=\(url_encoded)&reg_type=hostclient\(id_req)") else {
			Const.log("Error: You have characters in your remote address which should not be in URLs. Please remove them")

			return nil
		}
		var ret_str: String? = nil

		let group = DispatchGroup()
		group.enter()


		self.getURLSessionAndRequest(url, completion: { data, response, error in
			defer { group.leave() }
			if let error = error as NSError? {
				self.registrationIssue = error.domain == NSURLErrorDomain && error.code == -1009
					? "Network unavailable (-1009). Check the data permissions for SMServer in iOS Settings."
					: "Remote registration failed (\(error.code))."
				return
			}
			guard let http = response as? HTTPURLResponse else { return }
			guard (200..<300).contains(http.statusCode) else {
				self.registrationIssue = "Remote registration failed (HTTP \(http.statusCode))."
				return
			}
			if let data = data, let id = String(data: data, encoding: .utf8), !id.isEmpty {
				ret_str = id
			}
		})
		group.wait()
		return ret_str
	}

	func deregister() -> Bool {
		var succeeded = true

		guard let id = settings.remote_id, id.count > 0 else {
			// still return true 'cause we didn't even have to deregister
			return true
		}

		let url_encoded = settings.password.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) ?? settings.password
		guard let url = URL(string: "http\(settings.remote_secure ? "s" : "")://\(settings.remote_addr)/remove?id=\(id)&key=\(url_encoded)&host_key=\(url_encoded)") else {
			Const.log("Error: You have characters in your remote address which should not be in URLs. Please remove them")

			return false
		}

		let group = DispatchGroup()
		group.enter()


		self.getURLSessionAndRequest(url, completion: {(data, _, error) in
			if error != nil {
				succeeded = false
			}

			group.leave()
		})

		group.wait()
		return succeeded
	}

	func getURLSessionAndRequest(_ url: URL, completion: @escaping (_: Data?, _: URLResponse?, _: Error?) -> Void) {
		var request = URLRequest(url: url)
		request.httpMethod = "GET"

		let config = URLSessionConfiguration.default
		config.timeoutIntervalForRequest = 10
		config.timeoutIntervalForResource = 10

		let urlSession = URLSession(configuration: config)
        let task = urlSession.dataTask(with: request, completionHandler: completion)
		task.resume()
	}

	private(set) var lastSignal = Date()
    func didReceive(event: WebSocketEvent, client: WebSocket) {
        guard client === socket else { return }
        lastSignal = Date()
		switch event {
			case .connected(_):
                request_manager.resetRemote()
				setSocketState(new_state: .Connected)
			case .disconnected(_, _), .cancelled, .error(_), .reconnectSuggested(true):
				socketDisconnected()
			case .text(let string):
				request_manager.handleString(string)
			default:
				break
		}
	}

	func socketDisconnected() {
        socket?.delegate = nil
        socket?.disconnect()
        socket = nil
        switch socket_state {
			case .Disconnected(_):
				break
			default:
				setSocketState(new_state: .Disconnected(true))
		}
	}

	func setSocketState(new_state: SocketState) {
		socket_state = new_state
		NotificationCenter.default.post(name: Notification.Name(Const.ss_changed_notification), object: new_state)
	}

	func sendBattery() {}
    func sendTyping(_ chat: String, typing: Bool) {}

    func sendNewMessage(_ msg: [String:Any]) {
		guard let group = msg["chat_identifier"] as? String, RemoteGroup.allowed(group), let safe = RemoteGroup.message(msg, inGroup:group) else { return }
        let new_msg = SocketMessage.newMessage(safe)
		self.sendData(data: new_msg.json())
	}

	func sendData(data: Any) {
        guard settings.remote_secure, settings.run_remote, case .Connected = socket_state else { return }
		let json = Const.encodeToJson(object: data, title: nil)
		socket?.write(string: json)
	}
}

enum SocketState {
	case Connected, Connecting, Disconnected(Bool), Reconnecting, FailedConnect
}
