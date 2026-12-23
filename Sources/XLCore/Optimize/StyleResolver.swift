// The selection of STYLE-003 → an edit of `xl/styles.xml` (ADR-0014, design 5.2 §3). Pure and linear, as `BookResolver`:
// the same basis and the same selection give the same edit, whatever order the modules or the clicks came in. The merge
// of equal names (STYLE-002) is not here yet; the Planner refuses it.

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

    /// nil: the basis contradicts itself, an optimizer error.
    init?(_ selection: StyleSelection) {
        guard Self.isConsistent(selection.basis) else { return nil }
        self.selection = selection
    }

    func resolve() -> Resolution {
        var cut: [UInt32] = []
        if selection.unusedNames != nil {
            for (position, name) in basis.names.enumerated() where name.isUnused { cut.append(UInt32(position)) }
        }
        guard let id = selection.unusedNames, !cut.isEmpty else {
            return Resolution(changes: [], outcome: StyleOutcome(unusedNames: 0, mergedNames: 0, removedSamples: 0))
        }
        let samples = samplesLosing(cut)
        let edit = StyleSheetEdit(
            names: IndexedCut(total: basis.names.count, indices: cut),
            samples: samples.isEmpty ? nil : IndexedCut(total: basis.samples, indices: samples),
            sampleMoves: moves(removing: samples))
        return Resolution(
            changes: [Change(part: basis.part, action: .editStyles(edit), opportunity: id)],
            outcome: StyleOutcome(unusedNames: cut.count, mergedNames: 0, removedSamples: samples.count))
    }

    /// The samples that lose the last of their names and that no format is on, sorted. One without a name in the source
    /// stays.
    private func samplesLosing(_ cut: [UInt32]) -> [UInt32] {
        var left = [Int](repeating: 0, count: basis.samples)
        for name in basis.names { left[Int(name.sample)] += 1 }
        var gone: [UInt32] = []
        for position in cut {
            let sample = basis.names[Int(position)].sample
            left[Int(sample)] -= 1
            if left[Int(sample)] == 0, basis.formatsBySample[Int(sample)] == 0 { gone.append(sample) }
        }
        return gone.sorted()
    }

    /// New number = old number − how many samples go before it. nil: none changes.
    private func moves(removing gone: [UInt32]) -> NumberMoves? {
        guard let first = gone.first else { return nil }
        let removed = Set(gone)
        var moves: [NumberMove] = []
        // by the source, the names this plan cuts included
        var expected = 0
        var before: UInt32 = 0
        for sample in first..<UInt32(basis.samples) {
            if removed.contains(sample) {
                before += 1
            } else {
                moves.append(NumberMove(old: sample, new: sample - before))
                expected += Int(basis.formatsBySample[Int(sample)])
            }
        }
        guard !moves.isEmpty else { return nil }
        for name in basis.names where name.sample > first && !removed.contains(name.sample) { expected += 1 }
        return NumberMoves(moves: moves, expected: expected)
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
        for name in basis.names {
            guard Int(name.sample) < basis.samples else { return false }
            // sample 0 is that of every format without a number
            if name.isUnused, name.sample == 0 || basis.formatsBySample[Int(name.sample)] > 0 { return false }
            if name.sample == 0, name.twin?.canGo == true { return false }
            if !name.isUnused { hasUsed = true }
        }
        // no Excel file has been seen with an empty list of names
        return hasUsed
    }
}
