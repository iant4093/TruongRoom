import Foundation
import Testing
import PhotoDomain

/// D4 (domain part): the closed code list, retryability and path-free diagnostics.
@Suite("PhotoError contract")
struct PhotoErrorTests {
    @Test("Exactly the 14 document 26 codes")
    func closedCodeList() {
        #expect(PhotoErrorCode.allCases.map(\.rawValue) == [
            "sourceUnavailable", "permissionDenied", "unsupportedFormat", "unsupportedOperation",
            "missingProfile", "missingModel", "invalidInput", "integrityFailure", "staleGeneration",
            "cancelled", "diskFull", "ioFailure", "databaseFailure", "resourceUnavailable",
        ])
    }

    @Test("Every code has a default retryability; explicit retryability wins")
    func retryability() {
        #expect(PhotoErrorCode.resourceUnavailable.defaultRetryability == .transient)
        #expect(PhotoErrorCode.diskFull.defaultRetryability == .afterUserAction)
        #expect(PhotoErrorCode.integrityFailure.defaultRetryability == .permanent)
        for code in PhotoErrorCode.allCases {
            let error = PhotoError(code, safeDiagnostic: "x")
            #expect(error.retryability == code.defaultRetryability)
        }
        #expect(PhotoError(.databaseFailure, retryability: .transient, safeDiagnostic: "x").retryability == .transient)
    }

    @Test("An operation ID is always present and can be re-attributed")
    func operationIdentity() {
        let error = PhotoError(.ioFailure, safeDiagnostic: "x")
        let operation = OperationID()
        let command = CommandID()
        let attributed = error.attributed(to: operation, commandID: command)
        #expect(attributed.operationID == operation)
        #expect(attributed.commandID == command)
        #expect(attributed.code == .ioFailure)
        #expect(error.operationID != operation)
    }

    @Test("Diagnostics never carry paths or quoted file names", arguments: [
        "open failed for /Users/someone/Pictures/Secret Trip/IMG_0001.CR3",
        "copy of “My Private Catalog.trcat” failed",
        "bookmark file:///Volumes/Card/DCIM failed",
        "folder ~/Desktop/private failed",
        "quoted \"/tmp/x y\" failed",
    ])
    func diagnosticsArePathFree(message: String) {
        let url = URL(fileURLWithPath: "/Users/someone/Pictures/Secret Trip/IMG_0001.CR3")
        let error = PhotoError(.sourceUnavailable, safeDiagnostic: message + " " + url.path)
        #expect(!error.safeDiagnostic.contains("/Users"))
        #expect(!error.safeDiagnostic.contains("Pictures/"))
        #expect(!error.safeDiagnostic.contains("My Private Catalog"))
        #expect(!error.safeDiagnostic.contains("Desktop/private"))
        #expect(!error.safeDiagnostic.contains("file:"))
        #expect(!error.description.contains("/Users"))
    }

    @Test("Plain diagnostics are kept")
    func plainDiagnosticsKept() {
        let error = PhotoError(.diskFull, safeDiagnostic: "write catalog manifest failed: ENOSPC (28)")
        #expect(error.safeDiagnostic == "write catalog manifest failed: ENOSPC (28)")
    }
}
