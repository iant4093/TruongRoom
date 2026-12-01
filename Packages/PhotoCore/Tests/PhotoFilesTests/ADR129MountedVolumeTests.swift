import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoFiles

/// ADR-129 item 6(e) (orchestrator 2026-11-08, RU-6): a recorded Lightroom path is looked at only when its volume is
/// mounted, local and not an automounter or network volume, decided from the mounted-volume list alone.
struct ADR129MountedVolumeTests {
    static let snapshot = MountedVolumeSnapshot(volumes: [
        MountedVolume(mountPoint: "/", fileSystemType: "apfs", isLocal: true),
        MountedVolume(mountPoint: "/System/Volumes/Data", fileSystemType: "apfs", isLocal: true),
        MountedVolume(mountPoint: "/Volumes/Card", fileSystemType: "exfat", isLocal: true),
        MountedVolume(mountPoint: "/Volumes/Share", fileSystemType: "smbfs", isLocal: false),
        MountedVolume(mountPoint: "/Volumes/Mapped", fileSystemType: "autofs", isLocal: true),
        MountedVolume(mountPoint: "/Network/Servers", fileSystemType: "autofs", isLocal: true),
    ])

    @Test func lexicalNormalizationNeverClimbsAboveTheRoot() {
        #expect(MountedVolumeSnapshot.lexicallyNormalized("/a/./b//c/../d/") == "/a/b/d")
        #expect(MountedVolumeSnapshot.lexicallyNormalized("/") == "/")
        #expect(MountedVolumeSnapshot.lexicallyNormalized("/a/../..") == nil)
        #expect(MountedVolumeSnapshot.lexicallyNormalized("relative/path") == nil)
        #expect(MountedVolumeSnapshot.lexicallyNormalized("/a\u{0}b") == nil)
    }

    @Test func pathsOnTheSystemVolumeAndAMountedLocalVolumeMayBeProbed() {
        #expect(Self.snapshot.allowsProbe(atPath: "/Users/someone/Pictures/2024"))
        #expect(Self.snapshot.allowsProbe(atPath: "/Volumes/Card/DCIM/100CANON"))
        #expect(Self.snapshot.allowsProbe(atPath: "/Volumes/Card"))
    }

    @Test func aMissingVolumeIsOfflineWithoutAnyLookup() {
        #expect(!Self.snapshot.allowsProbe(atPath: "/Volumes/Missing Drive/Photos"))
        #expect(!Self.snapshot.allowsProbe(atPath: "/Volumes/CardOther/x"), "a name that only starts like a mounted volume")
        #expect(!Self.snapshot.allowsProbe(atPath: "/Volumes/Card/../Missing/x"), "normalized before the check")
    }

    @Test func automounterAndNetworkVolumesAreNeverProbed() {
        #expect(!Self.snapshot.allowsProbe(atPath: "/net/host.invalid/share"))
        #expect(!Self.snapshot.allowsProbe(atPath: "/Network/Servers/host.invalid/share"))
        #expect(!Self.snapshot.allowsProbe(atPath: "/automount/x"))
        #expect(!Self.snapshot.allowsProbe(atPath: "/Volumes/Share/Photos"), "a mounted SMB volume reads over the network")
        #expect(!Self.snapshot.allowsProbe(atPath: "/Volumes/Mapped/Photos"), "an automounter trigger")
        #expect(!Self.snapshot.allowsProbe(atPath: "smb://host.invalid/share"), "not an absolute path")
    }

    @Test func anEmptyListAllowsOnlyPathsOutsideVolumesAndTheAutomounter() {
        let empty = MountedVolumeSnapshot(volumes: [])
        #expect(empty.allowsProbe(atPath: "/Users/someone/Pictures"))
        #expect(!empty.allowsProbe(atPath: "/Volumes/Card/x"))
        #expect(!empty.allowsProbe(atPath: "/net/host/x"))
    }

    /// The real list (getfsstat, MNT_NOWAIT) on this Mac: it holds the system volume and every entry has a mount point.
    @Test func theRealListHoldsTheSystemVolume() {
        let real = LightroomStaging().mountedVolumes()
        #expect(real.volumes.contains { $0.mountPoint == "/" })
        #expect(real.volumes.allSatisfy { $0.mountPoint.hasPrefix("/") && !$0.fileSystemType.isEmpty })
        #expect(real.allowsProbe(atPath: NSTemporaryDirectory()))
        #expect(!real.allowsProbe(atPath: "/Volumes/TR-no-such-volume-\(UUID().uuidString)/x"))
    }

    // MARK: ADR-129 item 6(g): privacy-protected locations

    static let access = RecordedPathAccess(homeDirectory: "/Users/me", entitledFolders: ["/Users/me/Pictures"],
                                           grantedFolders: ["/Users/me/Desktop/Granted Catalog"])

    @Test func protectedLocationsAreNeverProbedWithoutAccess() {
        for (path, name) in [("/Users/me/Desktop/Shoot", "desktop"), ("/Users/me/Documents/x", "documents"), ("/Users/me/Downloads/x", "downloads"),
                             ("/Users/me/Movies/x", "movies"), ("/Users/me/Music/x", "music"),
                             ("/Users/me/Library/Mobile Documents/com~apple~CloudDocs/x", "icloud"),
                             ("/Users/me/Library/CloudStorage/Drive/x", "cloud-storage"), ("/Users/me/Library/Containers/other/x", "app-data"),
                             ("/Users/other/Pictures/x", "other-home"), ("/Volumes/Card/DCIM", "volume"),
                             ("/Users/me/Pictures/Photos Library.photoslibrary/originals", "photos-library")] {
            let decision = Self.access.decision(forPath: path)
            #expect(!decision.allowed, "\(path)")
            #expect(decision.probeClass == "protected-\(name)", "\(path): \(decision.probeClass)")
        }
    }

    @Test func grantedEntitledAndSystemPathsMayBeProbed() {
        #expect(Self.access.decision(forPath: "/Users/me/Desktop/Granted Catalog/originals/RootB") == (true, "granted"))
        #expect(Self.access.decision(forPath: "/Users/me/Pictures/2024/Trip") == (true, "entitled"))
        #expect(Self.access.decision(forPath: "/Users/me/Photos-elsewhere") == (true, "home-other"))
        #expect(Self.access.decision(forPath: "/Users/Shared/Photos") == (true, "system-volume"))
        #expect(Self.access.decision(forPath: "/private/tmp/x") == (true, "system-volume"))
        #expect(!Self.access.decision(forPath: "/Users/me/Desktop/Granted Catalog/../Other").allowed, "normalized before the check")
    }

    @Test func aGrantAddedForThePreviewCoversItsFolderOnly() {
        let granted = Self.access.granting("/Users/me/Documents/LR")
        #expect(granted.decision(forPath: "/Users/me/Documents/LR/originals").allowed)
        #expect(!granted.decision(forPath: "/Users/me/Documents/LRX").allowed, "a sibling sharing the prefix")
    }

    @Test func theRealAccessUsesTheAccountsHomeNotTheContainer() {
        let real = LightroomStaging(entitledFolders: []).recordedPathAccess()
        #expect(real.homeDirectory?.hasPrefix("/") == true)
        #expect(real.homeDirectory?.contains("/Library/Containers/") == false)
    }
}

