import Foundation
import ImageIO
import CryptoKit

// In-memory index sent by the paired TLS relay. A local opt-in remains mandatory.
// No account identifiers or chat content are sent to ask for the index.
enum GroupDirectory {
    static var enabled: Bool {
        UserDefaults.standard.bool(forKey: "useGroupDirectoryV8")
    }
    private static let lock = NSLock()
    struct Limits {
        var text = 1050
        var age = 120
        var members = 32
    }
    private static var current: (String, Set<String>, Set<String>, Set<String>, Bool, Limits)?
    static var limits: Limits {
        guard enabled else { return Limits() }
        lock.lock(); defer { lock.unlock() }
        return current?.5 ?? Limits()
    }
    static func clear() {
        lock.lock(); current = nil; lock.unlock()
    }
    static func replace(_ p: [String:Any]) -> Bool {
        clear()
        guard let salt = p["salt"] as? String,
              let staff = p["staff"] as? [String],
              let quiet = p["quiet"] as? [String],
              let removed = p["removed"] as? [String],
              staff.count + quiet.count + removed.count <= 512 else { return false }
        let values = staff + quiet + removed
        guard Set(values).count == values.count,
              ([salt] + values).allSatisfy({ s in s.utf8.count == 64 && s.allSatisfy { "0123456789abcdef".contains($0) } }) else { return false }
        lock.lock()
        // The relay only enables this after it can bind each sender separately.
        let multiple = (p["memberScope"] as? String) == "per-member-v1"
        var rules = Limits()
        if let v = p["limits"] as? [String:Any], (v["schema"] as? String) == "bounded-v1" {
            if let n = v["textUTF16"] as? Int, (1...6000).contains(n) { rules.text = n }
            if let n = v["ageSeconds"] as? Int, (30...300).contains(n) { rules.age = n }
            if let n = v["members"] as? Int, (2...128).contains(n) { rules.members = n }
        }
        current = (salt, Set(staff), Set(quiet), Set(removed), multiple, rules)
        lock.unlock()
        return true
    }
    static func permits(_ ids: Set<String>, local: Set<String>) -> Bool {
        if !enabled { return !ids.isDisjoint(with: local) && ids.subtracting(local).count == 1 }
        lock.lock(); let table = current; lock.unlock()
        guard let (salt, staff, quiet, removed, multiple, limits) = table, ids.count <= limits.members else { return false }
        var hosts = 0, clients = 0, observers = 0
        for id in ids {
            let bytes = Data((salt + "|" + id).utf8)
            let key = CryptoKit.SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            if removed.contains(key) { clients += 1 }
            else if quiet.contains(key) { observers += 1 }
            else if local.contains(id) || staff.contains(key) { hosts += 1 }
            else { clients += 1 }
        }
        guard hosts > 0 else { return false }
        if multiple && clients > 0 { return true }
        return clients == 1 || (clients == 0 && observers == 1)
    }
}



// Remote operations are scoped locally, independent of what a relay requests.
enum RemoteGroup {
    static func validID(_ s: String) -> Bool {
        s.range(of: #"^chat[0-9]{16,20}$"#, options: .regularExpression) != nil
    }
    static let maxGroups = 512
    static func selection(_ raw: String) -> Set<String> {
        let entries = raw.split(separator: ",").map(String.init)
        guard entries.count <= maxGroups, entries.allSatisfy({ validID($0) }) else { return [] }
        return Set(entries)
    }
    static func allowed(_ id:String) -> Bool {
        if !TrustedGroups.enabled { return manual(id) }
        guard let members = TrustedGroups.roster(id) else { return false }
        return manual(id) || TrustedGroups.valid(id,members)
    }
    static func manual(_ id: String) -> Bool {
        let raw = UserDefaults.standard.string(forKey: "remoteAllowedGroupsV3") ?? ""
        return validID(id) && selection(raw).contains(id)
    }
    static func message(_ m: [String:Any], inGroup group: String) -> [String:Any]? {
        guard m["chat_identifier"] as? String == group, m["is_group"] as? Bool == true,
              m["imessage"] as? Bool == true, let mine = m["is_from_me"] as? Bool,
              let guid = m["guid"] as? String, UUID(uuidString: guid) != nil,
              let timestamp = m["date_unix"] as? Double, abs(Date().timeIntervalSince1970 - timestamp) < TimeInterval(GroupDirectory.limits.age),
              (m["item_type"] as? Int ?? 0)==0, (m["group_action_type"] as? Int ?? 0)==0,
              (m["associated_message_type"] as? Int ?? 0)==0 else { return nil }
        let files = m["attachments"] as? [[String:Any]] ?? []
        let balloon = m["balloon_bundle_id"] as? String ?? ""
        if !mine {
            guard balloon.isEmpty, files.isEmpty, m["cache_has_attachments"] as? Bool != true,
                let text = m["text"] as? String, !text.isEmpty, text.utf16.count <= GroupDirectory.limits.text else { return nil }
        }
        var result = m.filter { ["chat_identifier","guid","date_unix","is_group","imessage","is_from_me",
             "text","thread_originator_guid","cache_has_attachments","date_edited","date_retracted"].contains($0.key) }
        if !mine { result["id"] = m["id"] }
        if !balloon.isEmpty { result["balloon_bundle_id"] = balloon }
        if mine && !files.isEmpty {
            result["attachments"] = files.map { a in
                ["filename": ((a["filename"] as? String ?? "") as NSString).lastPathComponent,
                 "mime_type": a["mime_type"] as? String ?? ""]
            }
        }
        return result
    }
}


// Group discovery requires local opt-in AND a separate positive relay decision.
// No contacts, display names, body text or attachments in a discovery offer.
enum TrustedGroups {
    static var enabled: Bool { UserDefaults.standard.bool(forKey:"autoGroupsV7") }
    static func address(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        guard value.utf8.count <= 254,
              value.range(of:#"^(?:\+[1-9][0-9]{6,14}|[^\s,@]+@[^\s,@]+\.[^\s,@]+)$"#,options:.regularExpression) != nil else { return nil }
        return value
    }
    static func parse(_ input: String) -> Set<String> {
        let entries = input.components(separatedBy:",")
        let addresses = entries.compactMap { address($0) }
        guard entries.count <= 32, addresses.count == entries.count else { return [] }
        return Set(addresses)
    }
    static var trusted: Set<String> {
        parse(UserDefaults.standard.string(forKey:"trustedAddressesV7") ?? "")
    }
    static func roster(_ group: String, requireTrust: Bool = true) -> [String]? {
        guard RemoteGroup.validID(group) else { return nil }
        let local = trusted
        if requireTrust && (!enabled || local.isEmpty) { return nil }
        let chat = ChatDelegate.shared()
        var db = chat.createConnection()
        guard db != nil else { return nil }
        defer { chat.closeDatabase(&db) }
        // Never mix handles from SMS and iMessage siblings of the same group.
        let rows = chat.selectFromSql(db:db, columns:["c.ROWID","h.id"],
            table:"chat c JOIN chat_handle_join j ON j.chat_id=c.ROWID JOIN handle h ON h.ROWID=j.handle_id",
            condition:"WHERE c.chat_identifier=? AND c.service_name='iMessage'",args:[group],num_items:129)
        guard !rows.isEmpty, rows.count <= 128, Set(rows.compactMap { $0["c.ROWID"] }).count == 1 else { return nil }
        let ids = rows.compactMap { row in row["h.id"].flatMap { address($0) } }
        let unique = Set(ids)
        guard ids.count == rows.count, unique.count >= 2, unique.count <= GroupDirectory.limits.members,
              !requireTrust || GroupDirectory.permits(unique,local:local) else { return nil }
        return unique.sorted()
    }
    // Only acknowledged rosters can receive content or remote actions.
    private static let lock = NSLock()
    private static var grants = [String:[String]]()
    static func allow(_ group: String, roster: [String]) {
        lock.lock(); defer { lock.unlock() }
        if grants.count < RemoteGroup.maxGroups || grants[group] != nil { grants[group] = roster }
    }
    static func reset(_ group: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        if let group = group { grants.removeValue(forKey:group) } else { grants.removeAll() }
    }
    static func valid(_ group: String, _ members: [String]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return grants[group] == members
    }
}

// No remote path or history lookup. The local user opts in separately for
// each group. Only a new, eligible inbound message can create a one-use offer.
enum RemoteMedia {
    private struct Offer {
        let group, guid, kind, path: String
        let stickerRow: Int?
        let created = Date()
    }
    private static var offers = [String:Offer]()
    private static let lock = NSLock()
    private static let work = DispatchQueue(label: "remote.media.encoder")
    private static var active = 0
    private static var session = UUID()
    static func reset() {
        lock.lock(); defer { lock.unlock() }
        offers.removeAll()
        session = UUID()
    }
    private static func enabled(_ group: String) -> Bool {
        let raw = UserDefaults.standard.string(forKey:"remoteMediaGroupsV4") ?? ""
        return RemoteGroup.allowed(group) && RemoteGroup.selection(raw).contains(group)
    }

    // Native reactions carry an association. Never forward their generated quote text.
    private static func reaction(_ m: [String:Any], group: String, code: Int) -> [String:Any]? {
        let selected = UserDefaults.standard.string(forKey:"remoteReactionGroupsV5") ?? ""
        guard RemoteGroup.allowed(group), RemoteGroup.selection(selected).contains(group),
              (2000...2005).contains(code) || (3000...3005).contains(code),
              m["is_from_me"] as? Bool == false,
              let actor = m["id"] as? String, !actor.isEmpty,
              let association = m["associated_message_guid"] as? String,
              association.utf8.count <= 48, let guid = m["guid"] as? String,
              (m["date_edited"] as? Int ?? 0) == 0,
              (m["date_retracted"] as? Int ?? 0) == 0 else { return nil }
        var target = association
        var part = 0
        if association.hasPrefix("p:") {
            let parts = association.dropFirst(2).split(separator:"/",omittingEmptySubsequences:false)
            guard parts.count == 2, !parts[0].isEmpty, parts[0].count <= 4,
                  parts[0].allSatisfy({ $0.isASCII && $0.isNumber }), let index = Int(parts[0]) else { return nil }
            part = index
            target = String(parts[1])
        } else if association.hasPrefix("bp:") {
            target = String(association.dropFirst(3))
        }
        guard UUID(uuidString:target) != nil, target.lowercased() != guid.lowercased() else { return nil }
        var clean = m
        clean["associated_message_type"] = 0
        clean["text"] = " "
        guard let safe = RemoteGroup.message(clean,inGroup:group) else { return nil }
        var event = safe.filter { ["guid","id","date_unix","is_group","imessage","is_from_me","chat_identifier"].contains($0.key) }
        event["text"] = ""
        event["tapback"] = ["code":code,"target":target,"part":part] as [String:Any]
        return event
    }
    static func outgoing(_ m: [String:Any], group: String) -> [String:Any]? {
        let code = m["associated_message_type"] as? Int ?? 0
        if code != 0 && code != 1000 { return reaction(m,group:group,code:code) }
        if let text = RemoteGroup.message(m, inGroup:group) { return text }
        guard enabled(group), m["is_from_me"] as? Bool == false,
              let files = m["attachments"] as? [[String:Any]], files.count == 1,
              let path = files[0]["filename"] as? String, path.hasPrefix("Attachments/"),
              path.utf8.count < 512, !path.contains(".."), !path.contains("\\"),
              let guid = m["guid"] as? String, let actor = m["id"] as? String, !actor.isEmpty,
              (m["date_edited"] as? Int ?? 0) == 0, (m["date_retracted"] as? Int ?? 0) == 0 else { return nil }
        let mime = (files[0]["mime_type"] as? String ?? "").lowercased()
        let sticker = code == 1000 || files[0]["is_sticker"] as? String == "1"
        let ext = (path as NSString).pathExtension.lowercased()
        let kind: String
        if ["jpg","jpeg","png","heic","heif","gif","webp"].contains(ext) && (mime.isEmpty || mime.hasPrefix("image/")) {
            kind = sticker || ext == "gif" ? "sticker" : "image"
        } else if !sticker && ["caf","m4a","wav","aac","amr"].contains(ext) &&
                    (mime.isEmpty || mime.hasPrefix("audio/") || mime == "application/octet-stream") {
            kind = "audio"
        } else { return nil }
        let association = m["associated_message_type"] as? Int ?? 0
        guard association == 0 || (sticker && association == 1000),
              sticker || (m["balloon_bundle_id"] as? String ?? "").isEmpty else { return nil }
        var clean = m
        clean.removeValue(forKey:"attachments")
        clean.removeValue(forKey:"balloon_bundle_id")
        clean["cache_has_attachments"] = false
        clean["associated_message_type"] = 0
        let caption = code == 1000 ? "" : (m["text"] as? String ?? "").replacingOccurrences(of:"\u{fffc}", with:"")
        if code == 1000 { clean.removeValue(forKey:"thread_originator_guid") }
        clean["text"] = caption.isEmpty ? " " : caption
        guard var result = RemoteGroup.message(clean, inGroup:group) else { return nil }
        lock.lock(); defer { lock.unlock() }
        offers = offers.filter { Date().timeIntervalSince($0.value.created) < 100 }
        guard offers.count < 40 else { return nil }
        let ref = UUID().uuidString
        let row = sticker ? (m["ROWID"] as? Int) : nil
        offers[ref] = Offer(group:group,guid:guid,kind:kind,path:path,stickerRow:row)
        result["text"] = caption
        result["media_offer"] = ["kind":kind, "ref":ref]
        return result
    }
    private static func encode(_ item: Offer) -> Data? {
        let base = URL(fileURLWithPath:Const.attachment_address_prefix, isDirectory:true)
        let root = base.appendingPathComponent("Attachments").resolvingSymlinksInPath().path + "/"
        let file = base.appendingPathComponent(item.path).standardizedFileURL.resolvingSymlinksInPath()
        guard file.path.hasPrefix(root),
              let values = try? file.resourceValues(forKeys:[.isRegularFileKey,.fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size > 0,
              size <= (item.kind == "audio" ? 2000000 : 16000000),
              let raw = try? Data(contentsOf:file), raw.count == size else { return nil }
        if item.kind == "audio" { return raw }
        guard let src = CGImageSourceCreateWithData(raw as CFData, nil) else { return nil }
        let opts: [CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways:true,
            kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:1536]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src,0,opts as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(output,"public.jpeg" as CFString,1,nil) else { return nil }
        CGImageDestinationAddImage(dst,cg,[kCGImageDestinationLossyCompressionQuality:0.82] as CFDictionary)
        guard CGImageDestinationFinalize(dst), output.length <= 2000000 else { return nil }
        return output as Data
    }
    static func fetch(_ req: SocketMessage, group: String, params: [String:Any]) {
        guard enabled(group), let ref = params["ref"] as? String, let guid = params["guid"] as? String else { return }
        lock.lock()
        guard let item = offers[ref], item.group == group, item.guid == guid,
              Date().timeIntervalSince(item.created) < 100, active < 6 else { lock.unlock(); return }
        offers.removeValue(forKey:ref)
        active += 1
        let epoch = session
        lock.unlock()
        work.async {
            defer { lock.lock(); active -= 1; lock.unlock() }
            if item.kind == "sticker", let row = item.stickerRow,
               params["prefer_description"] as? Bool == true, enabled(group),
               let label = ChatDelegate.shared().remoteStickerDescription(row,guid:guid,group:group) {
                DispatchQueue.main.async {
                    lock.lock(); let current = session == epoch; lock.unlock()
                    guard current, enabled(group), Date().timeIntervalSince(item.created) < 100 else { return }
                    let data: [String:Any] = ["chat_identifier":group,"ref":ref,"guid":guid,
                        "kind":item.kind,"sticker_description":label]
                    RequestManager.sharedManager.sendRequestResponse(req,data:data)
                }
                return
            }
            var result: Data?
            for _ in 0..<4 {
                if !enabled(group) { return }
                if let bytes = encode(item) { result = bytes; break }
                Thread.sleep(forTimeInterval:0.4)
            }
            let bytes = result ?? Data()
            DispatchQueue.main.async {
                lock.lock(); let current = session == epoch; lock.unlock()
                guard current, enabled(group), Date().timeIntervalSince(item.created) < 100 else { return }
                let block = 96000
                let count = max(1,(bytes.count+block-1)/block)
                for i in 0..<count {
                    let piece = bytes.subdata(in:(i*block)..<min(bytes.count,(i+1)*block))
                    let data: [String:Any] = ["chat_identifier":group,"ref":ref,"guid":guid,"kind":item.kind,
                        "index":i,"count":count,"bytes":piece.base64EncodedString()]
                    RequestManager.sharedManager.sendRequestResponse(req,data:data)
                }
            }
        }
    }
}

class RequestManager {
	var pending_sends: [String: SendMessageRequest] = [String: SendMessageRequest]()
	let settings = Settings.shared()
	let chat_delegate = ChatDelegate.shared()
	static let sharedManager = RequestManager()

	func handleString(_ str: String) {

		guard let object = Const.jsonToDict(string: str) else {
			return
		}

		let request = SocketMessage(object, incoming: true)

        handleGroupRequest(request)
	}

    private struct PendingPhoto {
        let group, text, part, name: String
        let created = Date()
    }
    private var pendingRemote = [String:PendingPhoto]()
    private var submitted = [String:Date]()
    func resetRemote() { pendingRemote.removeAll(); RemoteMedia.reset() }
    private func handleGroupRequest(_ req: SocketMessage) {
        guard let id = req.id, !id.isEmpty, id.count <= 80, let p = req.data as? [String:Any],
              settings.run_remote, settings.remote_secure else { return }
        if req.command == .Ping { handlePing(req); return }
        let target: String?
        switch req.command {
        case .GetName, .GetAttachment: target = p["conversation"] as? String
        case .GetMessages: target = p["messages"] as? String
        case .SendMessage: target = p["chat"] as? String
        case .AttachmentData:
            guard let ref = p["message_id"] as? String else { return }
            target = pendingRemote[ref]?.group
        default: return
        }
        guard let group = target, RemoteGroup.allowed(group) else { return }
        switch req.command {
        case .GetAttachment:
            RemoteMedia.fetch(req,group:group,params:p)
        case .GetName:
            guard p["conversation"] as? String == group else { return }
            let details = chat_delegate.getChatDetails(group, include_pinned: false)
            guard details["chat_identifier"] as? String == group, details["is_group"] as? Bool == true,
                  let members = details["members"] as? [[String:String]], !members.isEmpty,
                  RemoteGroup.allowed(group) else { return }
            let ids = members.map { ["chat_identifier":$0["chat_identifier"] ?? ""] }
            sendRequestResponse(req, data:["chat_identifier":group,"is_group":true,"members":ids,"group_protocol":2] as [String:Any])
        case .GetMessages:
            // A bounded read of recent outgoing echoes only. No address book or private history.
            guard p["messages"] as? String == group, p["messages_from"] as? String == "1" else { return }
            let rows = chat_delegate.loadMessages(num:group, num_items:10, offset:0, from:1)
            let echoes = rows.compactMap { row -> [String:Any]? in
                guard row["is_from_me"] as? Bool == true else { return nil }
                return RemoteGroup.message(ServerDelegate.decorateMessage(row, chat:group), inGroup:group)
            }
            if RemoteGroup.allowed(group) { sendRequestResponse(req,data:echoes) }
        case .SendMessage:
            submitted = submitted.filter { Date().timeIntervalSince($0.value)<600 }
            guard submitted[id] == nil, submitted.count < 500, p["chat"] as? String == group,
                  let text = p["text"] as? String, !text.isEmpty, text.utf16.count <= 3800 else { return }
            submitted[id] = Date()
            if let files = p["attachments"] as? [[String:Any]], !files.isEmpty {
                pendingRemote = pendingRemote.filter { Date().timeIntervalSince($0.value.created)<30 }
                guard files.count == 1, files[0]["size"] as? Int == 1, pendingRemote.count < 4,
                      let part = files[0]["id"] as? String, part.count <= 80,
                      let name = files[0]["filename"] as? String,
                      name.range(of: #"^[a-zA-Z0-9_-]{1,64}\.(jpg|png)$"#, options: .regularExpression) != nil else { return }
                pendingRemote[id] = PendingPhoto(group:group,text:text,part:part,name:name)
                return
            }
            var params = ["chat":group,"text":text]
            if let target = p["reply_to_guid"] as? String {
                guard UUID(uuidString:target) != nil else { return }
                params["reply_to_guid"] = target
            }
            guard RemoteGroup.allowed(group) else { return }
            let outcome = ServerDelegate.sendText(params:params,new_files:[])
            // These explicit failures occur before dispatch. Never retry an uncertain send.
            if params["reply_to_guid"] != nil,
               ["thread_unavailable","thread_failed"].contains(outcome.reason ?? ""),
               RemoteGroup.allowed(group), let fallback = p["fallback_text"] as? String,
               !fallback.isEmpty, fallback.utf16.count <= 3800 {
                _ = ServerDelegate.sendText(params:["chat":group,"text":fallback],new_files:[])
            }
        case .AttachmentData:
            guard let key = p["message_id"] as? String, let job = pendingRemote.removeValue(forKey:key),
                  job.group == group, Date().timeIntervalSince(job.created)<30, p["index"] as? Int == 0,
                  p["attachment_id"] as? String == job.part, let raw = p["data"] as? String,
                  raw.utf8.count <= 2666668, let data = Data(base64Encoded:raw), data.count <= 2000000,
                  job.name.hasSuffix(".jpg") ? data.starts(with:[0xff,0xd8,0xff]) : data.starts(with:[137,80,78,71,13,10,26,10]) else { return }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            do {
                try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true,attributes:nil)
                defer { try? FileManager.default.removeItem(at:dir) }
                let file = dir.appendingPathComponent(job.name)
                try data.write(to:file,options:.atomic)
                guard RemoteGroup.allowed(group) else { return }
                _ = ServerDelegate.sendText(params:["chat":group,"text":job.text],new_files:[file.path])
            } catch { return }
        default: return
        }
    }

	func handleRequest(_ msg: SocketMessage) {
		DispatchQueue.main.async {
			switch msg.command {
				case .GetChats, .GetMessages, .GetName:
					self.handleJsonRequest(msg)
				case .GetAttachment, .GetIcon:
					self.handleDataRequest(msg)
				case .SendTapback, .DeleteChat, .DeleteText:
					self.handleSendRequest(msg)
				case .SendMessage:
					self.handleSendMessage(msg)
				case .AttachmentData:
					self.handleAttachmentData(msg)
				case .SendTyping:
					self.handleTyping(msg)
				case .Ping:
					self.handlePing(msg)
				default:
					Const.log("Enum variant \(msg.command) should never be sent to the host")
			}
		}
	}

	func handlePing(_ msg: SocketMessage) {
		let response = SocketMessage(msg.id, command: .Pong, data: ["server_time": Const.unixNow()], incoming: false)
		Const.log("event=remote.ping id=\(msg.id ?? "")")
		StarscreamDelegate.sharedDelegate.sendData(data: response.json())
	}

	func handleJsonRequest(_ msg: SocketMessage) {
		Const.log("Msg is a parseAndReturn request")

		var str_dict = (msg.data as? [String:Any] ?? [String:Any]()).mapValues({ String(describing: $0) })

		if msg.command == .GetChats && str_dict[Const.api_chat_req] == nil {
			str_dict[Const.api_chat_req] = ""
		}

		Const.log("Send params \(str_dict) to parseAndReturn")

		let ret_data = ServerDelegate.parseAndReturn(params: str_dict, verify_auth: false)
		if ret_data.0 == 200 {
			Const.log("ret_data is good. Sending.")
			self.sendRequestResponse(msg, data: ret_data.1)
		} else {
			Const.log("ret_data is bad: \(ret_data.0), \(ret_data.1)")
		}
	}

	func handleSendMessage(_ msg: SocketMessage) {
		let dict = msg.data as? [String:Any] ?? [String:Any]()
		let msg_req = SendMessageRequest(dict)
		Const.log("Appending sendMessageRequest \(msg_req)")
		if let id = msg.id {

			if (dict["attachments"] as? [[String:Any]] ?? [[String:Any]]()).count > 0 {
				pending_sends[id] = msg_req
			} else {
				_ = ServerDelegate.sendText(params: dict, new_files: [String]())
			}
		}
	}

	func handleDataRequest(_ msg: SocketMessage) {
		let ret_data: Data = {
			if let data = msg.data as? [String:String] {
				switch msg.command {
					case APICommand.GetAttachment:
						let data_arr = self.chat_delegate.getAttachmentDataFromPath(path: data["path"] ?? "")
						return data_arr[0] as? Data ?? Data()
					case APICommand.GetIcon:
						return self.chat_delegate.returnImageData(chat_id: data["chat_id"] ?? "")
					default: break
				}
			}
			return Data()
		}()

		Const.log("Got data for data request: \(ret_data)")

		let encoded = ret_data.base64EncodedString()
		let chunk_size = 51200
		let string_len = encoded.count;
		var idx = 0
		var chunks = [String]()

		while idx < string_len {
			let chunk_start_idx = encoded.index(encoded.startIndex, offsetBy: idx)
			let chunk_end_idx = encoded.index(chunk_start_idx, offsetBy: min(chunk_size, string_len - idx))
			let chunk = encoded[chunk_start_idx..<chunk_end_idx]

			chunks.append(String(chunk))
			idx += chunk_size
		}

		Const.log("Total chunks length: \(chunks.count)")

		msg.last = false;

		for idx in 0..<chunks.count {
			Const.log("Sending chunk...")

			let json_dict: [String:Any] = [
				"data": chunks[idx],
				"total": chunks.count
			]

			if idx == chunks.count - 1 {
				msg.last = true
			}

			self.sendRequestResponse(msg, data: json_dict)
		}
	}

	func handleSendRequest(_ msg: SocketMessage) {
		Const.log("Handling send request \(msg)")
		if let dict = msg.data as? [String:Any] {
			let str_dict = dict.mapValues({ String(describing: $0) })
			_ = ServerDelegate.sendGetRequest(params: str_dict)
		}
	}

	func handleAttachmentData(_ msg: SocketMessage) {
		guard let dict = msg.data as? [String:Any] else { return }

		let att_data = AttachmentData(dict)
		guard let send_req = pending_sends[att_data.message_id] else {
			Const.log("Couldn't get send_req for id \(att_data.message_id)")
			return
		}

		var finished = true

		for att in send_req.attachments {
			if att.id == att_data.attachment_id {
				Const.log("Appending data for attachment_id \(att.id)")
				att.data.append(att_data.data)
				att.received += 1;
			}

			if finished {
				if att.received != att.size {
					Const.log("Have not received all data for att \(att). Received: \(att.received), size: \(att.size)")
					finished = false
				}
			}
		}

		if finished {
			Const.log("Have finished receiving data for message. Sending...")
			let fm = FileManager.default
			let doc_dir = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]

			let file_dirs = send_req.attachments.map{ att -> String in
				let full_data = Data(base64Encoded: att.data.reversed().joined())
				let file_dir = doc_dir.appendingPathComponent(att.filename)

				fm.createFile(atPath: file_dir.path, contents: full_data, attributes:nil)

				Const.log("Placed data (length \(full_data?.count ?? 0)) in file at \(file_dir)")

				return file_dir.path
			}

			let params = [
				"text": send_req.text,
				"chat": send_req.chat,
				"subject": send_req.subject,
				"photos": send_req.photos
			]

			Const.log("Sending message...")

			_ = ServerDelegate.sendText(params: params, new_files: file_dirs)

			pending_sends.removeValue(forKey: send_req.id)
		}
	}

	func handleTyping(_ msg: SocketMessage) {
		if let dict = msg.data as? [String:Any] {
			let typing = dict["active"] as? Bool ?? false
			let chat = dict["chat"] as? String ?? ""
			ServerDelegate.sender.sendTyping(typing, forChat: chat)
		}
	}

	func sendRequestResponse(_ msg: SocketMessage, data: Any) {
		let response = SocketMessage(msg.id, command: msg.command, data: data, incoming: false, last: msg.last)
		StarscreamDelegate.sharedDelegate.sendData(data: response.json())
	}
}

let str_to_command: [String:APICommand] = [
	"get-chats": .GetChats,
	"get-messages": .GetMessages,
	"get-name": .GetName,
	"get-attachment": .GetAttachment,
	"get-icon": .GetIcon,
	"send-message": .SendMessage,
	"attachment-data": .AttachmentData,
	"send-tapback": .SendTapback,
	"delete-chat": .DeleteChat,
	"delete-text": .DeleteText,
	"send-typing": .SendTyping,
	"typing": .Typing,
	"new-message": .NewMessage,
	"battery-status": .BatteryStatus,
	"read-message": .ReadMessage,
	"hello": .Hello,
	"ping": .Ping,
	"pong": .Pong
]

class SocketRequest {
	init(_ dict: [String: Any]) {
		id = dict["id"] as? String ?? ""
		command = str_to_command[dict["command"] as? String ?? ""]
		params = dict["params"] as? [String:Any] ?? [String:Any]()
	}

	let id: String
	let command: APICommand?
	let params: [String: Any]
}

enum APICommand {
	case Indecipherable
	case GetChats
	case GetMessages
	case GetName
	case GetAttachment
	case GetIcon
	case SendMessage
	case AttachmentData
	case SendTapback
	case DeleteChat
	case DeleteText
	case SendTyping
	case Typing
	case NewMessage
	case BatteryStatus
	case ReadMessage
	case Hello
	case Ping
	case Pong
}
