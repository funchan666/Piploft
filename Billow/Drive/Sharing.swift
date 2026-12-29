import Foundation

struct UnconfirmedShare: LocalizedError {
    var errorDescription: String? { L("Check My shares before creating another link.") }
}

struct ActiveShare: Identifiable {
    let id: String
    let title: String
    let code: String?
    let expires: Date?
    let item: Entry
}

extension Drive {
    func activeShares() async throws -> [ActiveShare] {
        var result: [ActiveShare] = []
        var seen = Set<String>()
        var page = 1
        let now = Date()
        while true {
            let raw = try await api.call(Settings.cloud("advertisement/page"),
                                         query: ["pageNo": String(page), "pageSize": "100", "type": "6"])
            guard let data = raw as? Object, let rows = data["list"] as? [Object],
                  let total = Wire.count(data["total"]) else { throw Issue.invalid }
            let before = seen.count
            for row in rows {
                guard let id = Wire.string(row["id"]) else { throw Issue.invalid }
                guard seen.insert(id).inserted, Wire.count(row["type"]) == 6,
                      Wire.count(row["sourceType"]) == 5 else { continue }
                guard let status = Wire.count(row["status"]) else { throw Issue.invalid }
                guard status == 1 else { continue }
                let expiry = Wire.date(row["expireTime"])
                if let value = row["expireTime"], !(value is NSNull), expiry == nil { throw Issue.invalid }
                if let expiry, expiry <= now { continue }
                let disk = row["netDiskInfo"] as? Object
                let title = Wire.string(disk?["name"]) ?? Wire.string(row["channelName"])
                    ?? Wire.string(row["name"]) ?? L("Shared files") + " #\(id)"
                let kind: FileKind = Wire.bool(disk?["isFolder"]) == true ? .folder : .resolve(title, mime: Wire.string(disk?["mimeType"]))
                let item = Entry(id: "active:" + id, name: title, kind: kind, size: Wire.fileBytes(disk?["fileSize"] ?? row["fileSize"]))
                result.append(ActiveShare(id: id, title: title, code: Wire.string(row["externalLinks"]), expires: expiry, item: item))
            }
            if Int64(seen.count) >= total { return result }
            guard seen.count > before else { throw Issue.invalid }
            page += 1
        }
    }

    func createShare(_ entry: Entry) async throws -> URL {
        try await exclusiveWrite {
            let snapshot = try await accountSnapshot()
            guard let id = entry.node, let current = snapshot.inventory.nodes[id],
                  entry.kind == current.kind, entry.name == current.name, let limit = capacity,
                  let package = Settings.value("package") else { throw Issue.invalid }
            try snapshot.inventory.checkSharing(id, limit: limit)
            if let limit = TransferLimits(plus: snapshot.member, quota: quota).activeLinks {
                guard try await activeShares().count < limit else { throw TransferRestriction.sharing }
            }
            // All packages share by drive node ID, independently of the upload registration response.
            let body: Object = ["nodeIds": [id], "packageName": package]
            do {
                let data = try await api.call(Settings.cloud("resource/share"), "POST", body: body)
                guard let link = Wire.url(data), link != current.original, link != current.stream, link != current.preview
                else { throw Issue.invalid }
                return link
            } catch let rejection as Rejection { throw rejection }
            catch { throw UnconfirmedShare() }
        }
    }

    func stopSharing(_ row: ActiveShare) async throws {
        try await exclusiveWrite {
            guard try await activeShares().contains(where: { $0.id == row.id && $0.code == row.code }) else {
                throw Issue("This share is no longer available.")
            }
            let removed = try await api.call(Settings.cloud("advertisement/delete"), "DELETE", query: ["id": row.id])
            guard Wire.strictBool(removed) == true else { throw Issue.invalid }
        }
    }
}

private extension Inventory {
    func checkSharing(_ id: Int64, limit: Int64) throws {
        let children = Dictionary(grouping: nodes.values, by: { $0.parent ?? 0 })
        var pending = [id]
        var checked = Set<Int64>()
        var selectedUnits = Set<Int64>()
        while let next = pending.popLast() {
            guard let node = nodes[next], checked.insert(next).inserted else { throw Issue.invalid }
            if node.childrenSyncStatus == 1 { throw Issue("This folder is still syncing. Try again shortly.") }
            if let unit = group[next] { selectedUnits.insert(unit) }
            if node.kind == .folder { pending += (children[next] ?? []).compactMap(\.node) }
        }
        // The quota locks a suffix of the ordered storage units. Check the last selected unit once.
        if let last = units.last(where: { $0.node.map(selectedUnits.contains) == true })?.node,
           try locked(last, limit: limit) { throw Issue("This file is locked.") }
    }
}
