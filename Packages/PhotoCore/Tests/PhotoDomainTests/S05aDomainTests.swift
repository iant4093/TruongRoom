import Foundation
import PhotoDomain
import Testing

/// T1 (S05a brief section 5.1): flag, rating and label values, their stored and intent forms,
/// and the labels that state a batch's scope with immutable counts.
@Suite("S05a domain values: flags, ratings, color labels")
struct S05aDomainTests {
    @Test("T1: stored encodings match the v4 columns (pick −1/0/1, rating 0…5, label slots)")
    func storedEncodings() throws {
        #expect(Pick.rejected.rawValue == -1 && Pick.unflagged.rawValue == 0 && Pick.picked.rawValue == 1)
        #expect(Pick.allCases.map(\.storedValue) == ["rejected", "unflagged", "picked"])
        for pick in Pick.allCases { #expect(Pick(storedValue: pick.storedValue) == pick) }
        #expect(Pick(storedValue: "flagged") == nil)
        #expect(Rating.all.map(\.stars) == [0, 1, 2, 3, 4, 5])
        #expect(caughtPhotoError { _ = try Rating(6) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try Rating(-1) }?.code == .invalidInput)
        #expect(ColorLabel.allCases.map(\.rawValue) == ["none", "red", "yellow", "green", "blue", "purple"])
        // Never color-only: every slot has a distinct letter.
        let initials = ColorLabel.allCases.filter { $0 != .none }.map(\.initial)
        #expect(initials == ["R", "Y", "G", "B", "P"] && Set(initials).count == 5)
        #expect((6...9).map { ColorLabel.forDigit($0) } == [.red, .yellow, .green, .blue])
        #expect(ColorLabel.forDigit(5) == nil && ColorLabel.forDigit(0) == nil, "purple has no key")
        #expect(PhotoMetadata.unmarked == PhotoMetadata(pick: .unflagged, rating: .none, colorLabel: .none))
    }

    @Test("T1: a metadata value round-trips through field + stored value and sorted-key intent JSON")
    func valueRoundTrip() throws {
        var values: [MetadataValue] = Pick.allCases.map { .pick($0) }
        values += Rating.all.map { .rating($0) }
        values += ColorLabel.allCases.map { .colorLabel($0) }
        for value in values {
            #expect(try MetadataValue(field: value.field, storedValue: value.storedValue) == value)
            let json = try CanonicalJSON.encode(value)
            #expect(try JSONDecoder().decode(MetadataValue.self, from: json) == value)
        }
        #expect(String(decoding: try CanonicalJSON.encode(MetadataValue.rating(try Rating(3))), as: UTF8.self) == #"{"field":"rating","value":"3"}"#)
        #expect(caughtPhotoError { _ = try MetadataValue(field: .rating, storedValue: "6") }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try MetadataValue(field: .rating, storedValue: "03") }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try MetadataValue(field: .colorLabel, storedValue: "orange") }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try MetadataValue(field: .pick, storedValue: "1") }?.code == .invalidInput)
        #expect((try? JSONDecoder().decode(MetadataValue.self, from: Data(#"{"field":"rating","value":"9"}"#.utf8))) == nil)
    }

    @Test("T1: applying a value changes exactly its field; holds() detects an unchanged item")
    func applyAndHolds() throws {
        let start = PhotoMetadata(pick: .picked, rating: try Rating(2), colorLabel: .blue)
        let rated = MetadataValue.rating(try Rating(4)).applied(to: start)
        #expect(rated == PhotoMetadata(pick: .picked, rating: try Rating(4), colorLabel: .blue))
        #expect(MetadataValue.colorLabel(.blue).holds(in: start))
        #expect(!MetadataValue.colorLabel(.red).holds(in: start))
        #expect(MetadataValue.pick(.picked).holds(in: start) && !MetadataValue.pick(.rejected).holds(in: start))
    }

    @Test("T1: labels state the scope with immutable counts (documents 02/15)")
    func labels() throws {
        let three = MetadataValue.rating(try Rating(3))
        #expect(MetadataLabels.batch(three, count: 50) == "Rating 3 Stars (50 Photos)")
        #expect(MetadataLabels.event(three, count: 50) == "Rating 3 Stars (batch of 50)")
        #expect(MetadataLabels.batch(three, count: 1) == "Rating 3 Stars (1 Photo)")
        #expect(MetadataLabels.event(three, count: 1) == "Rating 3 Stars")
        #expect(MetadataValue.rating(try Rating(1)).label == "Rating 1 Star")
        #expect(MetadataValue.rating(.none).label == "Rating Cleared")
        #expect(MetadataValue.colorLabel(.red).label == "Color Label Red")
        #expect(MetadataValue.pick(.picked).label == "Flag Picked" && MetadataValue.pick(.rejected).label == "Flag Rejected")
        #expect(MetadataLabels.undo(MetadataLabels.batch(.colorLabel(.red), count: 50)) == "Undo Color Label Red (50 Photos)")
        #expect(MetadataLabels.feedback(three, count: 50) == "Rated 50 photos: 3 stars")
        #expect(MetadataLabels.feedback(.pick(.picked), count: 1) == "Flagged 1 photo as picked")
        #expect(MetadataLabels.feedback(.colorLabel(.green), count: 2) == "Labeled 2 photos green")
    }

    @Test("T1: accessibility text is never color-only")
    func accessibility() throws {
        #expect(PhotoMetadata(pick: .picked, rating: try Rating(3), colorLabel: .red).accessibilityText == "picked, 3 of 5 stars, red label")
        #expect(PhotoMetadata(pick: .rejected).accessibilityText == "rejected")
        #expect(PhotoMetadata.unmarked.accessibilityText == "")
        #expect(PhotoMetadata(rating: try Rating(5)).rating.starText == "★★★★★")
    }

    @Test("T1: a metadata step creates a revision; batch item statuses state whether the head moved")
    func historyAndStatuses() {
        #expect(HistoryAction.metadata.createsRevision && HistoryAction.metadata.rawValue == "metadata")
        #expect(BatchItemStatus.allCases.filter(\.movesHead) == [.applied, .reverted, .reapplied])
        #expect(EditCommandKind.metadataSet == "metadata.set" && EditCommandKind.batchUndo == "batch.undo" && EditCommandKind.batchRedo == "batch.redo")
        #expect(BatchKindName.metadataSet == "metadata.set")
    }
}
