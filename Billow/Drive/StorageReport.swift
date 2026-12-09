import Foundation

struct CopySource: Hashable {
    let code: String
    let folder: Bool
}

extension Entry {
    var copySource: CopySource? {
        source.map { CopySource(code: $0, folder: kind == .folder) }
    }
    var needsStorageScan: Bool { kind == .folder && !personal && childrenSyncStatus != 2 }
}

struct CopyGroup: Identifiable {
    let id: CopySource
    let name: String
    let copies: [Entry]
}

struct StorageReport {
    struct TypeTotal {
        let kind: FileKind
        private(set) var count = 0
        private(set) var bytes: Int64? = 0

        init(kind: FileKind) { self.kind = kind }

        mutating func include(size: Int64) {
            count += 1
            guard let subtotal = bytes else { return }
            let sum = subtotal.addingReportingOverflow(size)
            bytes = sum.overflow ? nil : sum.partialValue
        }
    }
    let typeTotals: [TypeTotal]
    let files: [Entry]
    let groups: [CopyGroup]
    let hasUnknownSizes: Bool
    let hasUnopenedFolders: Bool

    init(_ inventory: Inventory) {
        var ranked: [Entry] = []
        var totals: [FileKind: TypeTotal] = [:]
        var bySource: [CopySource: [Entry]] = [:]
        var unknownSizes = false
        var unopened = false
        for (id, entry) in inventory.nodes {
            var item = entry
            item.size = item.size ?? inventory.sizes[id]
            if let source = item.copySource { bySource[source, default: []].append(item) }
            if item.kind == .folder {
                if item.needsStorageScan { unopened = true }
            } else if let size = item.size {
                ranked.append(item)
                totals[item.kind, default: TypeTotal(kind: item.kind)].include(size: size)
            } else {
                unknownSizes = true
            }
        }
        files = ranked.sorted { ($0.size ?? 0, $0.node ?? 0) > ($1.size ?? 0, $1.node ?? 0) }
        typeTotals = [FileKind.video, .image, .document].compactMap { totals[$0] }
        groups = bySource.compactMap { source, items -> CopyGroup? in
            guard items.count > 1 else { return nil }
            let copies = items.sorted { ($0.node ?? 0) < ($1.node ?? 0) }
            return CopyGroup(id: source, name: copies[0].name, copies: copies)
        }.sorted { left, right in
            if left.copies.count != right.copies.count { return left.copies.count > right.copies.count }
            if left.name != right.name { return left.name < right.name }
            return (left.copies[0].node ?? 0) < (right.copies[0].node ?? 0)
        }
        hasUnknownSizes = unknownSizes
        hasUnopenedFolders = unopened
    }
}

extension Inventory {
    func hasSeparateCopy(of item: Entry) -> Bool {
        guard let id = item.node, let source = item.copySource else { return false }
        return nodes.values.contains { candidate in
            guard candidate.node != id, candidate.copySource == source else { return false }
            // Deleting a folder also removes every node below it.
            var parent = candidate.parent
            while let p = parent, p != 0 {
                if p == id { return false }
                parent = nodes[p]?.parent
            }
            return true
        }
    }

    func directoryPath(for item: Entry) -> String {
        var parts: [String] = []
        var parent = item.parent
        // Inventory has already validated the complete parent chain and rejected cycles.
        while let id = parent, id != 0, let directory = nodes[id] {
            parts.append(directory.name)
            parent = directory.parent
        }
        parts.append(L("My drive"))
        return parts.reversed().joined(separator: " / ")
    }
}
