import Darwin
import Foundation
import os

struct CompiledTextPattern: Sendable {
    let folded: String
    let utf8: [UInt8]
    let hasMultiScalarGrapheme: Bool

    init(_ raw: String) {
        let normalized = raw.precomposedStringWithCanonicalMapping.lowercased()
        self.folded = normalized
        self.utf8 = Array(normalized.utf8)
        self.hasMultiScalarGrapheme = normalized.count != normalized.unicodeScalars.count
    }

    var isEmpty: Bool { utf8.isEmpty }
}

final class LibraryIndexCache: @unchecked Sendable {
    struct StructuralIndex {
        let assetIndexByID: [String: Int]
        let assignedAssetIDs: Set<String>
        let membershipsByProject: [String: [LibraryMembership]]
        let membershipsByAsset: [String: [LibraryMembership]]
        let assetIDsByProject: [String: Set<String>]
        let uncategorizedIDsByProject: [String: Set<String>]
        let categoriesByProject: [String: [LibraryCategory]]
        let categoriesByParentByProject: [String: [String?: [LibraryCategory]]]
        let categorySubtreeCounts: [String: Int]
        let projectByID: [String: LibraryProject]
        let categoryByID: [String: LibraryCategory]
        let unassignedCount: Int
        let favoriteCount: Int
        let legacyExternalCount: Int
        let allKnownTags: [String]
        let allKnownFormats: [(mime: String, label: String)]
    }

    struct SearchTextIndex {
        let searchableArena: [UInt8]
        let searchableSlices: [(start: Int, length: Int, multiScalar: Bool)]
        let foldedTags: [[String]]
        let normalizedFormats: [String?]
        let foldedPrompts: [Int: (utf8: [UInt8], multiScalar: Bool)]
        let foldedModels: [Int: (utf8: [UInt8], multiScalar: Bool)]
    }

    private static let maxCachedCategories = 64

    private let lock = OSAllocatedUnfairLock()
    private var _structural: StructuralIndex?
    private var _searchText: SearchTextIndex?
    private var _nameSort: (order: [Int], rank: [Int])?
    private var _smartViewCounts: [String: Int]?
    private var _categoryAssetIDs: [String: Set<String>] = [:]

    func evictTransientCaches() {
        lock.lock()
        _searchText = nil
        _nameSort = nil
        _categoryAssetIDs.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    var hasTransientCachesLoaded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _searchText != nil || _nameSort != nil || !_categoryAssetIDs.isEmpty
    }

    func structural(for snapshot: LibrarySnapshot) -> StructuralIndex {
        lock.lock()
        if let cached = _structural {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let built = Self.buildStructural(snapshot)
        lock.lock()
        if let existing = _structural {
            lock.unlock()
            return existing
        }
        _structural = built
        lock.unlock()
        return built
    }

    func searchText(for snapshot: LibrarySnapshot) -> SearchTextIndex {
        lock.lock()
        if let cached = _searchText {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let built = Self.buildSearchText(snapshot)
        lock.lock()
        if let existing = _searchText {
            lock.unlock()
            return existing
        }
        _searchText = built
        lock.unlock()
        return built
    }

    func nameSortData(for snapshot: LibrarySnapshot) -> (order: [Int], rank: [Int]) {
        lock.lock()
        if let cached = _nameSort {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let count = snapshot.assets.count
        var order = Array(0..<count)
        let assets = snapshot.assets
        order.sort { lhs, rhs in
            let comparison = assets[lhs].name.localizedStandardCompare(assets[rhs].name)
            if comparison == .orderedSame { return lhs < rhs }
            return comparison == .orderedAscending
        }
        var rank = Array(repeating: 0, count: count)
        for (pos, assetIdx) in order.enumerated() {
            rank[assetIdx] = pos
        }
        let result = (order: order, rank: rank)

        lock.lock()
        if let existing = _nameSort {
            lock.unlock()
            return existing
        }
        _nameSort = result
        lock.unlock()
        return result
    }

    func categoryAssetIDs(projectID: String, categoryID: String, snapshot: LibrarySnapshot) -> Set<String> {
        let key = "\(projectID)\0\(categoryID)"
        lock.lock()
        if let cached = _categoryAssetIDs[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let structIdx = structural(for: snapshot)
        let children = structIdx.categoriesByParentByProject[projectID] ?? [:]
        var categoryIDs: Set<String> = [categoryID]
        var remaining = [categoryID]
        while let parent = remaining.popLast() {
            for child in children[parent] ?? [] where categoryIDs.insert(child.id).inserted {
                remaining.append(child.id)
            }
        }
        let members = structIdx.membershipsByProject[projectID] ?? []
        var ids = Set<String>()
        ids.reserveCapacity(min(members.count, 64))
        for member in members {
            if let catID = member.categoryID, categoryIDs.contains(catID) {
                ids.insert(member.assetID)
            }
        }

        lock.lock()
        if _categoryAssetIDs.count >= Self.maxCachedCategories {
            _categoryAssetIDs.removeAll(keepingCapacity: false)
        }
        _categoryAssetIDs[key] = ids
        lock.unlock()
        return ids
    }

    func smartViewCounts(for snapshot: LibrarySnapshot) -> [String: Int] {
        lock.lock()
        if let cached = _smartViewCounts {
            lock.unlock()
            return cached
        }
        lock.unlock()

        var counts: [String: Int] = [:]
        counts.reserveCapacity(snapshot.smartViews.count)
        if !snapshot.smartViews.isEmpty {
            let compiledViews = snapshot.smartViews.map { CompiledSmartView($0) }
            let needsSearchText = compiledViews.contains { $0.needsSearchText }
            let needsAssigned = compiledViews.contains { $0.needsAssigned }
            let textIdx = needsSearchText ? searchText(for: snapshot) : nil
            let assigned = needsAssigned ? structural(for: snapshot).assignedAssetIDs : []
            var totals = Array(repeating: 0, count: compiledViews.count)
            let assets = snapshot.assets
            for assetIndex in assets.indices {
                let asset = assets[assetIndex]
                for viewIdx in compiledViews.indices {
                    if compiledViews[viewIdx].matches(asset, assetIndex: assetIndex, assigned: assigned, textIndex: textIdx) {
                        totals[viewIdx] += 1
                    }
                }
            }
            for (viewIdx, view) in snapshot.smartViews.enumerated() {
                counts[view.id] = totals[viewIdx]
            }
        }

        lock.lock()
        if let existing = _smartViewCounts {
            lock.unlock()
            return existing
        }
        _smartViewCounts = counts
        lock.unlock()
        return counts
    }

    private static func buildStructural(_ snapshot: LibrarySnapshot) -> StructuralIndex {
        let assets = snapshot.assets
        var assetIndexByID = Dictionary<String, Int>(minimumCapacity: assets.count)
        var favoriteCount = 0
        var legacyExternalCount = 0
        var tagSet = Set<String>()
        var mimeSet = Set<String>()

        for i in assets.indices {
            let asset = assets[i]
            assetIndexByID[asset.id] = i
            if asset.favorite { favoriteCount += 1 }
            if asset.storageMode == "legacy_external" { legacyExternalCount += 1 }
            for tag in asset.tags { tagSet.insert(tag) }
            mimeSet.insert(asset.mimeType)
        }

        let memberships = snapshot.memberships
        var assignedAssetIDs = Set<String>(minimumCapacity: memberships.count)
        var membershipsByProject: [String: [LibraryMembership]] = [:]
        var membershipsByAsset: [String: [LibraryMembership]] = [:]
        var assetIDsByProject: [String: Set<String>] = [:]
        var uncategorizedIDsByProject: [String: Set<String>] = [:]
        var directCountByCategory: [String: Int] = [:]

        for member in memberships {
            assignedAssetIDs.insert(member.assetID)
            membershipsByProject[member.projectID, default: []].append(member)
            membershipsByAsset[member.assetID, default: []].append(member)
            assetIDsByProject[member.projectID, default: []].insert(member.assetID)
            if let catID = member.categoryID {
                directCountByCategory[catID, default: 0] += 1
            } else {
                uncategorizedIDsByProject[member.projectID, default: []].insert(member.assetID)
            }
        }

        var unassignedCount = 0
        for asset in assets where !assignedAssetIDs.contains(asset.id) {
            unassignedCount += 1
        }

        var categoriesByProject: [String: [LibraryCategory]] = [:]
        var categoriesByParentByProject: [String: [String?: [LibraryCategory]]] = [:]
        var categoryByID = Dictionary<String, LibraryCategory>(minimumCapacity: snapshot.categories.count)
        for cat in snapshot.categories {
            categoryByID[cat.id] = cat
            categoriesByProject[cat.projectID, default: []].append(cat)
            categoriesByParentByProject[cat.projectID, default: [:]][cat.parentID, default: []].append(cat)
        }

        // Compute subtree membership counts for every category in O(C) via memoized DFS with cycle guard.
        var categorySubtreeCounts = Dictionary<String, Int>(minimumCapacity: snapshot.categories.count)
        func computeSubtreeCount(_ categoryID: String, childrenMap: [String?: [LibraryCategory]], visiting: inout Set<String>) -> Int {
            if let cached = categorySubtreeCounts[categoryID] { return cached }
            guard visiting.insert(categoryID).inserted else { return 0 }
            var total = directCountByCategory[categoryID, default: 0]
            for child in childrenMap[categoryID] ?? [] {
                total += computeSubtreeCount(child.id, childrenMap: childrenMap, visiting: &visiting)
            }
            visiting.remove(categoryID)
            categorySubtreeCounts[categoryID] = total
            return total
        }
        for (projectID, projectCats) in categoriesByProject {
            let childrenMap = categoriesByParentByProject[projectID] ?? [:]
            var visiting = Set<String>()
            for cat in projectCats {
                _ = computeSubtreeCount(cat.id, childrenMap: childrenMap, visiting: &visiting)
            }
        }

        let projectByID = Dictionary(uniqueKeysWithValues: snapshot.projects.map { ($0.id, $0) })
        let allKnownTags = tagSet.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let allKnownFormats = mimeSet.sorted().map { (mime: $0, label: AssetMedia.formatLabels[$0] ?? $0) }

        return StructuralIndex(
            assetIndexByID: assetIndexByID,
            assignedAssetIDs: assignedAssetIDs,
            membershipsByProject: membershipsByProject,
            membershipsByAsset: membershipsByAsset,
            assetIDsByProject: assetIDsByProject,
            uncategorizedIDsByProject: uncategorizedIDsByProject,
            categoriesByProject: categoriesByProject,
            categoriesByParentByProject: categoriesByParentByProject,
            categorySubtreeCounts: categorySubtreeCounts,
            projectByID: projectByID,
            categoryByID: categoryByID,
            unassignedCount: unassignedCount,
            favoriteCount: favoriteCount,
            legacyExternalCount: legacyExternalCount,
            allKnownTags: allKnownTags,
            allKnownFormats: allKnownFormats
        )
    }

    private static func buildSearchText(_ snapshot: LibrarySnapshot) -> SearchTextIndex {
        let assets = snapshot.assets
        var arena: [UInt8] = []
        arena.reserveCapacity(assets.count * 96)
        var slices: [(start: Int, length: Int, multiScalar: Bool)] = []
        slices.reserveCapacity(assets.count)
        var foldedTags: [[String]] = []
        foldedTags.reserveCapacity(assets.count)
        var normalizedFormats: [String?] = []
        normalizedFormats.reserveCapacity(assets.count)
        var foldedPrompts: [Int: (utf8: [UInt8], multiScalar: Bool)] = [:]
        var foldedModels: [Int: (utf8: [UInt8], multiScalar: Bool)] = [:]

        for i in assets.indices {
            let asset = assets[i]
            let tagFolded = asset.tags.map { foldNormalizedLower($0) }
            foldedTags.append(tagFolded)
            normalizedFormats.append(normalizedAssetFormat(for: asset))

            var combined = foldNormalizedLower(asset.name)
            if !asset.notes.isEmpty {
                combined.append(" ")
                combined.append(foldNormalizedLower(asset.notes))
            }
            for tag in tagFolded {
                combined.append(" ")
                combined.append(tag)
            }
            if let gen = asset.generation {
                let genSearch = gen.searchableText
                if !genSearch.isEmpty {
                    combined.append(" ")
                    combined.append(foldNormalizedLower(genSearch))
                }
                if gen.prompt != nil || gen.negativePrompt != nil {
                    let promptText: String
                    if let p = gen.prompt, let n = gen.negativePrompt {
                        promptText = foldNormalizedLower(p) + " " + foldNormalizedLower(n)
                    } else if let p = gen.prompt {
                        promptText = foldNormalizedLower(p)
                    } else if let n = gen.negativePrompt {
                        promptText = foldNormalizedLower(n)
                    } else {
                        promptText = ""
                    }
                    if !promptText.isEmpty {
                        foldedPrompts[i] = (Array(promptText.utf8), promptText.count != promptText.unicodeScalars.count)
                    }
                }
                if let model = gen.model, !model.isEmpty {
                    let m = foldNormalizedLower(model)
                    foldedModels[i] = (Array(m.utf8), m.count != m.unicodeScalars.count)
                }
            }

            let start = arena.count
            let isMultiScalar = combined.count != combined.unicodeScalars.count
            arena.append(contentsOf: combined.utf8)
            slices.append((start: start, length: arena.count - start, multiScalar: isMultiScalar))
        }

        return SearchTextIndex(
            searchableArena: arena,
            searchableSlices: slices,
            foldedTags: foldedTags,
            normalizedFormats: normalizedFormats,
            foldedPrompts: foldedPrompts,
            foldedModels: foldedModels
        )
    }
}

@inline(__always)
func foldNormalizedLower(_ value: String) -> String {
    if value.isEmpty { return "" }
    // Fast path for pure ASCII strings: NFC normalization is a no-op on ASCII!
    if value.utf8.allSatisfy({ $0 < 0x80 }) {
        var needsLower = false
        for byte in value.utf8 where byte >= 65 && byte <= 90 {
            needsLower = true
            break
        }
        if !needsLower { return value }
        var bytes = Array(value.utf8)
        for idx in bytes.indices where bytes[idx] >= 65 && bytes[idx] <= 90 {
            bytes[idx] &+= 32
        }
        return String(decoding: bytes, as: UTF8.self)
    }
    return value.precomposedStringWithCanonicalMapping.lowercased()
}

@inline(__always)
func utf8ArenaContains(
    base: UnsafePointer<UInt8>,
    length: Int,
    multiScalarHaystack: Bool,
    pattern: CompiledTextPattern
) -> Bool {
    let nLen = pattern.utf8.count
    if nLen == 0 { return true }
    if nLen > length { return false }
    if multiScalarHaystack || pattern.hasMultiScalarGrapheme {
        let str = String(decoding: UnsafeBufferPointer(start: base, count: length), as: UTF8.self)
        return str.contains(pattern.folded)
    }
    return pattern.utf8.withUnsafeBufferPointer { nBuf in
        guard let nPtr = nBuf.baseAddress else { return false }
        return memmem(base, length, nPtr, nLen) != nil
    }
}

@inline(__always)
func utf8BytesContains(_ haystack: [UInt8], multiScalarHaystack: Bool, pattern: CompiledTextPattern) -> Bool {
    let nLen = pattern.utf8.count
    if nLen == 0 { return true }
    if nLen > haystack.count { return false }
    if multiScalarHaystack || pattern.hasMultiScalarGrapheme {
        return String(decoding: haystack, as: UTF8.self).contains(pattern.folded)
    }
    return haystack.withUnsafeBufferPointer { hBuf in
        pattern.utf8.withUnsafeBufferPointer { nBuf in
            guard let hPtr = hBuf.baseAddress, let nPtr = nBuf.baseAddress else { return false }
            return memmem(hPtr, hBuf.count, nPtr, nLen) != nil
        }
    }
}
