// The selection of STYLE-003 and STYLE-002 → an edit of `xl/styles.xml` (ADR-0014, design 5.2 §3). Pure and linear, as
// `BookResolver`: the same basis and the same selection give the same edit, whatever order the modules or the clicks
// came in.

/// What the selected opportunities ask of the styles together: the one basis and who asked for what.
struct StyleSelection: Sendable, Equatable {
    let basis: StyleBasis
    let unusedNames: OpportunityID?
    let equalNames: OpportunityID?

    /// Sorted.
    var owners: [OpportunityID] { [unusedNames, equalNames].compactMap(\.self).sorted() }
}

struct StyleResolver: Sendable {
    struct Change: Sendable, Equatable {
        let part: PartName
        let action: PartAction
        /// Whose cuts and numbers these are, for the shares of the saving.
        let opportunity: OpportunityID
    }

    struct Resolution: Sendable, Equatable {
        let changes: [Change]
        let outcome: StyleOutcome
    }

    private let selection: StyleSelection
    private var basis: StyleBasis { selection.basis }
    private let namesBySample: [Int]

    /// nil: the basis contradicts itself, an optimizer error.
    init?(_ selection: StyleSelection) {
        guard Self.isConsistent(selection.basis) else { return nil }
        self.selection = selection
        var names = [Int](repeating: 0, count: selection.basis.samples)
        for name in selection.basis.names { names[Int(name.sample)] += 1 }
        namesBySample = names
    }

    /// One change for each operation that takes something: their cuts and numbers do not overlap, and the Planner
    /// joins them into one edit of the part.
    func resolve() -> Resolution {
        var unused = [Bool](repeating: false, count: basis.names.count)
        if selection.unusedNames != nil {
            for (position, name) in basis.names.enumerated() where name.isUnused { unused[position] = true }
        }
        let receivers = selection.equalNames == nil ? [:] : receivers(without: unused)
        var merged = [Bool](repeating: false, count: basis.names.count)
        for (position, name) in basis.names.enumerated() {
            guard !unused[position], let twin = name.twin, twin.canGo, let best = receivers[twin.look],
                best != position
            else { continue }
            merged[position] = true
        }
        let nothing = Resolution(changes: [], outcome: StyleOutcome(unusedNames: 0, mergedNames: 0, removedSamples: 0))
        guard unused.contains(true) || merged.contains(true) else { return nothing }

        // a sample goes with the last of its names; one without a name in the source stays
        var left = [Int](repeating: 0, count: basis.samples)
        /// The receiver of the sample that loses its names to the merge; its formats go where that one is.
        var into = [UInt32?](repeating: nil, count: basis.samples)
        for name in basis.names { left[Int(name.sample)] += 1 }
        var lost = [Bool](repeating: false, count: basis.samples)
        for (position, name) in basis.names.enumerated() where unused[position] || merged[position] {
            left[Int(name.sample)] -= 1
            lost[Int(name.sample)] = true
            if merged[position], let twin = name.twin, let best = receivers[twin.look] {
                into[Int(name.sample)] = basis.names[best].sample
            }
        }
        let gone = (0..<basis.samples).filter { sample in
            lost[sample] && left[sample] == 0 && (basis.formatsBySample[sample] == 0 || into[sample] != nil)
        }.map { UInt32($0) }

        let moves = moves(removing: gone, into: into)
        var changes: [Change] = []
        func add(_ id: OpportunityID, names: [UInt32], samples: [UInt32], moves: [NumberMove]) {
            guard !names.isEmpty else { return }
            let count = moves.reduce(0) { $0 + expected(of: $1.old) }
            let edit = StyleSheetEdit(
                names: IndexedCut(total: basis.names.count, indices: names),
                samples: samples.isEmpty ? nil : IndexedCut(total: basis.samples, indices: samples),
                sampleMoves: moves.isEmpty ? nil : NumberMoves(moves: moves, expected: count))
            changes.append(Change(part: basis.part, action: .editStyles(edit), opportunity: id))
        }
        let unusedCut = (0..<basis.names.count).filter { unused[$0] }.map { UInt32($0) }
        let mergedCut = (0..<basis.names.count).filter { merged[$0] }.map { UInt32($0) }
        // a sample that both took the names of is the merge's
        let mergedSamples = gone.filter { sample in
            mergedCut.contains { basis.names[Int($0)].sample == sample }
        }
        let unusedSamples = gone.filter { !mergedSamples.contains($0) }
        // the numbers that only move up are STYLE-003's when it is selected: without it they would not move
        let shifts = moves.filter { !$0.isMerge }
        if let id = selection.unusedNames {
            add(id, names: unusedCut, samples: unusedSamples, moves: unusedCut.isEmpty ? [] : shifts)
        }
        if let id = selection.equalNames {
            add(
                id, names: mergedCut, samples: mergedSamples,
                moves: moves.filter { $0.isMerge } + (unusedCut.isEmpty ? shifts : []))
        }
        let normal = Set(basis.names.filter(\.isNormal).map(\.sample))
        let mergesIntoNormal = gone.contains { sample in
            basis.formatsBySample[Int(sample)] > 0 && into[Int(sample)].map(normal.contains) == true
        }
        return Resolution(
            changes: changes,
            outcome: StyleOutcome(
                unusedNames: unusedCut.count, mergedNames: mergedCut.count, removedSamples: gone.count,
                mergesIntoNormal: mergesIntoNormal))
    }

    /// The position of the name that stays of each look, among those `unused` leaves.
    private func receivers(without unused: [Bool]) -> [UInt32: Int] {
        var best: [UInt32: (rank: UInt32, position: Int)] = [:]
        for (position, name) in basis.names.enumerated() where !unused[position] {
            guard let twin = name.twin else { continue }
            if let held = best[twin.look], held.rank < twin.rank { continue }
            best[twin.look] = (twin.rank, position)
        }
        return best.mapValues(\.position)
    }

    /// New number = old number − how many samples go before it; the formats of one that goes take that of the sample
    /// that stays for it. Sorted by the old number.
    private func moves(removing gone: [UInt32], into: [UInt32?]) -> [NumberMove] {
        guard let first = gone.first else { return [] }
        var isGone = [Bool](repeating: false, count: basis.samples)
        for sample in gone { isGone[Int(sample)] = true }
        var newNumber = [UInt32](repeating: 0, count: basis.samples)
        var before: UInt32 = 0
        for sample in 0..<basis.samples {
            if isGone[sample] { before += 1 } else { newNumber[sample] = UInt32(sample) - before }
        }
        var moves: [NumberMove] = []
        for sample in first..<UInt32(basis.samples) {
            if !isGone[Int(sample)] {
                moves.append(NumberMove(old: sample, new: newNumber[Int(sample)]))
            } else if basis.formatsBySample[Int(sample)] > 0, let target = into[Int(sample)] {
                moves.append(NumberMove(old: sample, new: newNumber[Int(target)], isMerge: true))
            }
        }
        return moves
    }

    /// How many numbers of the source are `sample`, those of cut names too.
    private func expected(of sample: UInt32) -> Int {
        Int(basis.formatsBySample[Int(sample)]) + namesBySample[Int(sample)]
    }

    // MARK: - The basis

    /// What the resolver relies on. A wrong number here would cut a style that cells are on.
    private static func isConsistent(_ basis: StyleBasis) -> Bool {
        guard !basis.part.isPackageMetadata, UInt32(exactly: basis.samples) != nil,
            UInt32(exactly: basis.names.count) != nil, basis.formatsBySample.count == basis.samples, basis.formats >= 0
        else { return false }
        // so that no sum of them overflows
        var written = 0
        for count in basis.formatsBySample {
            written += Int(count)
            guard written <= basis.formats else { return false }
        }
        var hasUsed = false
        var ranks: Set<UInt32> = []
        for name in basis.names {
            guard Int(name.sample) < basis.samples else { return false }
            // sample 0 is that of every format without a number
            if name.isUnused, name.sample == 0 || basis.formatsBySample[Int(name.sample)] > 0 { return false }
            if name.sample == 0, name.twin?.canGo == true { return false }
            // one order among the names that look alike
            if let twin = name.twin, !ranks.insert(twin.rank).inserted { return false }
            if !name.isUnused { hasUsed = true }
        }
        // no Excel file has been seen with an empty list of names
        return hasUsed
    }
}
