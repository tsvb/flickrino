import Foundation

/// Classification of why a cluster of tags was flagged as near-duplicate variants.
public enum TagVariantKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case formatting // spacing, hyphens, underscores, punctuation, case, diacritics ("new york" / "newyork" / "new-york")
    case plural     // singular vs plural ("sunset" / "sunsets", "city" / "cities")
    case typo       // small edit distance / transposition ("portait" / "portrait", "mountian" / "mountain")
    case mixed      // combination of the above

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .formatting: return "Spacing / Punctuation"
        case .plural: return "Singular / Plural"
        case .typo: return "Likely Typo"
        case .mixed: return "Mixed Variants"
        }
    }
}

/// A cluster of related/variant tags that likely represent the same concept.
public struct TagVariantGroup: Identifiable, Equatable, Hashable, Sendable {
    public var id: String
    public var kind: TagVariantKind
    /// Tags ordered by usage count descending, then alphabetically.
    public var tags: [TagCount]
    /// Recommended canonical tag to merge the others into.
    public var suggestedCanonical: String
    public var reason: String

    /// Total tag assignments across the non-canonical variants (upper bound of photos updated on merge).
    public var variantAssignmentCount: Int {
        tags.filter { $0.tag.caseInsensitiveCompare(suggestedCanonical) != .orderedSame }
            .reduce(0) { $0 + $1.count }
    }

    public init(
        id: String,
        kind: TagVariantKind,
        tags: [TagCount],
        suggestedCanonical: String,
        reason: String
    ) {
        self.id = id
        self.kind = kind
        self.tags = tags
        self.suggestedCanonical = suggestedCanonical
        self.reason = reason
    }
}

/// One photo whose tag list will change under a global rename, merge, or delete operation.
public struct TagMutationPlanItem: Equatable, Sendable {
    public var photo: Photo
    public var newTags: [String]

    public init(photo: Photo, newTags: [String]) {
        self.photo = photo
        self.newTags = newTags
    }
}

/// Pure, testable tag taxonomy analyzer and global rename/merge/delete planner.
public enum TagTaxonomy {
    /// Detects clusters of formatting (`new york` / `newyork` / `new-york`), singular/plural
    /// (`sunset` / `sunsets`, `city` / `cities`), and typo (`portait` / `portrait`) tag variants.
    public static func findVariantGroups(in tagCounts: [TagCount]) -> [TagVariantGroup] {
        let items = tagCounts.filter { !$0.tag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let n = items.count
        guard n >= 2 else { return [] }

        var parent = Array(0..<n)
        func find(_ x: Int) -> Int {
            var r = x
            while parent[r] != r { r = parent[r] }
            var curr = x
            while parent[curr] != r {
                let next = parent[curr]
                parent[curr] = r
                curr = next
            }
            return r
        }
        func union(_ a: Int, _ b: Int) {
            let ra = find(a)
            let rb = find(b)
            if ra != rb { parent[rb] = ra }
        }

        var edgeKinds: [(Int, TagVariantKind)] = []

        let skeletons = items.map { skeleton(of: $0.tag) }
        let singulars = skeletons.map { singularize($0) }

        // 1. Exact formatting variants (identical folded skeleton: case, spaces, hyphens, underscores, diacritics)
        var bySkeleton: [String: [Int]] = [:]
        for i in 0..<n {
            let sk = skeletons[i]
            guard sk.count >= 2 else { continue }
            bySkeleton[sk, default: []].append(i)
        }
        for (_, group) in bySkeleton where group.count >= 2 {
            let first = group[0]
            for other in group.dropFirst() {
                union(first, other)
                edgeKinds.append((first, .formatting))
            }
        }

        // 2. Singular / plural splits (identical singularized skeleton, length >= 3)
        var bySingular: [String: [Int]] = [:]
        for i in 0..<n {
            let sing = singulars[i]
            guard sing.count >= 3 else { continue }
            bySingular[sing, default: []].append(i)
        }
        for (_, group) in bySingular where group.count >= 2 {
            let first = group[0]
            for other in group.dropFirst() {
                if skeletons[first] != skeletons[other] {
                    union(first, other)
                    edgeKinds.append((first, .plural))
                }
            }
        }

        // 3. Typo / near-duplicate spelling detection (Damerau-Levenshtein on unique singular skeletons)
        // Represent each unique singular skeleton once (using its highest-count representative index)
        // and bucket by length so we only compare plausible candidates.
        struct Rep {
            let index: Int
            let chars: [Character]
            let length: Int
            let isNumericOnly: Bool
        }
        var repsByLength: [Int: [Rep]] = [:]
        for (sing, group) in bySingular {
            guard sing.count >= 5 else { continue }
            // Skip pure numbers / years / ISO values (e.g. "2024" vs "2025", "10000" vs "10001")
            let numericOnly = sing.allSatisfy(\.isNumber)
            guard !numericOnly else { continue }
            let repIdx = group.max { items[$0].count < items[$1].count } ?? group[0]
            let chars = Array(sing)
            repsByLength[chars.count, default: []].append(Rep(
                index: repIdx,
                chars: chars,
                length: chars.count,
                isNumericOnly: false
            ))
        }

        let lengths = repsByLength.keys.sorted()
        for lenA in lengths {
            guard let listA = repsByLength[lenA] else { continue }
            // Compare within same length and lenA + 1 (distance 1), or lenA + 2 for long tags (>= 9 chars)
            let maxDelta = lenA >= 9 ? 2 : 1
            for delta in 0...maxDelta {
                let lenB = lenA + delta
                guard let listB = repsByLength[lenB] else { continue }

                for aIdx in 0..<listA.count {
                    let a = listA[aIdx]
                    let startB = (delta == 0) ? (aIdx + 1) : 0
                    for bIdx in startB..<listB.count {
                        let b = listB[bIdx]
                        let maxDist = (min(a.length, b.length) >= 9) ? 2 : 1
                        // Fast reject: first two characters must share at least one character for typos
                        if a.chars[0] != b.chars[0]
                            && !(a.length >= 2 && b.length >= 2 && a.chars[0] == b.chars[1] && a.chars[1] == b.chars[0]) {
                            continue
                        }
                        // Also avoid pairing tags that differ only by trailing digits (e.g. "trip2023" vs "trip2024")
                        if differsOnlyByDigits(a.chars, b.chars) {
                            continue
                        }
                        let dist = damerauLevenshtein(a.chars, b.chars, maxDistance: maxDist)
                        if dist > 0 && dist <= maxDist {
                            union(a.index, b.index)
                            edgeKinds.append((a.index, .typo))
                        }
                    }
                }
            }
        }

        // 4. Collect connected components and build groups
        var components: [Int: [Int]] = [:]
        for i in 0..<n {
            components[find(i), default: []].append(i)
        }

        var kindsByRoot: [Int: Set<TagVariantKind>] = [:]
        for (idx, kind) in edgeKinds {
            kindsByRoot[find(idx), default: []].insert(kind)
        }

        var groups: [TagVariantGroup] = []
        for (root, memberIndices) in components where memberIndices.count >= 2 {
            let members = memberIndices
                .map { items[$0] }
                .sorted { lhs, rhs in
                    if lhs.count != rhs.count { return lhs.count > rhs.count }
                    return lhs.tag.localizedCaseInsensitiveCompare(rhs.tag) == .orderedAscending
                }

            let kinds = kindsByRoot[root] ?? [.formatting]
            let groupKind: TagVariantKind
            if kinds.count > 1 {
                groupKind = .mixed
            } else {
                groupKind = kinds.first ?? .formatting
            }

            let canonical = chooseCanonical(from: members)
            let stableID = members.map { $0.tag.lowercased() }.sorted().joined(separator: "|")
            let reason: String
            switch groupKind {
            case .formatting:
                reason = "Same tag with different spacing, hyphens, or case"
            case .plural:
                reason = "Singular and plural forms of the same tag"
            case .typo:
                reason = "Near-identical spelling (likely typo)"
            case .mixed:
                reason = "Multiple spelling, plural, or formatting variants"
            }

            groups.append(TagVariantGroup(
                id: stableID,
                kind: groupKind,
                tags: members,
                suggestedCanonical: canonical,
                reason: reason
            ))
        }

        // Sort by total variant impact (most affected photos first), then canonical name
        groups.sort { lhs, rhs in
            if lhs.variantAssignmentCount != rhs.variantAssignmentCount {
                return lhs.variantAssignmentCount > rhs.variantAssignmentCount
            }
            return lhs.suggestedCanonical.localizedCaseInsensitiveCompare(rhs.suggestedCanonical) == .orderedAscending
        }

        return groups
    }

    /// Plans a global rename or merge of `sourceTags` into `canonicalTag` across `photos`.
    /// Preserves tag order, deduplicates case-insensitively, and skips unchanged photos.
    public static func planMerge(
        sourceTags: [String],
        into canonicalTag: String,
        photos: [Photo]
    ) -> [TagMutationPlanItem] {
        let trimmedCanonical = canonicalTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCanonical.isEmpty else { return [] }

        let sourceLower = Set(
            sourceTags
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        guard !sourceLower.isEmpty else { return [] }

        let canonicalLower = trimmedCanonical.lowercased()
        var plan: [TagMutationPlanItem] = []

        for photo in photos {
            var next: [String] = []
            var seenLower = Set<String>()
            var touched = false

            for existing in photo.tags {
                let lower = existing.lowercased()
                if sourceLower.contains(lower) {
                    if existing != trimmedCanonical {
                        touched = true
                    }
                    if seenLower.insert(canonicalLower).inserted {
                        next.append(trimmedCanonical)
                    } else {
                        // A duplicate variant collapsed into an already-present canonical tag
                        touched = true
                    }
                } else if lower == canonicalLower {
                    if existing != trimmedCanonical {
                        touched = true
                    }
                    if seenLower.insert(canonicalLower).inserted {
                        next.append(trimmedCanonical)
                    } else {
                        touched = true
                    }
                } else {
                    if seenLower.insert(lower).inserted {
                        next.append(existing)
                    }
                }
            }

            if touched && next != photo.tags {
                plan.append(TagMutationPlanItem(photo: photo, newTags: next))
            }
        }

        return plan
    }

    /// Convenience alias for renaming a single tag globally.
    public static func planRename(
        from oldTag: String,
        to newTag: String,
        photos: [Photo]
    ) -> [TagMutationPlanItem] {
        planMerge(sourceTags: [oldTag], into: newTag, photos: photos)
    }

    /// Plans global removal of `tags` across `photos`, skipping any photo unaffected.
    public static func planDelete(
        tags: [String],
        photos: [Photo]
    ) -> [TagMutationPlanItem] {
        let removeLower = Set(
            tags
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        guard !removeLower.isEmpty else { return [] }

        return photos.compactMap { photo in
            let remaining = photo.tags.filter { !removeLower.contains($0.lowercased()) }
            guard remaining != photo.tags else { return nil }
            return TagMutationPlanItem(photo: photo, newTags: remaining)
        }
    }

    // MARK: - Text Normalization & Edit Distance

    /// Folded alphanumeric skeleton ignoring case, diacritics, spaces, hyphens, and punctuation.
    public static func skeleton(of raw: String) -> String {
        let folded = raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    /// Conservative English singularizer for tag skeletons (avoids mutilating words like `paris`, `glass`, `focus`).
    public static func singularize(_ skeleton: String) -> String {
        guard skeleton.count >= 4 else { return skeleton }
        if skeleton.hasSuffix("ies"), skeleton.count >= 5 {
            return String(skeleton.dropLast(3)) + "y"
        }
        if skeleton.hasSuffix("ves"), skeleton.count >= 5 {
            return String(skeleton.dropLast(3)) + "f"
        }
        for suffix in ["ches", "shes", "xes", "zes", "ses"] where skeleton.hasSuffix(suffix) && skeleton.count >= suffix.count + 2 {
            return String(skeleton.dropLast(2))
        }
        if skeleton.hasSuffix("s") {
            let blockedSuffixes = ["ss", "us", "is", "as", "os"]
            if !blockedSuffixes.contains(where: { skeleton.hasSuffix($0) }) {
                return String(skeleton.dropLast())
            }
        }
        return skeleton
    }

    /// Bounded Optimal String Alignment (Damerau-Levenshtein) distance with early exit above `maxDistance`.
    public static func damerauLevenshtein(_ a: [Character], _ b: [Character], maxDistance: Int) -> Int {
        let m = a.count
        let n = b.count
        if abs(m - n) > maxDistance { return maxDistance + 1 }
        if m == 0 { return n }
        if n == 0 { return m }

        var prevPrev = [Int](repeating: 0, count: n + 1)
        var prev = Array(0...n)
        var curr = [Int](repeating: 0, count: n + 1)

        for i in 1...m {
            curr[0] = i
            var rowMin = curr[0]
            for j in 1...n {
                let cost = (a[i - 1] == b[j - 1]) ? 0 : 1
                var best = min(
                    prev[j] + 1,        // deletion
                    curr[j - 1] + 1,    // insertion
                    prev[j - 1] + cost  // substitution
                )
                if i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1] {
                    best = min(best, prevPrev[j - 2] + 1) // adjacent transposition
                }
                curr[j] = best
                if best < rowMin { rowMin = best }
            }
            if rowMin > maxDistance { return maxDistance + 1 }
            swap(&prevPrev, &prev)
            swap(&prev, &curr)
        }
        return prev[n]
    }

    private static func chooseCanonical(from sortedMembers: [TagCount]) -> String {
        guard let top = sortedMembers.first else { return "" }
        let topCount = top.count
        let tied = sortedMembers.filter { $0.count == topCount }
        if tied.count == 1 { return top.tag }
        // On a tie, prefer lowercase with spaces over raw squashed/hyphenated forms.
        let scored = tied.max { lhs, rhs in
            canonicalStyleScore(lhs.tag) < canonicalStyleScore(rhs.tag)
        }
        return scored?.tag ?? top.tag
    }

    private static func canonicalStyleScore(_ tag: String) -> Int {
        var score = 0
        if tag == tag.lowercased() { score += 4 }
        if tag.contains(" ") { score += 2 }
        if !tag.contains("_") && !tag.contains("-") { score += 1 }
        return score
    }

    /// Prevents numbered series tags like `day1`/`day2` or `trip2023`/`trip2024` from being flagged as typos.
    private static func differsOnlyByDigits(_ a: [Character], _ b: [Character]) -> Bool {
        let nonDigitsA = a.filter { !$0.isNumber }
        let nonDigitsB = b.filter { !$0.isNumber }
        let digitsA = a.filter(\.isNumber)
        let digitsB = b.filter(\.isNumber)
        return (!digitsA.isEmpty || !digitsB.isEmpty) && nonDigitsA == nonDigitsB && digitsA != digitsB
    }
}
