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
        // with precomputed digit splits so `differsOnlyByDigits` allocates zero arrays per pair.
        struct Rep {
            let index: Int
            let text: String
            let chars: [Character]
            let length: Int
            let hasDigits: Bool
            let nonDigits: [Character]
            let digits: [Character]
        }

        var allReps: [Rep] = []
        allReps.reserveCapacity(bySingular.count)

        for (sing, group) in bySingular {
            guard sing.count >= 5 else { continue }
            // Skip pure numbers / years / ISO values (e.g. "2024" vs "2025", "10000" vs "10001")
            guard !sing.allSatisfy(\.isNumber) else { continue }
            let repIdx = group.max { items[$0].count < items[$1].count } ?? group[0]
            let chars = Array(sing)
            var nonDigits: [Character] = []
            var digits: [Character] = []
            nonDigits.reserveCapacity(chars.count)
            for ch in chars {
                if ch.isNumber {
                    digits.append(ch)
                } else {
                    nonDigits.append(ch)
                }
            }
            allReps.append(Rep(
                index: repIdx,
                text: sing,
                chars: chars,
                length: chars.count,
                hasDigits: !digits.isEmpty,
                nonDigits: nonDigits,
                digits: digits
            ))
        }

        // Reusable DP scratch buffers for banded Damerau-Levenshtein (`maxDistance >= 2`)
        var prevPrevBuf: [Int] = []
        var prevBuf: [Int] = []
        var currBuf: [Int] = []

        func differsOnlyByDigits(_ a: Rep, _ b: Rep) -> Bool {
            guard a.hasDigits || b.hasDigits else { return false }
            return a.nonDigits == b.nonDigits && a.digits != b.digits
        }

        func passesFirstCharGuard(_ a: Rep, _ b: Rep) -> Bool {
            if a.chars[0] == b.chars[0] { return true }
            return a.length >= 2 && b.length >= 2 && a.chars[0] == b.chars[1] && a.chars[1] == b.chars[0]
        }

        func checkTypoPair(_ a: Rep, _ b: Rep, maxDist: Int) {
            guard find(a.index) != find(b.index) else { return }
            guard passesFirstCharGuard(a, b) else { return }
            guard !differsOnlyByDigits(a, b) else { return }
            let dist = damerauLevenshtein(
                a.chars,
                b.chars,
                maxDistance: maxDist,
                prevPrev: &prevPrevBuf,
                prev: &prevBuf,
                curr: &currBuf
            )
            if dist > 0 && dist <= maxDist {
                union(a.index, b.index)
                edgeKinds.append((a.index, .typo))
            }
        }

        // 3a. Distance-1 SymSpell deletion index for all pairs with `min(lenA, lenB) <= 8` (`5...8` and `(8, 9)`).
        var exactShortByText: [String: Int] = [:]
        var byDeletion: [String: [Int]] = [:]
        var longRepsByLengthAndFirst: [Int: [Character: [Int]]] = [:]

        for repPos in 0..<allReps.count {
            let rep = allReps[repPos]
            if rep.length <= 8 {
                exactShortByText[rep.text] = repPos
            }
            if rep.length >= 9 {
                longRepsByLengthAndFirst[rep.length, default: [:]][rep.chars[0], default: []].append(repPos)
            }
        }

        var deletionChars: [Character] = []
        deletionChars.reserveCapacity(16)
        for repPos in 0..<allReps.count {
            let rep = allReps[repPos]
            guard rep.length <= 9 else { continue }
            let len = rep.length
            for skip in 0..<len {
                // Skip identical adjacent characters to avoid generating duplicate deletion keys
                if skip > 0 && rep.chars[skip] == rep.chars[skip - 1] { continue }
                deletionChars.removeAll(keepingCapacity: true)
                if skip > 0 { deletionChars.append(contentsOf: rep.chars[0..<skip]) }
                if skip + 1 < len { deletionChars.append(contentsOf: rep.chars[(skip + 1)..<len]) }
                let delKey = String(deletionChars)

                if let shorterPos = exactShortByText[delKey] {
                    checkTypoPair(allReps[shorterPos], rep, maxDist: 1)
                }
                if len <= 8 {
                    byDeletion[delKey, default: []].append(repPos)
                }
            }
        }

        for (_, bucket) in byDeletion where bucket.count >= 2 {
            for i in 0..<bucket.count {
                let a = allReps[bucket[i]]
                for j in (i + 1)..<bucket.count {
                    checkTypoPair(a, allReps[bucket[j]], maxDist: 1)
                }
            }
        }

        // 3b. Distance-2 banded evaluation for long tags (`lenA >= 9`, `lenB in lenA...(lenA + 2)`),
        // bucketed by length and first character so only compatible prefixes are compared.
        let longLengths = longRepsByLengthAndFirst.keys.sorted()
        for lenA in longLengths {
            guard let groupsA = longRepsByLengthAndFirst[lenA] else { continue }
            for delta in 0...2 {
                let lenB = lenA + delta
                guard let groupsB = longRepsByLengthAndFirst[lenB] else { continue }

                for (firstCharA, listA) in groupsA {
                    // Same first character
                    if let sameFirstB = groupsB[firstCharA] {
                        for aIdx in 0..<listA.count {
                            let a = allReps[listA[aIdx]]
                            let startB = (delta == 0) ? (aIdx + 1) : 0
                            for bIdx in startB..<sameFirstB.count {
                                checkTypoPair(a, allReps[sameFirstB[bIdx]], maxDist: 2)
                            }
                        }
                    }

                    // Transposed first two characters (`a[0] == b[1] && a[1] == b[0]`, `a[0] != a[1]`)
                    for aPos in listA {
                        let a = allReps[aPos]
                        let secondCharA = a.chars[1]
                        guard secondCharA != firstCharA else { continue }
                        // For `delta == 0`, only inspect one direction (`firstCharA < secondCharA`)
                        if delta == 0 && !(firstCharA < secondCharA) { continue }
                        guard let swappedFirstB = groupsB[secondCharA] else { continue }
                        for bPos in swappedFirstB {
                            let b = allReps[bPos]
                            if b.chars[1] == firstCharA {
                                checkTypoPair(a, b, maxDist: 2)
                            }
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

        // Precompute `variantAssignmentCount` once before sorting (Schwartzian transform)
        let scored = groups.map { (group: $0, impact: $0.variantAssignmentCount) }
        return scored.sorted { lhs, rhs in
            if lhs.impact != rhs.impact {
                return lhs.impact > rhs.impact
            }
            return lhs.group.suggestedCanonical.localizedCaseInsensitiveCompare(rhs.group.suggestedCanonical) == .orderedAscending
        }.map(\.group)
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
        var prevPrev: [Int] = []
        var prev: [Int] = []
        var curr: [Int] = []
        return damerauLevenshtein(a, b, maxDistance: maxDistance, prevPrev: &prevPrev, prev: &prev, curr: &curr)
    }

    /// Banded Optimal String Alignment (Damerau-Levenshtein) using O(L) fast path for `maxDistance <= 1`
    /// and banded diagonal evaluation (`width = 2 * maxDistance + 1`) with reusable scratch buffers otherwise.
    private static func damerauLevenshtein(
        _ a: [Character],
        _ b: [Character],
        maxDistance: Int,
        prevPrev: inout [Int],
        prev: inout [Int],
        curr: inout [Int]
    ) -> Int {
        let m = a.count
        let n = b.count
        let inf = maxDistance + 1
        guard maxDistance >= 0 else { return inf }
        if abs(m - n) > maxDistance { return inf }
        if m == 0 { return n }
        if n == 0 { return m }
        if maxDistance == 0 { return a == b ? 0 : 1 }

        // Exact O(L) zero-allocation check for `maxDistance == 1`
        if maxDistance == 1 {
            let minLen = min(m, n)
            var i = 0
            while i < minLen && a[i] == b[i] {
                i += 1
            }
            if i == minLen {
                return abs(m - n)
            }
            if m == n {
                // Single substitution at `i`
                var k = i + 1
                while k < m && a[k] == b[k] { k += 1 }
                if k == m { return 1 }
                // Adjacent transposition at `(i, i + 1)`
                if i + 1 < m && a[i] == b[i + 1] && a[i + 1] == b[i] {
                    var t = i + 2
                    while t < m && a[t] == b[t] { t += 1 }
                    if t == m { return 1 }
                }
                return 2
            } else if m > n {
                // Single deletion from `a` at `i`
                var k = i
                while k < n && a[k + 1] == b[k] { k += 1 }
                return k == n ? 1 : 2
            } else {
                // Single insertion into `a` (deletion from `b`) at `i`
                var k = i
                while k < m && a[k] == b[k + 1] { k += 1 }
                return k == m ? 1 : 2
            }
        }

        // Banded diagonal DP (`width = 2 * maxDistance + 1`) reusing caller's scratch buffers
        let required = n + 1
        if prevPrev.count < required {
            prevPrev = [Int](repeating: inf, count: required)
            prev = [Int](repeating: inf, count: required)
            curr = [Int](repeating: inf, count: required)
        }

        let initHigh = min(n, maxDistance)
        for j in 0...initHigh {
            prev[j] = j
        }
        if initHigh + 1 <= n {
            prev[initHigh + 1] = inf
        }

        for i in 1...m {
            let jLow = max(1, i - maxDistance)
            let jHigh = min(n, i + maxDistance)

            if jLow == 1 {
                curr[0] = i
            } else {
                curr[jLow - 1] = inf
            }
            if jHigh < n {
                curr[jHigh + 1] = inf
            }

            var rowMin = (jLow == 1) ? i : inf
            let ai = a[i - 1]
            let aiPrev: Character? = i > 1 ? a[i - 2] : nil

            for j in jLow...jHigh {
                let cost = (ai == b[j - 1]) ? 0 : 1
                var best = min(
                    prev[j] + 1,        // deletion
                    curr[j - 1] + 1,    // insertion
                    prev[j - 1] + cost  // substitution
                )
                if let aiPrev, j > 1 && ai == b[j - 2] && aiPrev == b[j - 1] {
                    best = min(best, prevPrev[j - 2] + 1) // adjacent transposition
                }
                curr[j] = best
                if best < rowMin { rowMin = best }
            }

            if rowMin > maxDistance { return inf }
            swap(&prevPrev, &prev)
            swap(&prev, &curr)
        }

        return prev[n] <= maxDistance ? prev[n] : inf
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
}
