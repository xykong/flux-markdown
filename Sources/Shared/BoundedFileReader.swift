import CommonCrypto
import Darwin
import Foundation
import os.log

/// Errors thrown when a confirmed destination changes or collides before publication (Q22-01, R41 F-05).
enum DestinationPublicationError: LocalizedError, Equatable {
    case destinationAlreadyExists
    case destinationChanged
    /// A concurrent save collided during replacement and could not be cleanly swapped back onto
    /// `destinationURL`; `preservedURL` holds the exact displaced bytes locally (either as a visible
    /// sibling or in a hidden staging file when sibling preservation also failed).
    case destinationChangedPreservingFile(URL, isHiddenStaging: Bool)
    case protectedInputCollision

    var preservedConflictFileURL: URL? {
        if case .destinationChangedPreservingFile(let url, _) = self { return url }
        return nil
    }

    var isPreservedConflictHidden: Bool {
        if case .destinationChangedPreservingFile(_, let isHidden) = self { return isHidden }
        return false
    }

    var isDestinationChangedConflict: Bool {
        switch self {
        case .destinationChanged, .destinationChangedPreservingFile:
            return true
        case .destinationAlreadyExists, .protectedInputCollision:
            return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .destinationAlreadyExists:
            return "A file already exists at the destination."
        case .destinationChanged:
            return "The destination file changed after confirmation."
        case .destinationChangedPreservingFile:
            // Privacy: never include local file paths in error descriptions / diagnostics (R41 F-05).
            return "The destination file changed after confirmation. The other saved version was preserved locally."
        case .protectedInputCollision:
            return "The destination collides with a protected input file."
        }
    }
}

/// Captures the destination's filesystem state at user confirmation so delayed publication
/// can use exclusive creation or identity-checked replacement instead of blindly overwriting
/// an unrelated file created or modified after the user's choice (Q22-01).
enum DestinationExpectation: Equatable, Sendable {
    case mustNotExist
    case replaceExisting(BoundedFileReader.FileRevisionSnapshot)
    /// Existing target observed off-main after panel return without revision-bound replacement consent (Q27-01).
    case unconfirmedExisting(BoundedFileReader.FileRevisionSnapshot)
    case allowOverwrite
    case captureTimedOut

    /// Captures the current leaf state via `lstat` (without following leaf symlinks).
    static func capture(at url: URL) -> DestinationExpectation {
        var st = stat()
        let rc = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.lstat(path, &st)
        }
        if rc == 0 {
            return .replaceExisting(BoundedFileReader.FileRevisionSnapshot(st))
        }
        return .mustNotExist
    }
}

/// Atomic file writes without a 0o644→chmod TOCTOU window, with optional exclusive /
/// identity-checked destination publication (Q22-01).
enum PrivateFileWriter {
    /// Optional test seam for intercepting `lstatRevision` calls (e.g. verifying zero main-thread
    /// metadata syscalls during spill watchdogs and quit cancellation, H26-20).
    static var lstatRevisionProviderForTesting: ((URL) -> BoundedFileReader.FileRevisionSnapshot?)?
    /// Optional test seam invoked after pre-check `lstat` and immediately before atomic `RENAME_SWAP`
    /// replacement to exercise concurrent independent saves inside the TOCTOU window (QS-01).
    static var beforeReplaceExchangeHookForTesting: ((URL) -> Void)?
    /// Optional test seam invoked immediately after publication and before post-publication byte/revision
    /// verification to exercise same-length in-place edits by independent writers (QS-02).
    static var afterPublishBeforeRevisionVerifyHookForTesting: ((URL) -> Void)?
    /// Optional test seam simulating filesystems without `RENAME_SWAP` support (`ENOTSUP`) (QS-01).
    static var forceAtomicExchangeUnsupportedForTesting = false
    /// Optional test seam injecting rollback swap-back failures during conflict recovery (QS-01).
    static var rollbackSwapHookForTesting: ((URL, URL) -> Int32?)?
    /// Optional test seam injecting conflict-preservation move failures (QS-01).
    static var preserveDisplacedHookForTesting: ((URL, URL) -> Bool?)?
    /// Records the last conflict-preserved sibling URL moved out of staging when swap-back could not
    /// restore the displaced independent save directly to `destinationURL` (QS-01).
    static var lastPreservedConflictURLForTesting: URL?

    /// Optional test seam invoked immediately before post-publication exact-byte and revision
    /// verification to exercise post-publication external replacement or removal races (R50 Host F-01).
    static var beforeVerifyPublishedBytesHookForTesting: ((URL) -> Void)?

    /// Verifies that an atomic publication STILL holds the exact expected bytes at `url` with a
    /// stable bracketing `lstat` revision AFTER `writeAtomicWithExpectation` returned — even when
    /// `returnedRevision` is non-nil (R44 Host F-02, R45 Host F-02/F-06, R50 Host F-01).
    /// Returns the freshly verified stable file revision, or `nil` if the destination is missing,
    /// unreadable, mismatched, shifted during readback, or no longer matches `returnedRevision`.
    static func verifyPublishedBytesAndRevision(
        at url: URL,
        expectedData: Data,
        returnedRevision: BoundedFileReader.FileRevisionSnapshot?
    ) -> BoundedFileReader.FileRevisionSnapshot? {
        beforeVerifyPublishedBytesHookForTesting?(url)
        guard let revBefore = lstatRevision(at: url),
              let actual = try? BoundedFileReader.read(url, maxBytes: max(1, expectedData.count), rejectSymlink: true),
              actual == expectedData,
              let revAfter = lstatRevision(at: url),
              revBefore == revAfter else {
            return nil
        }
        if let returnedRevision, revAfter != returnedRevision {
            return nil
        }
        return revAfter
    }

    static func lstatRevision(at url: URL) -> BoundedFileReader.FileRevisionSnapshot? {
        if let provider = lstatRevisionProviderForTesting {
            return provider(url)
        }
        var st = stat()
        let rc = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.lstat(path, &st)
        }
        guard rc == 0 else { return nil }
        return BoundedFileReader.FileRevisionSnapshot(st)
    }

    private static func sha256(of data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { raw in
            _ = CC_SHA256(raw.baseAddress, CC_LONG(raw.count), &digest)
        }
        return Data(digest)
    }

    /// Reads an open regular-file descriptor from offset 0 via `pread` (without moving the file
    /// offset) and computes its exact byte count and SHA-256 digest, failing if the file exceeds
    /// `maxBytes` or any read error occurs (QS-01, QS-02).
    private static func sha256AndSize(fd: Int32, maxBytes: UInt64? = nil) -> (digest: Data, size: UInt64)? {
        guard fd >= 0 else { return nil }
        var ctx = CC_SHA256_CTX()
        CC_SHA256_Init(&ctx)
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var offset: off_t = 0
        var total: UInt64 = 0
        while true {
            let maxToRead: Int
            if let maxBytes {
                if total > maxBytes { return nil }
                let remainingPlusOne = (maxBytes - total) + 1
                maxToRead = Int(min(UInt64(buffer.count), remainingPlusOne))
            } else {
                maxToRead = buffer.count
            }
            let n = buffer.withUnsafeMutableBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { errno = EINVAL; return -1 }
                return Darwin.pread(fd, base, maxToRead, offset)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            total += UInt64(n)
            if let maxBytes, total > maxBytes {
                return nil
            }
            offset += off_t(n)
            buffer.withUnsafeBytes { raw in
                _ = CC_SHA256_Update(&ctx, raw.baseAddress, CC_LONG(n))
            }
        }
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CC_SHA256_Final(&digest, &ctx)
        return (Data(digest), total)
    }

    private struct ApprovedTargetSnapshot {
        let revision: BoundedFileReader.FileRevisionSnapshot
        let modeType: mode_t
        let digest: Data?
    }

    /// `renamex_np(..., RENAME_SWAP)` updates `st_ctimespec` on APFS while preserving `(st_dev, st_ino)`,
    /// `st_size`, and `st_mtimespec`; compare those invariant fields (paired with byte-digest check).
    private static func revisionMatchesApprovedAfterSwap(
        _ displaced: BoundedFileReader.FileRevisionSnapshot,
        approved: BoundedFileReader.FileRevisionSnapshot
    ) -> Bool {
        displaced.identity == approved.identity
            && displaced.size == approved.size
            && displaced.modifiedSec == approved.modifiedSec
            && displaced.modifiedNsec == approved.modifiedNsec
    }

    private static func captureApprovedTargetSnapshot(
        at destinationURL: URL,
        matching approvedRevisions: [BoundedFileReader.FileRevisionSnapshot]
    ) throws -> ApprovedTargetSnapshot? {
        var st = stat()
        let lstatRC = destinationURL.withUnsafeFileSystemRepresentation { p -> Int32 in
            guard let p else { errno = EINVAL; return -1 }
            return Darwin.lstat(p, &st)
        }
        if lstatRC != 0 {
            if errno == ENOENT { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let modeType = st.st_mode & S_IFMT
        guard modeType != S_IFDIR else {
            throw DestinationPublicationError.destinationChanged
        }
        let liveRev = BoundedFileReader.FileRevisionSnapshot(st)
        guard approvedRevisions.contains(liveRev) else {
            throw DestinationPublicationError.destinationChanged
        }
        var capturedDigest: Data? = nil
        if modeType == S_IFREG {
            // F-01: Stream SHA-256 with bounded 64 KiB memory for EVERY approved regular target
            // (including > 32 MiB PDFs) so a concurrent same-size / mtime-preserved in-place edit
            // between pre-check and RENAME_SWAP is never silently unlinked without verification.
            let fd = destinationURL.withUnsafeFileSystemRepresentation { p -> Int32 in
                guard let p else { return -1 }
                return Darwin.open(p, O_RDONLY | O_NOFOLLOW)
            }
            guard fd >= 0 else {
                throw DestinationPublicationError.destinationChanged
            }
            defer { Darwin.close(fd) }
            var beforeSt = stat()
            guard Darwin.fstat(fd, &beforeSt) == 0,
                  (beforeSt.st_mode & S_IFMT) == S_IFREG,
                  BoundedFileReader.FileRevisionSnapshot(beforeSt) == liveRev,
                  let hashed = sha256AndSize(fd: fd, maxBytes: liveRev.size),
                  hashed.size == liveRev.size else {
                throw DestinationPublicationError.destinationChanged
            }
            var afterSt = stat()
            guard Darwin.fstat(fd, &afterSt) == 0,
                  BoundedFileReader.FileRevisionSnapshot(afterSt) == liveRev else {
                throw DestinationPublicationError.destinationChanged
            }
            capturedDigest = hashed.digest
        }
        return ApprovedTargetSnapshot(revision: liveRev, modeType: modeType, digest: capturedDigest)
    }

    private static func displacedFileMatchesApproved(
        at displacedURL: URL,
        approved: ApprovedTargetSnapshot
    ) -> Bool {
        var st = stat()
        let rc = displacedURL.withUnsafeFileSystemRepresentation { p -> Int32 in
            guard let p else { return -1 }
            return Darwin.lstat(p, &st)
        }
        guard rc == 0 else { return false }
        guard (st.st_mode & S_IFMT) == approved.modeType else { return false }
        let displacedRev = BoundedFileReader.FileRevisionSnapshot(st)
        guard revisionMatchesApprovedAfterSwap(displacedRev, approved: approved.revision) else {
            return false
        }
        if approved.modeType == S_IFREG {
            guard let expectedDigest = approved.digest else { return false }
            let fd = displacedURL.withUnsafeFileSystemRepresentation { p -> Int32 in
                guard let p else { return -1 }
                return Darwin.open(p, O_RDONLY | O_NOFOLLOW)
            }
            guard fd >= 0 else { return false }
            defer { Darwin.close(fd) }
            var beforeSt = stat()
            guard Darwin.fstat(fd, &beforeSt) == 0,
                  (beforeSt.st_mode & S_IFMT) == S_IFREG,
                  BoundedFileReader.FileRevisionSnapshot(beforeSt) == displacedRev,
                  let hashed = sha256AndSize(fd: fd, maxBytes: approved.revision.size),
                  hashed.size == approved.revision.size,
                  hashed.digest == expectedDigest else {
                return false
            }
            var afterSt = stat()
            guard Darwin.fstat(fd, &afterSt) == 0,
                  BoundedFileReader.FileRevisionSnapshot(afterSt) == displacedRev else {
                return false
            }
        }
        return true
    }

    /// Moves a displaced conflicting file out of staging cleanup to a visible sibling path when
    /// atomic swap-back could not restore it directly onto `originalDestination` (QS-01).
    @discardableResult
    private static func preserveDisplacedConflictFile(from displacedURL: URL, originalDestination: URL) -> URL? {
        let dir = originalDestination.deletingLastPathComponent()
        let ext = originalDestination.pathExtension
        let rawStem = ext.isEmpty
            ? originalDestination.lastPathComponent
            : originalDestination.deletingPathExtension().lastPathComponent
        let safeStem = String(rawStem.prefix(120))
        let suffix = " (preserved-\(UUID().uuidString.prefix(8)))"
        let candidateName = ext.isEmpty ? "\(safeStem)\(suffix)" : "\(safeStem)\(suffix).\(ext)"
        let preservedURL = dir.appendingPathComponent(candidateName)
        if let hook = preserveDisplacedHookForTesting, let overrideOK = hook(displacedURL, preservedURL) {
            if overrideOK {
                lastPreservedConflictURLForTesting = preservedURL
                return preservedURL
            }
            return nil
        }
        do {
            try publishExclusiveMove(from: displacedURL, to: preservedURL)
            lastPreservedConflictURLForTesting = preservedURL
            return preservedURL
        } catch {
            return nil
        }
    }

    /// Verifies that the file swapped back into `stagingURL` during conflict rollback is STILL our
    /// exact untouched export (matching inode identity, byte length, and SHA-256) so an in-place
    /// save written by a second writer onto the export inode between swap and rollback is NEVER
    /// deleted by failure cleanup (R40 F-01).
    private static func fileMatchesUntouchedExport(
        at url: URL,
        expectedIdentity: FileIdentity,
        expectedSize: UInt64?,
        expectedSHA256: Data?
    ) -> Bool {
        guard let expectedSize, let expectedSHA256 else { return false }
        let fd = url.withUnsafeFileSystemRepresentation { p -> Int32 in
            guard let p else { return -1 }
            return Darwin.open(p, O_RDONLY | O_NOFOLLOW)
        }
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var beforeSt = stat()
        guard Darwin.fstat(fd, &beforeSt) == 0,
              (beforeSt.st_mode & S_IFMT) == S_IFREG,
              FileIdentity(beforeSt) == expectedIdentity else {
            return false
        }
        let beforeRev = BoundedFileReader.FileRevisionSnapshot(beforeSt)
        guard beforeRev.size == expectedSize,
              let hashed = sha256AndSize(fd: fd, maxBytes: expectedSize),
              hashed.size == expectedSize,
              hashed.digest == expectedSHA256 else {
            return false
        }
        var afterSt = stat()
        guard Darwin.fstat(fd, &afterSt) == 0,
              BoundedFileReader.FileRevisionSnapshot(afterSt) == beforeRev else {
            return false
        }
        return true
    }

    /// Atomically exchanges `stagingURL` and `destinationURL` via `renamex_np(..., RENAME_SWAP)` so
    /// an independent save inserted between pre-check and replacement is NEVER discarded. Validates
    /// the displaced file sitting at `stagingURL` against `approved` before unlinking it; on conflict
    /// atomically swaps the independent save back to `destinationURL` (or preserves it as a sibling
    /// file if `destinationURL` already moved again) and preserves any file swapped back into
    /// `stagingURL` unless its contents still match our untouched export (QS-01, R40 F-01).
    private static func atomicExchangeReplace(
        from stagingURL: URL,
        to destinationURL: URL,
        stagingIdentity: FileIdentity?,
        expectedExportSize: UInt64?,
        expectedExportSHA256: Data?,
        approved: ApprovedTargetSnapshot,
        preserveStagingOnError: inout Bool
    ) throws {
        beforeReplaceExchangeHookForTesting?(destinationURL)
        if forceAtomicExchangeUnsupportedForTesting {
            throw DestinationPublicationError.destinationChanged
        }
        let swapRC: Int32 = stagingURL.withUnsafeFileSystemRepresentation { src in
            guard let src else { errno = EINVAL; return -1 }
            return destinationURL.withUnsafeFileSystemRepresentation { dst in
                guard let dst else { errno = EINVAL; return -1 }
                return Darwin.renamex_np(src, dst, UInt32(RENAME_SWAP))
            }
        }
        if swapRC != 0 {
            let err = errno
            if err == ENOENT {
                // Approved target disappeared in the interim; create exclusively so any newly
                // created competing file is never overwritten.
                try publishExclusiveMove(from: stagingURL, to: destinationURL)
                return
            }
            if err == ENOTSUP || err == ENOSYS {
                // Filesystem cannot atomically preserve the displaced file during replacement;
                // refuse destructive overwrite so callers offer exclusive creation under a new name.
                throw DestinationPublicationError.destinationChanged
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        // `destinationURL` now points to our staged file, and `stagingURL` holds whatever file
        // occupied `destinationURL` at the exact instant of the kernel swap.
        if displacedFileMatchesApproved(at: stagingURL, approved: approved) {
            unlinkStagingAfterCommit(at: stagingURL, expectedIdentity: approved.revision.identity)
            return
        }

        // Conflict detected: the displaced file at `stagingURL` is NOT the approved revision.
        // Restore it atomically back to `destinationURL` if `destinationURL` still holds our staged inode.
        var stagingConfirmedUntouchedExport = false
        if let stagingIdentity,
           lstatRevision(at: destinationURL)?.identity == stagingIdentity {
            let rollbackRC: Int32
            if let hook = rollbackSwapHookForTesting, let injectedRC = hook(stagingURL, destinationURL) {
                rollbackRC = injectedRC
            } else {
                rollbackRC = stagingURL.withUnsafeFileSystemRepresentation { src in
                    guard let src else { errno = EINVAL; return -1 }
                    return destinationURL.withUnsafeFileSystemRepresentation { dst in
                        guard let dst else { errno = EINVAL; return -1 }
                        return Darwin.renamex_np(src, dst, UInt32(RENAME_SWAP))
                    }
                }
            }
            if rollbackRC == 0,
               fileMatchesUntouchedExport(
                   at: stagingURL,
                   expectedIdentity: stagingIdentity,
                   expectedSize: expectedExportSize,
                   expectedSHA256: expectedExportSHA256
               ) {
                stagingConfirmedUntouchedExport = true
            }
        }
        if !stagingConfirmedUntouchedExport {
            if let preservedURL = preserveDisplacedConflictFile(from: stagingURL, originalDestination: destinationURL) {
                throw DestinationPublicationError.destinationChangedPreservingFile(preservedURL, isHiddenStaging: false)
            }
            preserveStagingOnError = true
            throw DestinationPublicationError.destinationChangedPreservingFile(stagingURL, isHiddenStaging: true)
        }
        throw DestinationPublicationError.destinationChanged
    }

    /// Optional test hook overriding preserved-conflict relocation/streaming copy (R42 F-06).
    static var savePreservedConflictHookForTesting: ((URL, URL) throws -> Void)?
    /// Test-only switch forcing `savePreservedConflictFile` onto the cross-volume streaming path
    /// on a single APFS volume so torn-source rejection can be verified deterministically (R45 F-06).
    static var forceCrossVolumePreservedCopyForTesting = false

    private static let preservedCopyQueue = DispatchQueue(
        label: "com.xykong.Markdown.PreservedConflictCopy",
        qos: .userInitiated
    )

    /// Saves a preserved conflict file (visible sibling or hidden staging file) to a user-selected
    /// visible destination exclusively without deleting `sourceURL` unless relocation succeeded,
    /// streaming chunks on cross-volume copies rather than loading the entire file into RAM (R41 F-05, R42 F-06).
    static func savePreservedConflictFile(from sourceURL: URL, to destinationURL: URL) throws {
        if let hook = savePreservedConflictHookForTesting {
            try hook(sourceURL, destinationURL)
            return
        }
        if forceCrossVolumePreservedCopyForTesting {
            try streamCopyPreservedConflictExclusively(from: sourceURL, to: destinationURL)
            return
        }
        do {
            try publishExclusiveMove(from: sourceURL, to: destinationURL)
            return
        } catch let pubErr as DestinationPublicationError {
            throw pubErr
        } catch {
            // Cross-device or move failure: stream chunks into a sibling temp file exclusively
            // without loading unbounded bytes into RAM and without mutating `sourceURL`.
            try streamCopyPreservedConflictExclusively(from: sourceURL, to: destinationURL)
        }
    }

    /// Asynchronously relocates or streams a preserved conflict copy off the main thread (R42 F-06).
    static func savePreservedConflictFileAsync(
        from sourceURL: URL,
        to destinationURL: URL,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        preservedCopyQueue.async {
            let result = Result<Void, Error> {
                try savePreservedConflictFile(from: sourceURL, to: destinationURL)
            }
            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    /// Test-only hook invoked right after each streamed cross-volume chunk is copied (R45 F-06).
    static var onPreservedCrossVolumeChunkCopiedForTesting: ((UInt64) -> Void)?

    private static func streamCopyPreservedConflictExclusively(from sourceURL: URL, to destinationURL: URL) throws {
        let srcFD: Int32 = sourceURL.withUnsafeFileSystemRepresentation { p in
            guard let p else { errno = EINVAL; return -1 }
            return Darwin.open(p, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard srcFD >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { Darwin.close(srcFD) }
        var srcStat = stat()
        guard Darwin.fstat(srcFD, &srcStat) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard (srcStat.st_mode & S_IFMT) == S_IFREG else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        // R45 F-06: Capture initial descriptor revision and byte length so concurrent in-place
        // rewrites, truncation, or growth during cross-volume streaming can never combine two
        // incompatible versions into the recovered destination.
        let initialRevision = BoundedFileReader.FileRevisionSnapshot(srcStat)
        let expectedSize = UInt64(max(0, srcStat.st_size))

        let dir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tempURL = dir.appendingPathComponent(".flux-tmp-\(UUID().uuidString).tmp")
        let dstFD: Int32 = tempURL.withUnsafeFileSystemRepresentation { p in
            guard let p else { errno = EINVAL; return -1 }
            return Darwin.open(p, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard dstFD >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var published = false
        defer {
            Darwin.close(dstFD)
            if !published {
                _ = tempURL.withUnsafeFileSystemRepresentation { p in
                    guard let p else { return Int32(-1) }
                    return Darwin.unlink(p)
                }
            }
        }

        var hasher = CC_SHA256_CTX()
        CC_SHA256_Init(&hasher)
        let chunkSize = 256 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var totalWritten: UInt64 = 0
        while totalWritten < expectedSize {
            let remaining = expectedSize - totalWritten
            let toRead = Int(min(UInt64(chunkSize), remaining))
            let nRead = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(srcFD, base, toRead)
            }
            if nRead < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            if nRead == 0 {
                // Early EOF: source was truncated while streaming.
                throw DestinationPublicationError.destinationChanged
            }
            buffer.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                CC_SHA256_Update(&hasher, base, CC_LONG(nRead))
            }
            var offset = 0
            while offset < nRead {
                let nWrite = buffer.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return Darwin.write(dstFD, base.advanced(by: offset), nRead - offset)
                }
                if nWrite < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                offset += nWrite
            }
            totalWritten &+= UInt64(nRead)
            onPreservedCrossVolumeChunkCopiedForTesting?(totalWritten)
        }
        // Probe 1 byte past `expectedSize` to catch concurrent source growth.
        var extraByte: UInt8 = 0
        while true {
            let probe = withUnsafeMutableBytes(of: &extraByte) { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(srcFD, base, 1)
            }
            if probe < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            if probe > 0 {
                throw DestinationPublicationError.destinationChanged
            }
            break
        }
        var finalSrcStat = stat()
        guard Darwin.fstat(srcFD, &finalSrcStat) == 0,
              BoundedFileReader.FileRevisionSnapshot(finalSrcStat) == initialRevision else {
            throw DestinationPublicationError.destinationChanged
        }
        var expectedDigest = Data(count: Int(CC_SHA256_DIGEST_LENGTH))
        expectedDigest.withUnsafeMutableBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            CC_SHA256_Final(base, &hasher)
        }
        // Re-hash open source descriptor and re-check fstat so even coarse-timestamp in-place
        // rewrites cannot produce a torn combination of two source versions.
        guard let srcVerified = sha256AndSize(fd: srcFD, maxBytes: expectedSize),
              srcVerified.size == expectedSize,
              srcVerified.digest == expectedDigest else {
            throw DestinationPublicationError.destinationChanged
        }
        var postVerifySrcStat = stat()
        guard Darwin.fstat(srcFD, &postVerifySrcStat) == 0,
              BoundedFileReader.FileRevisionSnapshot(postVerifySrcStat) == initialRevision else {
            throw DestinationPublicationError.destinationChanged
        }
        // Verify streamed temp file matches exact byte count and SHA-256 before publishing exclusively.
        guard totalWritten == expectedSize,
              let verified = sha256AndSize(fd: dstFD, maxBytes: totalWritten),
              verified.size == totalWritten,
              verified.digest == expectedDigest else {
            throw NSError(domain: "DiagramExport", code: 4)
        }
        try publishExclusiveMove(from: tempURL, to: destinationURL)
        published = true
    }

    private static func publishExclusiveMove(from stagingURL: URL, to destinationURL: URL) throws {
        let renameRC: Int32 = stagingURL.withUnsafeFileSystemRepresentation { src in
            guard let src else { errno = EINVAL; return -1 }
            return destinationURL.withUnsafeFileSystemRepresentation { dst in
                guard let dst else { errno = EINVAL; return -1 }
                return Darwin.renamex_np(src, dst, UInt32(RENAME_EXCL))
            }
        }
        if renameRC == 0 {
            return
        }
        let renameErr = errno
        if renameErr == EEXIST {
            throw DestinationPublicationError.destinationAlreadyExists
        }
        if renameErr == ENOTSUP || renameErr == ENOSYS {
            // Fallback for filesystems without RENAME_EXCL: POSIX link() fails atomically with EEXIST.
            let linkRC: Int32 = stagingURL.withUnsafeFileSystemRepresentation { src in
                guard let src else { errno = EINVAL; return -1 }
                return destinationURL.withUnsafeFileSystemRepresentation { dst in
                    guard let dst else { errno = EINVAL; return -1 }
                    return Darwin.link(src, dst)
                }
            }
            if linkRC == 0 {
                let stagedIdentity = lstatRevision(at: stagingURL)?.identity
                unlinkStagingAfterCommit(at: stagingURL, expectedIdentity: stagedIdentity)
                return
            }
            let linkErr = errno
            if linkErr == EEXIST {
                throw DestinationPublicationError.destinationAlreadyExists
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(linkErr))
        }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(renameErr))
    }

    /// Verifies that `destinationURL` currently resolves to the exact open staging file descriptor,
    /// expected byte count, AND exact staged SHA-256 content with bracketing `fstat`/`lstat` checks
    /// before returning a reusable `selfPublishedRevision` to the queue. If another process replaced
    /// or modified the bytes in place (even with identical length) between publication and verification,
    /// returns `nil` so overlapping tickets never silently overwrite independent edits (Q28-01, QS-02).
    private static func verifiedPublishedRevision(
        at destinationURL: URL,
        stagingFD: Int32,
        expectedSize: UInt64?,
        expectedSHA256: Data?
    ) -> BoundedFileReader.FileRevisionSnapshot? {
        afterPublishBeforeRevisionVerifyHookForTesting?(destinationURL)
        guard stagingFD >= 0, let expectedSize, let expectedSHA256 else { return nil }
        var beforeStat = stat()
        guard Darwin.fstat(stagingFD, &beforeStat) == 0 else { return nil }
        guard (beforeStat.st_mode & S_IFMT) == S_IFREG else { return nil }
        guard UInt64(max(0, beforeStat.st_size)) == expectedSize else { return nil }
        let beforeRev = BoundedFileReader.FileRevisionSnapshot(beforeStat)
        guard lstatRevision(at: destinationURL) == beforeRev else { return nil }

        guard let hashed = sha256AndSize(fd: stagingFD, maxBytes: expectedSize),
              hashed.size == expectedSize,
              hashed.digest == expectedSHA256 else {
            return nil
        }

        var afterStat = stat()
        guard Darwin.fstat(stagingFD, &afterStat) == 0 else { return nil }
        let afterRev = BoundedFileReader.FileRevisionSnapshot(afterStat)
        guard afterRev == beforeRev else { return nil }
        guard lstatRevision(at: destinationURL) == beforeRev else { return nil }
        return beforeRev
    }

    /// Publishes an already-written sibling staging file to `destinationURL` honoring `expectation`:
    /// - `.mustNotExist`: fails without overwriting if a file now exists (unless it matches an
    ///   earlier ticket published by our own `DestinationPublicationQueue` via `selfPublishedRevision`).
    /// - `.replaceExisting(expected)`: verifies the current leaf still matches `expected` (or
    ///   `selfPublishedRevision`) via atomic `RENAME_SWAP` before unlinking the displaced file;
    ///   if deleted in the interim, falls back to exclusive publish.
    /// - `.allowOverwrite`: atomic `rename`.
    @discardableResult
    static func publishStagingFile(
        at stagingURL: URL,
        to destinationURL: URL,
        expectation: DestinationExpectation,
        selfPublishedRevision: BoundedFileReader.FileRevisionSnapshot? = nil,
        useReplaceItemAtForExisting: Bool = false,
        stagingFD: Int32 = -1,
        expectedSize: UInt64? = nil,
        expectedSHA256: Data? = nil
    ) throws -> BoundedFileReader.FileRevisionSnapshot? {
        var preserveStagingOnError = false
        return try publishStagingFile(
            at: stagingURL,
            to: destinationURL,
            expectation: expectation,
            selfPublishedRevision: selfPublishedRevision,
            useReplaceItemAtForExisting: useReplaceItemAtForExisting,
            stagingFD: stagingFD,
            expectedSize: expectedSize,
            expectedSHA256: expectedSHA256,
            preserveStagingOnError: &preserveStagingOnError
        )
    }

    /// QS-01: Overload exposing `preserveStagingOnError` so callers (such as PDF export) MUST
    /// skip deleting `stagingURL` whenever a displaced concurrent save remains there after both
    /// rollback swap-back and recovery move failed.
    @discardableResult
    static func publishStagingFile(
        at stagingURL: URL,
        to destinationURL: URL,
        expectation: DestinationExpectation,
        selfPublishedRevision: BoundedFileReader.FileRevisionSnapshot? = nil,
        useReplaceItemAtForExisting: Bool = false,
        stagingFD: Int32 = -1,
        expectedSize: UInt64? = nil,
        expectedSHA256: Data? = nil,
        preserveStagingOnError: inout Bool
    ) throws -> BoundedFileReader.FileRevisionSnapshot? {
        return try publishStagingFileInternal(
            at: stagingURL,
            to: destinationURL,
            expectation: expectation,
            selfPublishedRevision: selfPublishedRevision,
            useReplaceItemAtForExisting: useReplaceItemAtForExisting,
            stagingFD: stagingFD,
            expectedSize: expectedSize,
            expectedSHA256: expectedSHA256,
            preserveStagingOnError: &preserveStagingOnError
        )
    }

    private static func publishStagingFileInternal(
        at stagingURL: URL,
        to destinationURL: URL,
        expectation: DestinationExpectation,
        selfPublishedRevision: BoundedFileReader.FileRevisionSnapshot?,
        useReplaceItemAtForExisting: Bool,
        stagingFD: Int32,
        expectedSize: UInt64?,
        expectedSHA256: Data?,
        preserveStagingOnError: inout Bool
    ) throws -> BoundedFileReader.FileRevisionSnapshot? {
        _ = useReplaceItemAtForExisting
        let localFD: Int32
        if stagingFD >= 0 {
            localFD = -1
        } else {
            localFD = stagingURL.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return Darwin.open(path, O_RDONLY | O_NOFOLLOW)
            }
        }
        defer {
            if localFD >= 0 { Darwin.close(localFD) }
        }
        let verifyFD = stagingFD >= 0 ? stagingFD : localFD

        var stagingIdentity: FileIdentity? = nil
        var resolvedExpectedSize = expectedSize
        var resolvedExpectedDigest = expectedSHA256
        if verifyFD >= 0 {
            var st = stat()
            if Darwin.fstat(verifyFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG {
                stagingIdentity = FileIdentity(st)
                if resolvedExpectedSize == nil {
                    resolvedExpectedSize = UInt64(max(0, st.st_size))
                }
                if resolvedExpectedDigest == nil,
                   let hashed = sha256AndSize(fd: verifyFD) {
                    resolvedExpectedDigest = hashed.digest
                    if resolvedExpectedSize == nil {
                        resolvedExpectedSize = hashed.size
                    }
                }
            }
        }

        switch expectation {
        case .captureTimedOut:
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))

        case .allowOverwrite:
            let rc: Int32 = stagingURL.withUnsafeFileSystemRepresentation { src in
                guard let src else { errno = EINVAL; return -1 }
                return destinationURL.withUnsafeFileSystemRepresentation { dst in
                    guard let dst else { errno = EINVAL; return -1 }
                    return Darwin.rename(src, dst)
                }
            }
            guard rc == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            return verifiedPublishedRevision(
                at: destinationURL,
                stagingFD: verifyFD,
                expectedSize: resolvedExpectedSize,
                expectedSHA256: resolvedExpectedDigest
            )

        case .mustNotExist:
            if let selfRev = selfPublishedRevision,
               let approved = try? captureApprovedTargetSnapshot(at: destinationURL, matching: [selfRev]) {
                try atomicExchangeReplace(
                    from: stagingURL,
                    to: destinationURL,
                    stagingIdentity: stagingIdentity,
                    expectedExportSize: resolvedExpectedSize,
                    expectedExportSHA256: resolvedExpectedDigest,
                    approved: approved,
                    preserveStagingOnError: &preserveStagingOnError
                )
                return verifiedPublishedRevision(
                    at: destinationURL,
                    stagingFD: verifyFD,
                    expectedSize: resolvedExpectedSize,
                    expectedSHA256: resolvedExpectedDigest
                )
            }
            try publishExclusiveMove(from: stagingURL, to: destinationURL)
            return verifiedPublishedRevision(
                at: destinationURL,
                stagingFD: verifyFD,
                expectedSize: resolvedExpectedSize,
                expectedSHA256: resolvedExpectedDigest
            )

        case .unconfirmedExisting(let observed):
            // An existing file was observed after save confirmation without revision-bound consent:
            // permit replacement ONLY when it matches an earlier ticket published by our own queue
            // and passes atomic swap validation; never overwrite an independently created file (Q27-01, QS-01).
            if let selfRev = selfPublishedRevision,
               selfRev == observed,
               let approved = try captureApprovedTargetSnapshot(at: destinationURL, matching: [selfRev]) {
                try atomicExchangeReplace(
                    from: stagingURL,
                    to: destinationURL,
                    stagingIdentity: stagingIdentity,
                    expectedExportSize: resolvedExpectedSize,
                    expectedExportSHA256: resolvedExpectedDigest,
                    approved: approved,
                    preserveStagingOnError: &preserveStagingOnError
                )
                return verifiedPublishedRevision(
                    at: destinationURL,
                    stagingFD: verifyFD,
                    expectedSize: resolvedExpectedSize,
                    expectedSHA256: resolvedExpectedDigest
                )
            }
            throw DestinationPublicationError.destinationChanged

        case .replaceExisting(let expected):
            var approvedList = [expected]
            if let selfRev = selfPublishedRevision, selfRev != expected {
                approvedList.append(selfRev)
            }
            guard let approved = try captureApprovedTargetSnapshot(at: destinationURL, matching: approvedList) else {
                // Approved target disappeared before swap; publish exclusively so any newly created file is protected.
                try publishExclusiveMove(from: stagingURL, to: destinationURL)
                return verifiedPublishedRevision(
                    at: destinationURL,
                    stagingFD: verifyFD,
                    expectedSize: resolvedExpectedSize,
                    expectedSHA256: resolvedExpectedDigest
                )
            }
            let hadPriorPendingCleanups = !unresolvedPostCommitCleanupURLs.isEmpty
            try atomicExchangeReplace(
                from: stagingURL,
                to: destinationURL,
                stagingIdentity: stagingIdentity,
                expectedExportSize: resolvedExpectedSize,
                expectedExportSHA256: resolvedExpectedDigest,
                approved: approved,
                preserveStagingOnError: &preserveStagingOnError
            )
            let published = verifiedPublishedRevision(
                at: destinationURL,
                stagingFD: verifyFD,
                expectedSize: resolvedExpectedSize,
                expectedSHA256: resolvedExpectedDigest
            )
            if hadPriorPendingCleanups { drainUnresolvedPostCommitCleanupsAsync() }
            return published
        }
    }

    /// R59 Q-F07: Optional test seams for durable file & parent-directory synchronization.
    nonisolated(unsafe) static var durableFileSyncHookForTesting: ((Int32, URL) -> Int32)?
    nonisolated(unsafe) static var durableDirSyncHookForTesting: ((URL) -> Int32)?
    /// R59 Q-F20 & R60 Q-F10: Optional test seams & bounded automatic off-main retry for post-commit staging unlink failures.
    nonisolated(unsafe) static var postCommitUnlinkHookForTesting: ((URL) -> Int32)?
    nonisolated(unsafe) static var postCommitRetryDelayForTesting: TimeInterval?
    private static let postCommitCleanupQueue = DispatchQueue(label: "com.xykong.Markdown.PostCommitCleanup", qos: .utility)
    private static let postCommitCleanupLock = NSLock()
    private static let maxPostCommitAutoRetryAttempts = 5
    private struct PendingPostCommitCleanup {
        let url: URL
        let expectedIdentity: FileIdentity?
        var autoAttempts: Int
    }
    private static var unresolvedPostCommitCleanups: [PendingPostCommitCleanup] = []
    private static var inFlightPostCommitCleanups: [PendingPostCommitCleanup] = []
    private static var postCommitRetryScheduled = false

    static var unresolvedPostCommitCleanupURLs: [URL] {
        postCommitCleanupLock.lock()
        defer { postCommitCleanupLock.unlock() }
        var seen: Set<URL> = []
        var result: [URL] = []
        for entry in unresolvedPostCommitCleanups + inFlightPostCommitCleanups {
            if seen.insert(entry.url).inserted {
                result.append(entry.url)
            }
        }
        return result
    }

    static func resetUnresolvedPostCommitCleanupsForTesting() {
        postCommitCleanupLock.lock()
        unresolvedPostCommitCleanups.removeAll()
        inFlightPostCommitCleanups.removeAll()
        postCommitRetryScheduled = false
        postCommitCleanupLock.unlock()
    }

    /// Retries removing any tracked post-commit hidden staging files ONLY after positively verifying
    /// their physical file identity matches the displaced staging inode so an unrelated replacement
    /// file at that path is never deleted (R59 Q-F20, R60 Q-F10).
    @discardableResult
    static func retryUnresolvedPostCommitCleanups() -> Int {
        retryUnresolvedPostCommitCleanupsInternal(isAutomaticRetry: false)
    }

    private static func drainUnresolvedPostCommitCleanupsAsync() {
        postCommitCleanupLock.lock()
        let hasPending = !unresolvedPostCommitCleanups.isEmpty
        postCommitCleanupLock.unlock()
        guard hasPending else { return }
        postCommitCleanupQueue.async {
            _ = retryUnresolvedPostCommitCleanupsInternal(isAutomaticRetry: false)
        }
    }

    private static func schedulePostCommitCleanupRetryIfNeeded(afterAutoAttempts attempts: Int) {
        postCommitCleanupLock.lock()
        guard !postCommitRetryScheduled,
              unresolvedPostCommitCleanups.contains(where: { $0.autoAttempts < maxPostCommitAutoRetryAttempts }) else {
            postCommitCleanupLock.unlock()
            return
        }
        postCommitRetryScheduled = true
        postCommitCleanupLock.unlock()

        let delay: TimeInterval
        if let testDelay = postCommitRetryDelayForTesting {
            delay = max(0.005, testDelay)
        } else {
            let schedule: [TimeInterval] = [0.1, 0.25, 0.5, 1.0, 2.0]
            delay = schedule[min(max(0, attempts), schedule.count - 1)]
        }
        postCommitCleanupQueue.asyncAfter(deadline: .now() + delay) {
            postCommitCleanupLock.lock()
            postCommitRetryScheduled = false
            postCommitCleanupLock.unlock()
            _ = retryUnresolvedPostCommitCleanupsInternal(isAutomaticRetry: true)
        }
    }

    private enum IdentityProbeResult {
        case matched
        case missing
        case mismatched
        case statFailed
    }

    private static func probeExpectedIdentity(at url: URL, expected: FileIdentity) -> IdentityProbeResult {
        var st = stat()
        let rc = url.withUnsafeFileSystemRepresentation { p -> Int32 in
            guard let p else { errno = EINVAL; return -1 }
            return Darwin.lstat(p, &st)
        }
        if rc != 0 {
            return errno == ENOENT ? .missing : .statFailed
        }
        let live = FileIdentity(device: st.st_dev, inode: st.st_ino)
        return live == expected ? .matched : .mismatched
    }

    @discardableResult
    private static func retryUnresolvedPostCommitCleanupsInternal(isAutomaticRetry: Bool) -> Int {
        postCommitCleanupLock.lock()
        let pending = unresolvedPostCommitCleanups
        unresolvedPostCommitCleanups.removeAll()
        inFlightPostCommitCleanups.append(contentsOf: pending)
        postCommitCleanupLock.unlock()

        var remaining: [PendingPostCommitCleanup] = []
        var removedCount = 0
        var minNextAutoAttempts = Int.max

        for var item in pending {
            guard let expected = item.expectedIdentity else {
                // Never delete a path without a positive expected physical identity.
                continue
            }
            switch probeExpectedIdentity(at: item.url, expected: expected) {
            case .missing:
                // Already removed externally; drop cleanly without counting as an error.
                continue
            case .mismatched:
                // Path was independently replaced; drop without deleting the unrelated occupant.
                continue
            case .statFailed:
                if isAutomaticRetry { item.autoAttempts += 1 }
                remaining.append(item)
                if item.autoAttempts < maxPostCommitAutoRetryAttempts {
                    minNextAutoAttempts = min(minNextAutoAttempts, item.autoAttempts)
                }
            case .matched:
                if attemptUnlinkRetryingEINTR(at: item.url) {
                    removedCount += 1
                } else {
                    if isAutomaticRetry { item.autoAttempts += 1 }
                    remaining.append(item)
                    if item.autoAttempts < maxPostCommitAutoRetryAttempts {
                        minNextAutoAttempts = min(minNextAutoAttempts, item.autoAttempts)
                    }
                }
            }
        }
        let processedURLs = Set(pending.map(\.url))
        postCommitCleanupLock.lock()
        inFlightPostCommitCleanups.removeAll { processedURLs.contains($0.url) }
        if !remaining.isEmpty {
            for entry in remaining where !unresolvedPostCommitCleanups.contains(where: { $0.url == entry.url }) {
                unresolvedPostCommitCleanups.append(entry)
            }
            if unresolvedPostCommitCleanups.count > 64 {
                unresolvedPostCommitCleanups.removeFirst(unresolvedPostCommitCleanups.count - 64)
            }
        }
        let shouldSchedule = !remaining.isEmpty && minNextAutoAttempts < maxPostCommitAutoRetryAttempts
        postCommitCleanupLock.unlock()
        if shouldSchedule {
            schedulePostCommitCleanupRetryIfNeeded(afterAutoAttempts: minNextAutoAttempts)
        }
        return removedCount
    }

    private static func attemptUnlinkRetryingEINTR(at url: URL) -> Bool {
        for _ in 0..<4 {
            let rc: Int32
            if let hook = postCommitUnlinkHookForTesting {
                rc = hook(url)
            } else {
                rc = url.withUnsafeFileSystemRepresentation { p -> Int32 in
                    guard let p else { errno = EINVAL; return -1 }
                    return Darwin.unlink(p)
                }
            }
            if rc == 0 || errno == ENOENT { return true }
            if errno == EINTR { continue }
            return false
        }
        return false
    }

    private static func unlinkStagingAfterCommit(at stagingURL: URL, expectedIdentity: FileIdentity?) {
        guard !attemptUnlinkRetryingEINTR(at: stagingURL) else { return }
        let err = errno
        os_log(
            "Post-commit staging unlink failed (errno=%d) for %{private}@; scheduling bounded background cleanup retry",
            log: OSLog(subsystem: "com.markdownquicklook.app", category: "PrivateFileWriter"),
            type: .error,
            err,
            stagingURL.lastPathComponent
        )
        guard expectedIdentity != nil else { return }
        postCommitCleanupLock.lock()
        if !unresolvedPostCommitCleanups.contains(where: { $0.url == stagingURL }) {
            unresolvedPostCommitCleanups.append(PendingPostCommitCleanup(
                url: stagingURL,
                expectedIdentity: expectedIdentity,
                autoAttempts: 0
            ))
            if unresolvedPostCommitCleanups.count > 64 {
                unresolvedPostCommitCleanups.removeFirst(unresolvedPostCommitCleanups.count - 64)
            }
        }
        postCommitCleanupLock.unlock()
        schedulePostCommitCleanupRetryIfNeeded(afterAutoAttempts: 0)
    }

    private static func syncFileDescriptorDurable(_ fd: Int32, for url: URL) throws {
        if let hook = durableFileSyncHookForTesting {
            let rc = hook(fd, url)
            guard rc == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno != 0 ? errno : EIO))
            }
            return
        }
        if Darwin.fcntl(fd, F_FULLFSYNC) == 0 {
            return
        }
        let fcntlErr = errno
        if fcntlErr != ENOTSUP && fcntlErr != EINVAL && fcntlErr != ENOTTY {
            // Fall back to fsync only on unsupported filesystems; retry EINTR on fsync.
        }
        while true {
            if Darwin.fsync(fd) == 0 { return }
            if errno == EINTR { continue }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private static func syncParentDirectoryDurable(_ dir: URL) throws {
        if let hook = durableDirSyncHookForTesting {
            let rc = hook(dir)
            guard rc == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno != 0 ? errno : EIO))
            }
            return
        }
        let dfd: Int32 = dir.withUnsafeFileSystemRepresentation { p -> Int32 in
            guard let p else { errno = EINVAL; return -1 }
            return Darwin.open(p, O_RDONLY | O_DIRECTORY)
        }
        guard dfd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var dfdClosed = false
        defer {
            if !dfdClosed { _ = Darwin.close(dfd) }
        }
        if Darwin.fcntl(dfd, F_FULLFSYNC) != 0 {
            while true {
                if Darwin.fsync(dfd) == 0 { break }
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        dfdClosed = true
        if Darwin.close(dfd) != 0 && errno != EINTR {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    static func writeAtomic(_ data: Data, to url: URL, directoryPermissions: Int = 0o700, durable: Bool = false) throws {
        _ = try writeAtomicWithExpectation(
            data,
            to: url,
            directoryPermissions: directoryPermissions,
            filePermissions: 0o600,
            expectation: .allowOverwrite,
            selfPublishedRevision: nil,
            verifyWrittenBytes: false,
            durable: durable
        )
    }

    @discardableResult
    static func writeAtomicWithExpectation(
        _ data: Data,
        to url: URL,
        directoryPermissions: Int = 0o700,
        filePermissions: mode_t = 0o600,
        expectation: DestinationExpectation,
        selfPublishedRevision: BoundedFileReader.FileRevisionSnapshot? = nil,
        verifyWrittenBytes: Bool = false,
        durable: Bool = false
    ) throws -> BoundedFileReader.FileRevisionSnapshot? {
        if expectation == .captureTimedOut {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: directoryPermissions])
        // Use a fixed-length UUID temp basename so valid 214..255-byte user filenames never hit ENAMETOOLONG (Q19-10).
        // Open O_RDWR so post-publication byte verification reads through the exact published descriptor (QS-02).
        let tempURL = dir.appendingPathComponent(".flux-tmp-\(UUID().uuidString).tmp")
        let fd = Darwin.open(tempURL.path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW, filePermissions)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var fdClosed = false
        var succeeded = false
        var preserveTempOnFailure = false
        defer {
            if !fdClosed { _ = Darwin.close(fd) }
            if !succeeded && !preserveTempOnFailure { try? FileManager.default.removeItem(at: tempURL) }
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                written += n
            }
        }
        if durable {
            try syncFileDescriptorDurable(fd, for: tempURL)
        }
        let expectedDigest = sha256(of: data)
        if verifyWrittenBytes {
            guard let staged = sha256AndSize(fd: fd, maxBytes: UInt64(data.count)),
                  staged.size == UInt64(data.count),
                  staged.digest == expectedDigest else {
                throw NSError(domain: "DiagramExport", code: 4)
            }
        }
        let published = try publishStagingFileInternal(
            at: tempURL,
            to: url,
            expectation: expectation,
            selfPublishedRevision: selfPublishedRevision,
            useReplaceItemAtForExisting: false,
            stagingFD: fd,
            expectedSize: UInt64(data.count),
            expectedSHA256: expectedDigest,
            preserveStagingOnError: &preserveTempOnFailure
        )
        if durable {
            fdClosed = true
            if Darwin.close(fd) != 0 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            try syncParentDirectoryDurable(dir)
        }
        succeeded = true
        return published
    }
}

/// Stable kernel-level identity of an opened regular file (device + inode).
struct FileIdentity: Equatable, Hashable, Sendable {
    let device: dev_t
    let inode: ino_t

    init(device: dev_t, inode: ino_t) {
        self.device = device
        self.inode = inode
    }

    init(_ status: stat) {
        self.device = status.st_dev
        self.inode = status.st_ino
    }
}

/// Safe multi-encoding text decoder for Markdown, plain text, and TSV documents.
/// Supports UTF-8 (with or without BOM), UTF-16/UTF-32 (with BOM and conservative BOM-less UTF-16),
/// and common legacy text encodings (GB18030, Big5, Shift-JIS, EUC-JP, EUC-KR, Windows-1252, Windows-1251),
/// while strictly rejecting binary files, corrupted/truncated UTF-8, and mojibake fallbacks.
enum DocumentTextDecoder {
    struct Decoded {
        let text: String
        let encoding: String.Encoding
        let hasBOM: Bool
        let trimmedTrailingBytes: Int

        init(text: String, encoding: String.Encoding, hasBOM: Bool, trimmedTrailingBytes: Int = 0) {
            self.text = text
            self.encoding = encoding
            self.hasBOM = hasBOM
            self.trimmedTrailingBytes = trimmedTrailingBytes
        }
    }

    struct FixedWidthUTFInfo {
        let encoding: String.Encoding
        let bomLength: Int
        let unitBytes: Int
    }

    private static func cfEncoding(_ encoding: CFStringEncodings) -> String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(encoding.rawValue)))
    }

    private static let gb18030 = cfEncoding(.GB_18030_2000)
    private static let big5 = cfEncoding(.big5)
    private static let eucKR = cfEncoding(.EUC_KR)

    private static let legacyCandidates: [String.Encoding] = [
        gb18030,
        big5,
        .shiftJIS,
        .japaneseEUC,
        eucKR,
        .windowsCP1252,
        .windowsCP1251,
    ]

    static func isSingleByteLegacyEncoding(_ encoding: String.Encoding) -> Bool {
        encoding == .windowsCP1252 || encoding == .windowsCP1251
    }

    /// Detects fixed-width UTF-16/UTF-32 from a file header (BOM or conservative BOM-less UTF-16).
    static func detectFixedWidthUTF(_ header: Data) -> FixedWidthUTFInfo? {
        if header.count >= 4 {
            let b0 = header[header.startIndex], b1 = header[header.startIndex + 1],
                b2 = header[header.startIndex + 2], b3 = header[header.startIndex + 3]
            if b0 == 0x00 && b1 == 0x00 && b2 == 0xFE && b3 == 0xFF {
                return FixedWidthUTFInfo(encoding: .utf32BigEndian, bomLength: 4, unitBytes: 4)
            }
            if b0 == 0xFF && b1 == 0xFE && b2 == 0x00 && b3 == 0x00 {
                return FixedWidthUTFInfo(encoding: .utf32LittleEndian, bomLength: 4, unitBytes: 4)
            }
        }
        if header.count >= 2 {
            let b0 = header[header.startIndex], b1 = header[header.startIndex + 1]
            if b0 == 0xFE && b1 == 0xFF {
                return FixedWidthUTFInfo(encoding: .utf16BigEndian, bomLength: 2, unitBytes: 2)
            }
            if b0 == 0xFF && b1 == 0xFE {
                return FixedWidthUTFInfo(encoding: .utf16LittleEndian, bomLength: 2, unitBytes: 2)
            }
        }
        if let bomless = detectBOMlessUTF16Encoding(header) {
            return FixedWidthUTFInfo(encoding: bomless, bomLength: 0, unitBytes: 2)
        }
        return nil
    }

    static func decodeFixedWidthUTFWithTrailingCount(
        _ payload: Data,
        encoding: String.Encoding,
        truncated: Bool
    ) throws -> (text: String, trimmedTrailingBytes: Int) {
        switch encoding {
        case .utf16LittleEndian, .utf16BigEndian:
            return try decodeUTF16WithTrailingCount(payload, encoding: encoding, truncated: truncated)
        case .utf32LittleEndian, .utf32BigEndian:
            return try decodeUTF32WithTrailingCount(payload, encoding: encoding, truncated: truncated)
        default:
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
    }

    static func decodeFixedWidthUTF(_ payload: Data, encoding: String.Encoding, truncated: Bool) throws -> String {
        try decodeFixedWidthUTFWithTrailingCount(payload, encoding: encoding, truncated: truncated).text
    }

    /// Detects a definitive non-ASCII encoding from a prefix sample (returns `nil` for pure ASCII
    /// or undetectable bytes so callers can defer detection until high bytes are seen).
    static func detectEncoding(fromSample data: Data, truncated: Bool) -> String.Encoding? {
        guard !data.isEmpty else { return nil }
        if data.count >= 3 {
            let b0 = data[data.startIndex], b1 = data[data.startIndex + 1], b2 = data[data.startIndex + 2]
            if b0 == 0xEF && b1 == 0xBB && b2 == 0xBF {
                return .utf8
            }
        }
        guard data.contains(where: { $0 >= 0x80 }) else { return nil }
        if let decoded = try? decode(data, truncated: truncated) {
            return decoded.encoding
        }
        return nil
    }

    /// Decodes a byte slice using a known encoding determined earlier in the same document.
    /// Avoids misinterpreting legacy bytes at a tail boundary as truncated UTF-8.
    /// Decodes a UTF-8 slice and reports how many genuinely incomplete trailing UTF-8 scalar bytes
    /// were trimmed after start alignment so mid-line tail cuts never hide incomplete final scalars (Q20-12).
    static func decodeUTF8SliceWithTrailingCount(
        _ data: Data,
        truncatedStart: Bool,
        truncatedEnd: Bool
    ) throws -> (text: String, trimmedTrailingBytes: Int) {
        if data.isEmpty { return ("", 0) }
        guard !containsBinaryASCIIControlByte(data) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        var slice = data
        if truncatedStart {
            let skip = min(3, slice.prefix { $0 >= 0x80 && $0 <= 0xBF }.count)
            slice = slice.dropFirst(skip)
        }
        let result: (text: String, trimmedTrailingBytes: Int)?
        if truncatedEnd {
            result = completeUTF8PrefixWithTrimCount(slice)
        } else if String(data: slice, encoding: .utf8) != nil {
            result = (String(decoding: slice, as: UTF8.self), 0)
        } else {
            result = nil
        }
        guard let result,
              !result.text.unicodeScalars.contains(where: isBinaryScalar) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return result
    }

    static func decodeWithTrailingCount(
        _ data: Data,
        using encoding: String.Encoding,
        truncatedStart: Bool,
        truncatedEnd: Bool
    ) throws -> (text: String, trimmedTrailingBytes: Int) {
        if data.isEmpty { return ("", 0) }
        if encoding == .utf16LittleEndian || encoding == .utf16BigEndian
            || encoding == .utf32LittleEndian || encoding == .utf32BigEndian {
            return try decodeFixedWidthUTFWithTrailingCount(data, encoding: encoding, truncated: truncatedEnd)
        }
        guard !containsBinaryASCIIControlByte(data) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        if encoding == .utf8 {
            return try decodeUTF8SliceWithTrailingCount(data, truncatedStart: truncatedStart, truncatedEnd: truncatedEnd)
        }
        if isSingleByteLegacyEncoding(encoding) {
            guard let text = String(data: data, encoding: encoding),
                  !text.unicodeScalars.contains(where: isBinaryScalar) else {
                throw CocoaError(.fileReadInapplicableStringEncoding)
            }
            return (text, 0)
        }
        // Multi-byte legacy encoding (GB18030, Big5, Shift-JIS, EUC-JP, EUC-KR):
        // drop the minimal leading/trailing partial-character bytes only when cut mid-character.
        let maxLeadDrop = truncatedStart ? min(3, data.count) : 0
        let maxTrailDrop = truncatedEnd ? min(3, data.count) : 0
        for leadDrop in 0...maxLeadDrop {
            let leadTrimmed = leadDrop == 0 ? data : data.dropFirst(leadDrop)
            let localMaxTrail = min(maxTrailDrop, leadTrimmed.count)
            for trailDrop in 0...localMaxTrail {
                let slice = trailDrop == 0 ? leadTrimmed : leadTrimmed.dropLast(trailDrop)
                if let text = String(data: slice, encoding: encoding),
                   !text.unicodeScalars.contains(where: isBinaryScalar) {
                    return (text, trailDrop)
                }
            }
        }
        throw CocoaError(.fileReadInapplicableStringEncoding)
    }

    static func decode(
        _ data: Data,
        using encoding: String.Encoding,
        truncatedStart: Bool,
        truncatedEnd: Bool
    ) throws -> String {
        try decodeWithTrailingCount(data, using: encoding, truncatedStart: truncatedStart, truncatedEnd: truncatedEnd).text
    }

    static func decode(_ data: Data, truncated: Bool = false) throws -> Decoded {
        if data.isEmpty {
            return Decoded(text: "", encoding: .utf8, hasBOM: false, trimmedTrailingBytes: 0)
        }

        // 1. Check 4-byte Unicode BOMs before 2-byte BOMs (UTF-32 LE starts with FF FE 00 00).
        if data.count >= 4 {
            let b0 = data[data.startIndex], b1 = data[data.startIndex + 1],
                b2 = data[data.startIndex + 2], b3 = data[data.startIndex + 3]
            if b0 == 0x00 && b1 == 0x00 && b2 == 0xFE && b3 == 0xFF {
                let res = try decodeUTF32WithTrailingCount(data.dropFirst(4), encoding: .utf32BigEndian, truncated: truncated)
                return Decoded(text: res.text, encoding: .utf32BigEndian, hasBOM: true, trimmedTrailingBytes: res.trimmedTrailingBytes)
            }
            if b0 == 0xFF && b1 == 0xFE && b2 == 0x00 && b3 == 0x00 {
                let res = try decodeUTF32WithTrailingCount(data.dropFirst(4), encoding: .utf32LittleEndian, truncated: truncated)
                return Decoded(text: res.text, encoding: .utf32LittleEndian, hasBOM: true, trimmedTrailingBytes: res.trimmedTrailingBytes)
            }
        }

        // 2. Check 3-byte UTF-8 BOM (EF BB BF). An explicit UTF-8 BOM must only decode as UTF-8.
        if data.count >= 3 {
            let b0 = data[data.startIndex], b1 = data[data.startIndex + 1], b2 = data[data.startIndex + 2]
            if b0 == 0xEF && b1 == 0xBB && b2 == 0xBF {
                let payload = data.dropFirst(3)
                guard !containsBinaryASCIIControlByte(payload) else {
                    throw CocoaError(.fileReadInapplicableStringEncoding)
                }
                if truncated {
                    guard let res = completeUTF8PrefixWithTrimCount(payload) else {
                        throw CocoaError(.fileReadInapplicableStringEncoding)
                    }
                    return Decoded(text: res.text, encoding: .utf8, hasBOM: true, trimmedTrailingBytes: res.trimmedTrailingBytes)
                } else {
                    guard let text = String(data: payload, encoding: .utf8) else {
                        throw CocoaError(.fileReadInapplicableStringEncoding)
                    }
                    return Decoded(text: text, encoding: .utf8, hasBOM: true, trimmedTrailingBytes: 0)
                }
            }
        }

        // 3. Check 2-byte Unicode BOMs (UTF-16 BE / LE).
        if data.count >= 2 {
            let b0 = data[data.startIndex], b1 = data[data.startIndex + 1]
            if b0 == 0xFE && b1 == 0xFF {
                let res = try decodeUTF16WithTrailingCount(data.dropFirst(2), encoding: .utf16BigEndian, truncated: truncated)
                return Decoded(text: res.text, encoding: .utf16BigEndian, hasBOM: true, trimmedTrailingBytes: res.trimmedTrailingBytes)
            }
            if b0 == 0xFF && b1 == 0xFE {
                let res = try decodeUTF16WithTrailingCount(data.dropFirst(2), encoding: .utf16LittleEndian, truncated: truncated)
                return Decoded(text: res.text, encoding: .utf16LittleEndian, hasBOM: true, trimmedTrailingBytes: res.trimmedTrailingBytes)
            }
        }

        // 4. Conservative BOM-less UTF-16 LE / BE check before UTF-8 so NUL-interleaved ASCII
        //    is not misread as UTF-8 containing embedded NUL bytes.
        if let bomless = detectBOMlessUTF16Encoding(data),
           let res = try? decodeUTF16WithTrailingCount(data, encoding: bomless, truncated: truncated) {
            return Decoded(text: res.text, encoding: bomless, hasBOM: false, trimmedTrailingBytes: res.trimmedTrailingBytes)
        }

        // 5. Fast path: strict UTF-8 (covers ASCII and UTF-8 without BOM), rejecting binary controls.
        if !containsBinaryASCIIControlByte(data) {
            if truncated {
                if let res = completeUTF8PrefixWithTrimCount(data) {
                    return Decoded(text: res.text, encoding: .utf8, hasBOM: false, trimmedTrailingBytes: res.trimmedTrailingBytes)
                }
            } else if let text = String(data: data, encoding: .utf8) {
                return Decoded(text: text, encoding: .utf8, hasBOM: false, trimmedTrailingBytes: 0)
            }
        }

        // 6. Single zero-allocation scan for binary bytes, first non-ASCII offset, 0xFF sentinel, and UTF-8 stats.
        let scan = scanBytes(data)
        guard !scan.hasBinaryControlByte else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }

        // 7. Detect legacy text encoding on a bounded sample starting near the first non-ASCII byte.
        let sample = detectionSample(from: data, firstHighOffset: scan.firstHighOffset, truncated: truncated)
        let options: [StringEncodingDetectionOptionsKey: Any] = [
            .suggestedEncodingsKey: legacyCandidates.map(\.rawValue),
            .useOnlySuggestedEncodingsKey: true,
            .allowLossyKey: false,
        ]
        var converted: NSString?
        var usedLossy: ObjCBool = false
        let rawEncoding = NSString.stringEncoding(
            for: sample,
            encodingOptions: options,
            convertedString: &converted,
            usedLossyConversion: &usedLossy
        )
        guard rawEncoding != 0, !usedLossy.boolValue else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        let detected = String.Encoding(rawValue: rawEncoding)

        // 8. Guard single-byte encodings against corrupted/truncated UTF-8 and bare 0xFF sentinels.
        if detected == .windowsCP1252 || detected == .windowsCP1251 {
            if isLikelyCorruptedUTF8(scan, truncated: truncated) || scan.onlyFFHighBytes {
                throw CocoaError(.fileReadInapplicableStringEncoding)
            }
        }

        guard let strictResult = decodeStrictWithTrailingCount(data, encoding: detected, truncated: truncated),
              !strictResult.text.unicodeScalars.contains(where: isBinaryScalar) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }

        if detected == .windowsCP1251 && !looksLikeCyrillicText(strictResult.text) {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }

        return Decoded(text: strictResult.text, encoding: detected, hasBOM: false, trimmedTrailingBytes: strictResult.trimmedTrailingBytes)
    }

    private static func decodeUTF16WithTrailingCount(_ payload: Data, encoding: String.Encoding, truncated: Bool) throws -> (text: String, trimmedTrailingBytes: Int) {
        var slice = payload
        if truncated {
            if slice.count % 2 != 0 { slice = slice.dropLast(1) }
            if slice.count >= 2 {
                let lastUnit = utf16Unit(in: slice, at: slice.endIndex - 2, bigEndian: encoding == .utf16BigEndian)
                if (0xD800...0xDBFF).contains(lastUnit) {
                    slice = slice.dropLast(2)
                }
            }
        } else if slice.count % 2 != 0 {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        guard let text = String(data: slice, encoding: encoding),
              !text.unicodeScalars.contains(where: isBinaryScalar) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return (text, payload.count - slice.count)
    }

    private static func decodeUTF32WithTrailingCount(_ payload: Data, encoding: String.Encoding, truncated: Bool) throws -> (text: String, trimmedTrailingBytes: Int) {
        var slice = payload
        let remainder = slice.count % 4
        if remainder != 0 {
            guard truncated else { throw CocoaError(.fileReadInapplicableStringEncoding) }
            slice = slice.dropLast(remainder)
        }
        guard let text = String(data: slice, encoding: encoding),
              !text.unicodeScalars.contains(where: isBinaryScalar) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return (text, payload.count - slice.count)
    }

    fileprivate static func utf16Unit(in data: Data, at index: Data.Index, bigEndian: Bool) -> UInt16 {
        let a = UInt16(data[index])
        let b = UInt16(data[index + 1])
        return bigEndian ? (a << 8) | b : (b << 8) | a
    }

    fileprivate static func utf32Scalar(in data: Data, at index: Data.Index, bigEndian: Bool) -> UInt32 {
        let b0 = UInt32(data[index]), b1 = UInt32(data[index + 1]),
            b2 = UInt32(data[index + 2]), b3 = UInt32(data[index + 3])
        return bigEndian
            ? (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
            : (b3 << 24) | (b2 << 16) | (b1 << 8) | b0
    }

    private static func detectBOMlessUTF16Encoding(_ data: Data) -> String.Encoding? {
        guard data.count >= 4 else { return nil }
        let sampleLen = min(data.count, 4096) & ~1
        guard sampleLen >= 4 else { return nil }
        return data.withUnsafeBytes { raw -> String.Encoding? in
            guard let base = raw.baseAddress else { return nil }
            // Fast bail-out when there is no NUL byte in the header sample.
            guard memchr(base, 0, sampleLen) != nil else { return nil }
            let bytes = raw.bindMemory(to: UInt8.self)
            var evenNul = 0, oddNul = 0
            var leAscii = 0, beAscii = 0
            let pairs = sampleLen / 2
            for i in 0..<pairs {
                let b0 = bytes[i * 2]
                let b1 = bytes[i * 2 + 1]
                if b0 == 0 && b1 == 0 { return nil }
                if b0 == 0 {
                    evenNul += 1
                    if isTextASCII(b1) { beAscii += 1 }
                }
                if b1 == 0 {
                    oddNul += 1
                    if isTextASCII(b0) { leAscii += 1 }
                }
            }
            if oddNul >= 2 && evenNul == 0 && leAscii == oddNul && leAscii * 5 >= pairs {
                return .utf16LittleEndian
            }
            if evenNul >= 2 && oddNul == 0 && beAscii == evenNul && beAscii * 5 >= pairs {
                return .utf16BigEndian
            }
            return nil
        }
    }

    private static func isTextASCII(_ byte: UInt8) -> Bool {
        (byte >= 0x20 && byte <= 0x7E) || byte == 0x09 || byte == 0x0A || byte == 0x0C || byte == 0x0D
    }

    private static func isBinaryASCIIControlByte(_ byte: UInt8) -> Bool {
        byte == 0x00 || byte == 0x7F || (byte < 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0C && byte != 0x0D)
    }

    private static func containsBinaryASCIIControlByte(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for b in bytes where isBinaryASCIIControlByte(b) {
                return true
            }
            return false
        }
    }

    private static func isBinaryScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if v == 0 || v == 0x7F { return true }
        if v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0C && v != 0x0D { return true }
        return false
    }

    /// Returns true only if `tail` is a genuinely completable leading prefix of a valid UTF-8 scalar,
    /// enforcing lead-specific second-byte bounds (rejecting overlong E0 80, surrogate ED A0, out-of-range F4 90/BF).
    private static func isValidIncompleteUTF8Tail(_ tail: [UInt8]) -> Bool {
        guard let lead = tail.first, !tail.isEmpty else { return false }
        let expected: Int
        if (0xC2...0xDF).contains(lead) {
            expected = 2
        } else if (0xE0...0xEF).contains(lead) {
            expected = 3
        } else if (0xF0...0xF4).contains(lead) {
            expected = 4
        } else {
            return false
        }
        guard tail.count < expected else { return false }
        if tail.count >= 2 {
            let b1 = tail[1]
            let validSecond: Bool
            switch lead {
            case 0xE0: validSecond = (0xA0...0xBF).contains(b1)
            case 0xED: validSecond = (0x80...0x9F).contains(b1)
            case 0xF0: validSecond = (0x90...0xBF).contains(b1)
            case 0xF4: validSecond = (0x80...0x8F).contains(b1)
            default:   validSecond = (0x80...0xBF).contains(b1)
            }
            guard validSecond else { return false }
        }
        if tail.count >= 3 {
            guard (0x80...0xBF).contains(tail[2]) else { return false }
        }
        return true
    }

    private struct ByteScan {
        var hasBinaryControlByte = false
        var firstHighOffset: Int? = nil
        var sawHighByte = false
        var sawNonFFHighByte = false
        var validUTF8MultibyteCount = 0
        var validUTF8MultibyteBytes = 0
        var invalidNonASCIIBytes = 0
        var trailingIncompleteUTF8Bytes = 0
        var onlyFFHighBytes: Bool { sawHighByte && !sawNonFFHighByte }
    }

    private static func scanBytes(_ data: Data) -> ByteScan {
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var result = ByteScan()
            var i = 0
            let count = bytes.count
            while i < count {
                let b = bytes[i]
                if b < 0x80 {
                    if isBinaryASCIIControlByte(b) {
                        result.hasBinaryControlByte = true
                        return result
                    }
                    i += 1
                    continue
                }
                if result.firstHighOffset == nil { result.firstHighOffset = i }
                result.sawHighByte = true
                if b != 0xFF { result.sawNonFFHighByte = true }

                // Check UTF-8 multibyte sequence validity starting at i.
                if b >= 0xC2 && b <= 0xDF {
                    if i + 1 < count {
                        let b1 = bytes[i + 1]
                        if b1 >= 0x80 && b1 <= 0xBF {
                            result.sawNonFFHighByte = true
                            result.validUTF8MultibyteCount += 1
                            result.validUTF8MultibyteBytes += 2
                            i += 2
                            continue
                        }
                    } else {
                        result.trailingIncompleteUTF8Bytes = 1
                        result.invalidNonASCIIBytes += 1
                        break
                    }
                } else if b >= 0xE0 && b <= 0xEF {
                    if i + 2 < count {
                        let b1 = bytes[i + 1], b2 = bytes[i + 2]
                        let validSecond = (b == 0xE0 ? (0xA0...0xBF).contains(b1)
                                           : b == 0xED ? (0x80...0x9F).contains(b1)
                                           : (0x80...0xBF).contains(b1))
                        if validSecond && (0x80...0xBF).contains(b2) {
                            result.sawNonFFHighByte = true
                            result.validUTF8MultibyteCount += 1
                            result.validUTF8MultibyteBytes += 3
                            i += 3
                            continue
                        }
                    } else {
                        let tail = Array(bytes[i..<count])
                        if isValidIncompleteUTF8Tail(tail) {
                            result.trailingIncompleteUTF8Bytes = tail.count
                        }
                        result.invalidNonASCIIBytes += tail.count
                        break
                    }
                } else if b >= 0xF0 && b <= 0xF4 {
                    if i + 3 < count {
                        let b1 = bytes[i + 1], b2 = bytes[i + 2], b3 = bytes[i + 3]
                        let validSecond = (b == 0xF0 ? (0x90...0xBF).contains(b1)
                                           : b == 0xF4 ? (0x80...0x8F).contains(b1)
                                           : (0x80...0xBF).contains(b1))
                        if validSecond && (0x80...0xBF).contains(b2) && (0x80...0xBF).contains(b3) {
                            result.sawNonFFHighByte = true
                            result.validUTF8MultibyteCount += 1
                            result.validUTF8MultibyteBytes += 4
                            i += 4
                            continue
                        }
                    } else {
                        let tail = Array(bytes[i..<count])
                        if isValidIncompleteUTF8Tail(tail) {
                            result.trailingIncompleteUTF8Bytes = tail.count
                        }
                        result.invalidNonASCIIBytes += tail.count
                        break
                    }
                }

                result.invalidNonASCIIBytes += 1
                i += 1
            }
            return result
        }
    }

    private static func isLikelyCorruptedUTF8(_ scan: ByteScan, truncated: Bool) -> Bool {
        if scan.validUTF8MultibyteCount > 0 && scan.validUTF8MultibyteBytes >= scan.invalidNonASCIIBytes {
            return true
        }
        if !truncated && scan.trailingIncompleteUTF8Bytes > 0 && scan.invalidNonASCIIBytes == scan.trailingIncompleteUTF8Bytes {
            return true
        }
        return false
    }

    private static func looksLikeCyrillicText(_ text: String) -> Bool {
        var maxRun = 0
        var currentRun = 0
        var cyrillicCount = 0
        var nonASCIILetterCount = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x0400...0x04FF).contains(v) {
                cyrillicCount += 1
                nonASCIILetterCount += 1
                currentRun += 1
                if currentRun > maxRun { maxRun = currentRun }
            } else {
                currentRun = 0
                if v >= 0x80 && CharacterSet.letters.contains(scalar) {
                    nonASCIILetterCount += 1
                }
            }
        }
        return maxRun >= 3 && cyrillicCount >= 3 && cyrillicCount * 2 >= max(1, nonASCIILetterCount)
    }

    private static func detectionSample(from data: Data, firstHighOffset: Int?, truncated: Bool) -> Data {
        let maxSample = 64 * 1024
        guard data.count > maxSample else {
            return trimSampleTail(data, truncated: truncated)
        }
        let highIndex = firstHighOffset.map { data.startIndex + $0 } ?? data.startIndex
        var start = data.startIndex
        if highIndex > data.startIndex {
            let lookback = min(256, highIndex - data.startIndex)
            let searchStart = highIndex - lookback
            if let nl = data[searchStart..<highIndex].lastIndex(of: 0x0A) {
                start = nl + 1
            } else {
                start = highIndex
            }
        }
        let end = min(data.endIndex, start + maxSample)
        let slice = Data(data[start..<end])
        return trimSampleTail(slice, truncated: truncated || end < data.endIndex)
    }

    private static func trimSampleTail(_ slice: Data, truncated: Bool) -> Data {
        guard truncated, slice.count > 16 else { return slice }
        if let firstHigh = slice.firstIndex(where: { $0 >= 0x80 }),
           let nl = slice.lastIndex(of: 0x0A),
           nl > firstHigh {
            return Data(slice[slice.startIndex...nl])
        }
        var trimmed = slice
        var dropped = 0
        while dropped < 3, let last = trimmed.last, last >= 0x80 {
            trimmed = trimmed.dropLast(1)
            dropped += 1
        }
        return trimmed
    }

    private static func decodeStrictWithTrailingCount(_ data: Data, encoding: String.Encoding, truncated: Bool) -> (text: String, trimmedTrailingBytes: Int)? {
        if let text = String(data: data, encoding: encoding) { return (text, 0) }
        guard truncated else { return nil }
        for removed in 1...min(3, data.count) {
            if let text = String(data: data.dropLast(removed), encoding: encoding) {
                return (text, removed)
            }
        }
        return nil
    }

    /// Decodes UTF-8, leaving out only a genuinely completable incomplete final character,
    /// and reports the exact number of trimmed trailing bytes (Q20-12).
    static func completeUTF8PrefixWithTrimCount(_ data: Data) -> (text: String, trimmedTrailingBytes: Int)? {
        guard !containsBinaryASCIIControlByte(data) else { return nil }
        // Validate strict UTF-8 via Foundation, then decode via Swift UTF8 so a leading U+FEFF
        // is NOT silently stripped here (file-start BOMs are handled explicitly at byte 0; Q7-11).
        if String(data: data, encoding: .utf8) != nil { return (String(decoding: data, as: UTF8.self), 0) }
        guard !data.isEmpty else { return ("", 0) }
        for removed in 1...min(3, data.count) {
            let prefix = data.dropLast(removed)
            let tail = Array(data.suffix(removed))
            if isValidIncompleteUTF8Tail(tail),
               String(data: prefix, encoding: .utf8) != nil {
                return (String(decoding: prefix, as: UTF8.self), removed)
            }
        }
        return nil
    }

    static func completeUTF8Prefix(_ data: Data) -> String? {
        completeUTF8PrefixWithTrimCount(data)?.text
    }
}

/// Descriptor-safe bounded regular-file reader (single `open`/`openat` + `fstat` + bounded `read` on the same fd).
enum BoundedFileReader {
    static let documentLimit = 32 * 1024 * 1024

    static func mapPOSIXError(_ err: Int32, symlinkAsUnsupportedScheme: Bool = false) -> Error {
        switch err {
        case ENOENT, ENOTDIR:
            return CocoaError(.fileReadNoSuchFile)
        case ELOOP:
            return CocoaError(symlinkAsUnsupportedScheme ? .fileReadUnsupportedScheme : .fileReadNoPermission)
        case EACCES, EPERM:
            return CocoaError(.fileReadNoPermission)
        case EISDIR:
            return CocoaError(.fileReadUnsupportedScheme)
        default:
            return NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
    }

    private static func validateRelativeComponents(_ components: [String]) throws {
        guard !components.isEmpty else { throw CocoaError(.fileReadNoPermission) }
        for component in components {
            guard !component.isEmpty,
                  component != ".",
                  component != "..",
                  !component.contains("/"),
                  !component.contains("\0") else {
                throw CocoaError(.fileReadNoPermission)
            }
        }
    }

    /// Normalizes only macOS fixed root-level OS symlinks (`/var`, `/tmp`, `/etc` -> `/private/...`)
    /// without resolving user-controlled symlinks along the path.
    private static func normalizeFixedOSRootPrefix(_ path: String) -> String {
        for prefix in ["/var", "/tmp", "/etc"] {
            if path == prefix || path.hasPrefix(prefix + "/") {
                return "/private" + path
            }
        }
        return path
    }

    /// Walks EVERY directory component from `/` down through `rootURL` using
    /// `openat(..., O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)` so neither `rootURL` nor any
    /// ancestor can be swapped to a symlink after resolution.
    static func openDirectoryNoFollow(
        _ rootURL: URL,
        expectedIdentity: FileIdentity? = nil
    ) throws -> (dirFD: Int32, identity: FileIdentity) {
        let stdPath = rootURL.standardizedFileURL.path
        guard stdPath.hasPrefix("/") else { throw CocoaError(.fileReadNoPermission) }
        // Do NOT re-run URL.standardizedFileURL after normalizeFixedOSRootPrefix:
        // Foundation strips `/private` back off `/private/var`, `/private/tmp`, `/private/etc`.
        let normalizedPath = normalizeFixedOSRootPrefix(stdPath)
        let components = normalizedPath.split(separator: "/").map(String.init)
        var currentFD: Int32 = Darwin.open("/", O_SEARCH | O_DIRECTORY | O_CLOEXEC)
        guard currentFD >= 0 else { throw mapPOSIXError(errno) }

        for component in components {
            guard !component.isEmpty, component != ".", component != "..", !component.contains("\0") else {
                Darwin.close(currentFD)
                throw CocoaError(.fileReadNoPermission)
            }
            let nextFD: Int32 = component.withCString { cName in
                Darwin.openat(currentFD, cName, O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            let savedErrno = errno
            Darwin.close(currentFD)
            guard nextFD >= 0 else { throw mapPOSIXError(savedErrno) }
            currentFD = nextFD
        }

        var st = stat()
        guard Darwin.fstat(currentFD, &st) == 0 else {
            let savedErrno = errno
            Darwin.close(currentFD)
            throw mapPOSIXError(savedErrno)
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            Darwin.close(currentFD)
            throw CocoaError(.fileReadNoPermission)
        }
        let id = FileIdentity(st)
        if let expectedIdentity, id != expectedIdentity {
            Darwin.close(currentFD)
            throw CocoaError(.fileReadNoPermission)
        }
        return (currentFD, id)
    }

    /// Walks EVERY directory component from `/` through `rootURL` and intermediate descendants
    /// using `openat(..., O_SEARCH | O_DIRECTORY | O_NOFOLLOW)` and returns the owned directory descriptor
    /// of the leaf's parent directory plus the leaf name and verified root identity.
    private static func openParentDirectoryNoFollow(
        relativeTo rootURL: URL,
        relativeComponents: [String],
        expectedRootIdentity: FileIdentity? = nil
    ) throws -> (dirFD: Int32, leafName: String, rootIdentity: FileIdentity) {
        try validateRelativeComponents(relativeComponents)
        var (currentFD, rootIdentity) = try openDirectoryNoFollow(rootURL, expectedIdentity: expectedRootIdentity)

        for dirComponent in relativeComponents.dropLast() {
            let nextFD: Int32 = dirComponent.withCString { cName in
                Darwin.openat(currentFD, cName, O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            let savedErrno = errno
            Darwin.close(currentFD)
            guard nextFD >= 0 else { throw mapPOSIXError(savedErrno) }
            currentFD = nextFD
        }
        return (currentFD, relativeComponents.last!, rootIdentity)
    }

    /// Securely stats a regular file beneath `rootURL` without following any symlink component
    /// (including `rootURL` itself and every ancestor).
    static func statSecureNoFollow(
        relativeTo rootURL: URL,
        relativeComponents: [String],
        expectedRootIdentity: FileIdentity? = nil
    ) throws -> (identity: FileIdentity, size: UInt64, stat: stat, rootIdentity: FileIdentity) {
        let (dirFD, leaf, rootIdentity) = try openParentDirectoryNoFollow(
            relativeTo: rootURL,
            relativeComponents: relativeComponents,
            expectedRootIdentity: expectedRootIdentity
        )
        defer { Darwin.close(dirFD) }
        var st = stat()
        let rc: Int32 = leaf.withCString { cName in
            Darwin.fstatat(dirFD, cName, &st, AT_SYMLINK_NOFOLLOW)
        }
        guard rc == 0 else { throw mapPOSIXError(errno) }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw (st.st_mode & S_IFMT) == S_IFLNK
                ? CocoaError(.fileReadNoPermission)
                : CocoaError(.fileReadUnsupportedScheme)
        }
        guard st.st_size >= 0 else { throw CocoaError(.fileReadUnknown) }
        return (FileIdentity(st), UInt64(st.st_size), st, rootIdentity)
    }

    /// Opens a regular file beneath `rootURL` without following any symlink component,
    /// returning an owned descriptor and its `fstat` metadata.
    static func openSecureNoFollow(
        relativeTo rootURL: URL,
        relativeComponents: [String],
        expectedRootIdentity: FileIdentity? = nil
    ) throws -> (fd: Int32, stat: stat) {
        let (dirFD, leaf, _) = try openParentDirectoryNoFollow(
            relativeTo: rootURL,
            relativeComponents: relativeComponents,
            expectedRootIdentity: expectedRootIdentity
        )
        let leafFD: Int32 = leaf.withCString { cName in
            Darwin.openat(dirFD, cName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        let savedErrno = errno
        Darwin.close(dirFD)
        guard leafFD >= 0 else { throw mapPOSIXError(savedErrno) }

        var st = stat()
        guard Darwin.fstat(leafFD, &st) == 0 else {
            let err = errno
            Darwin.close(leafFD)
            throw mapPOSIXError(err)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(leafFD)
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        return (leafFD, st)
    }

    /// Reads at most `maxBytes` from an already-opened regular-file descriptor verified via `fstat`.
    static func read(
        fromFileDescriptor fd: Int32,
        stat: stat,
        maxBytes: Int,
        expectedIdentity: FileIdentity? = nil,
        shouldCancel: (() -> Bool)? = nil
    ) throws -> Data {
        guard maxBytes >= 0 else { throw CocoaError(.fileReadTooLarge) }
        guard (stat.st_mode & S_IFMT) == S_IFREG else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        if let expectedIdentity {
            guard FileIdentity(stat) == expectedIdentity else {
                throw CocoaError(.fileReadNoPermission)
            }
        }
        guard stat.st_size >= 0 && UInt64(stat.st_size) <= UInt64(maxBytes) else {
            throw CocoaError(.fileReadTooLarge)
        }
        if shouldCancel?() == true { throw CocoaError(.userCancelled) }

        let initialCapacity = min(Int(stat.st_size), min(maxBytes, 1024 * 1024))
        var data = Data()
        data.reserveCapacity(initialCapacity)
        let chunkSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        while true {
            if shouldCancel?() == true { throw CocoaError(.userCancelled) }
            let remaining = (maxBytes + 1) - data.count
            if remaining <= 0 {
                throw CocoaError(.fileReadTooLarge)
            }
            let toRead = min(chunkSize, remaining)
            let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base, toRead)
            }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw mapPOSIXError(errno)
            }
            if bytesRead == 0 {
                break
            }
            data.append(buffer, count: bytesRead)
            if data.count > maxBytes {
                throw CocoaError(.fileReadTooLarge)
            }
        }
        return data
    }

    /// Descriptor-safe read beneath a trusted root directory with zero symlink traversal,
    /// optional root and leaf identity pinning, and post-read `fstat` to detect mid-read writes.
    static func readSecure(
        relativeTo rootURL: URL,
        relativeComponents: [String],
        maxBytes: Int,
        expectedIdentity: FileIdentity? = nil,
        expectedRootIdentity: FileIdentity? = nil,
        shouldCancel: (() -> Bool)? = nil
    ) throws -> (data: Data, identity: FileIdentity, stat: stat, postStat: stat) {
        let (fd, st) = try openSecureNoFollow(
            relativeTo: rootURL,
            relativeComponents: relativeComponents,
            expectedRootIdentity: expectedRootIdentity
        )
        defer { Darwin.close(fd) }
        let data = try read(
            fromFileDescriptor: fd,
            stat: st,
            maxBytes: maxBytes,
            expectedIdentity: expectedIdentity,
            shouldCancel: shouldCancel
        )
        var post = stat()
        guard Darwin.fstat(fd, &post) == 0 else { throw mapPOSIXError(errno) }
        return (data, FileIdentity(st), st, post)
    }

    struct FileRevisionSnapshot: Equatable, Hashable, Sendable {
        let identity: FileIdentity
        let size: UInt64
        let modifiedSec: Int
        let modifiedNsec: Int
        let changedSec: Int
        let changedNsec: Int

        init(_ st: stat) {
            self.identity = FileIdentity(st)
            self.size = st.st_size >= 0 ? UInt64(st.st_size) : 0
            self.modifiedSec = st.st_mtimespec.tv_sec
            self.modifiedNsec = st.st_mtimespec.tv_nsec
            self.changedSec = st.st_ctimespec.tv_sec
            self.changedNsec = st.st_ctimespec.tv_nsec
        }

        init(
            identity: FileIdentity,
            size: UInt64,
            modifiedSec: Int,
            modifiedNsec: Int,
            changedSec: Int = 0,
            changedNsec: Int = 0
        ) {
            self.identity = identity
            self.size = size
            self.modifiedSec = modifiedSec
            self.modifiedNsec = modifiedNsec
            self.changedSec = changedSec
            self.changedNsec = changedNsec
        }

        var modificationDate: Date {
            Date(timeIntervalSince1970: TimeInterval(modifiedSec) + TimeInterval(modifiedNsec) / 1_000_000_000.0)
        }
    }

    static func revision(at url: URL, rejectSymlink: Bool = false) -> FileRevisionSnapshot? {
        var st = stat()
        let rc = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return rejectSymlink ? Darwin.lstat(path, &st) : stat(path, &st)
        }
        guard rc == 0 else { return nil }
        if rejectSymlink && (st.st_mode & S_IFMT) == S_IFLNK {
            return nil
        }
        return FileRevisionSnapshot(st)
    }

    /// Error wrapper preserving the descriptor's `FileRevisionSnapshot` captured before a read failure
    /// (such as `fileReadTooLarge`), so file monitors can suppress repeated identical warnings without
    /// pinning an unrelated later save.
    struct ReadWithRevisionError: Error {
        let underlying: Error
        let capturedRevision: FileRevisionSnapshot
    }

    /// Reads a regular file on a single open descriptor and captures matching pre/post `fstat`
    /// revision metadata so concurrent writes are detected rather than binding old bytes to new metadata.
    static func readWithRevision(
        _ url: URL,
        maxBytes: Int,
        rejectSymlink: Bool = true,
        shouldCancel: (() -> Bool)? = nil,
        beforeFinalStat: (() -> Void)? = nil
    ) throws -> (data: Data, revision: FileRevisionSnapshot, changedDuringRead: Bool) {
        let flags = O_RDONLY | O_NONBLOCK | O_CLOEXEC | (rejectSymlink ? O_NOFOLLOW : 0)
        let fd: Int32 = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.open(path, flags)
        }
        guard fd >= 0 else { throw mapPOSIXError(errno, symlinkAsUnsupportedScheme: true) }
        defer { Darwin.close(fd) }

        var pre = stat()
        guard Darwin.fstat(fd, &pre) == 0 else { throw mapPOSIXError(errno) }
        let preRevision = FileRevisionSnapshot(pre)
        let data: Data
        do {
            data = try read(
                fromFileDescriptor: fd,
                stat: pre,
                maxBytes: maxBytes,
                expectedIdentity: preRevision.identity,
                shouldCancel: shouldCancel
            )
        } catch {
            throw ReadWithRevisionError(underlying: error, capturedRevision: preRevision)
        }
        beforeFinalStat?()
        var post = stat()
        let postOK = Darwin.fstat(fd, &post) == 0
        let postRevision = postOK ? FileRevisionSnapshot(post) : preRevision
        let pathRevision = revision(at: url, rejectSymlink: rejectSymlink)
        let changed = !postOK
            || postRevision != preRevision
            || pathRevision != preRevision
        return (data, preRevision, changed)
    }

    /// Descriptor-safe regular-file read at `url` (single `open` + `fstat` + bounded read on the same fd).
    static func read(
        _ url: URL,
        maxBytes: Int,
        rejectSymlink: Bool = true,
        expectedIdentity: FileIdentity? = nil,
        shouldCancel: (() -> Bool)? = nil
    ) throws -> Data {
        let flags = O_RDONLY | O_NONBLOCK | O_CLOEXEC | (rejectSymlink ? O_NOFOLLOW : 0)
        let fd: Int32 = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.open(path, flags)
        }
        guard fd >= 0 else { throw mapPOSIXError(errno, symlinkAsUnsupportedScheme: true) }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else { throw mapPOSIXError(errno) }
        return try read(
            fromFileDescriptor: fd,
            stat: st,
            maxBytes: maxBytes,
            expectedIdentity: expectedIdentity,
            shouldCancel: shouldCancel
        )
    }
}

/// Quick Look Markdown read limits. TSV keeps its own bounded preview and the
/// app keeps `BoundedFileReader.documentLimit`.
enum MarkdownPreviewPolicy {
    static let previewLimit = 2 * 1024 * 1024
    static func readLimit(for url: URL) -> Int {
        url.pathExtension.lowercased() == "tsv" ? PreviewFileReader.previewLimit : previewLimit
    }
}

/// Localization keys for the incomplete-preview notice and the tail-window status line.
enum PreviewLimitNotice {
    /// The status line under the incomplete-preview panel, and its Follow counterpart.
    static let headStatus = "Showing the first %1$@ of %2$@; the rest is not shown. Click Follow Changes to see the end."
    static let limitedHeadStatus = "Showing the first %1$@ of %2$@."
    static let tailStatus = "Showing the last %1$@ of %2$@."
    static let tailPendingStatus = "Showing %1$@ of %2$@; newer changes are waiting."
}

/// Chooses where a window that must start at or after `cut` begins: a line outside a
/// top-level fence that follows a blank line AND has visible content after it; otherwise the
/// first line outside a fence after the cut that has visible content after it; otherwise the
/// first line after the cut that has visible content after it (Q25-01, Q26-02).
struct WindowStartFinder {
    let cut: UInt64
    let size: UInt64
    private(set) var safe: (byte: UInt64, line: Int)?
    private var pendingSafe: (byte: UInt64, line: Int)?
    private(set) var outsideFence: (byte: UInt64, line: Int)?
    private var pendingOutsideFence: (byte: UInt64, line: Int)?
    private(set) var afterCut: (byte: UInt64, line: Int)?
    private var pendingAfterCut: (byte: UInt64, line: Int)?
    private(set) var linesBeforeCut = 0

    init(cut: UInt64, size: UInt64) {
        self.cut = cut
        self.size = size
    }

    var start: (byte: UInt64, line: Int)? { safe ?? outsideFence ?? afterCut }

    /// Use as `MarkdownLineScanner.feed`'s callback; returns true once a safe line with visible content is found.
    mutating func lineEnded(next: UInt64, wasBlank: Bool, lines: Int, inFence: Bool) -> Bool {
        if !wasBlank {
            if afterCut == nil, let pending = pendingAfterCut {
                afterCut = pending
                pendingAfterCut = nil
            }
            if outsideFence == nil, let pending = pendingOutsideFence {
                outsideFence = pending
                pendingOutsideFence = nil
            }
            if let pending = pendingSafe {
                safe = pending
                pendingSafe = nil
                return true
            }
        }
        if next <= cut { linesBeforeCut = lines }
        guard next >= cut, next < size else { return false }
        if afterCut == nil && pendingAfterCut == nil { pendingAfterCut = (next, lines) }
        guard !inFence else { return false }
        if outsideFence == nil && pendingOutsideFence == nil { pendingOutsideFence = (next, lines) }
        if wasBlank { pendingSafe = (next, lines) }
        return false
    }

    /// Promotes trailing line-boundary candidates at EOF only when visible non-whitespace bytes follow them (Q25-01, Q26-02).
    mutating func finalizeEOF(hasTrailingVisibleBytes: Bool) {
        guard hasTrailingVisibleBytes else { return }
        if afterCut == nil, let pending = pendingAfterCut {
            afterCut = pending
            pendingAfterCut = nil
        }
        if outsideFence == nil, let pending = pendingOutsideFence {
            outsideFence = pending
            pendingOutsideFence = nil
        }
        if safe == nil, let pending = pendingSafe {
            safe = pending
            pendingSafe = nil
        }
    }
}

/// Counts lines and tracks top-level fenced code blocks in bytes fed in chunks.
/// Fences inside list items or block quotes are not recognised.
/// Recognizes LF (`\n`), CRLF (`\r\n`), and bare CR (`\r`) line endings uniformly (S5-09),
/// and validates that backtick fence info strings contain no backticks (S5-10).
struct MarkdownLineScanner {
    private(set) var offset: UInt64 = 0
    private(set) var line = 0
    private(set) var inFence = false
    private var fenceByte: UInt8 = 0
    private var fenceLength = 0
    // Current line: 0 leading spaces, 1 in a ` or ~ run, 2 after the run, 3 no fence marker.
    private var phase: UInt8 = 0
    private var leading = 0
    private var markerByte: UInt8 = 0
    private var run = 0
    private var trailing = false
    private var infoHasBacktick = false
    private var blank = true
    var hasNonWhitespaceOnCurrentLine: Bool { !blank }
    private var pendingCR = false
    private var pendingCROffset: UInt64 = 0
    /// Tracks an unmatched UTF-16 high surrogate (0xD800...0xDBFF) so a trailing incomplete
    /// surrogate pair at EOF is not treated as visible content that promotes a blank-line
    /// boundary to an empty tail (Q28-05).
    private var pendingHighSurrogate = false
    /// Tracks UTF-8 BOM (EF BB BF) at physical file offset 0 (0=expecting EF, 1=saw EF, 2=saw EF BB, 3=done). (S2-06)
    private var bomPhase: UInt8 = 0

    /// Resets per-line scanning state and positions the scanner at `newOffset` for bounded lookback scans (Q7-09).
    mutating func seek(toByteOffset newOffset: UInt64) {
        offset = newOffset
        line = 0
        inFence = false
        fenceByte = 0
        fenceLength = 0
        phase = 0
        leading = 0
        pendingHighSurrogate = false
        markerByte = 0
        run = 0
        trailing = false
        infoHasBacktick = false
        blank = true
        pendingCR = false
        pendingCROffset = 0
        bomPhase = newOffset == 0 ? 0 : 3
    }

    private mutating func closeCurrentLine(nextOffset: UInt64) -> Bool {
        if run >= 3 {
            if !inFence {
                let validOpener = (markerByte != 0x60) || !infoHasBacktick
                if validOpener {
                    inFence = true
                    fenceByte = markerByte
                    fenceLength = run
                }
            } else if markerByte == fenceByte && run >= fenceLength && !trailing {
                inFence = false
            }
        }
        let wasBlank = blank
        line += 1
        phase = 0; leading = 0; markerByte = 0; run = 0; trailing = false; infoHasBacktick = false; blank = true
        offset = nextOffset
        return wasBlank
    }

    private mutating func consumeNonNewlineByte(_ byte: UInt8) {
        let space = byte == 0x20 || byte == 0x09
        if !space { blank = false }
        switch phase {
        case 0:
            if byte == 0x20 && leading < 3 { leading += 1 }
            else if byte == 0x60 || byte == 0x7E { phase = 1; markerByte = byte; run = 1 }
            else { phase = 3 }
        case 1:
            if byte == markerByte {
                run += 1
            } else {
                phase = 2
                if !space { trailing = true }
                if byte == 0x60 { infoHasBacktick = true }
            }
        case 2:
            if !space { trailing = true }
            if byte == 0x60 { infoHasBacktick = true }
        default:
            break
        }
    }

    /// Feeds bytes. After each newline, `lineEnded` receives the next line's start,
    /// whether the ended line was blank, the lines completed and whether a fence is
    /// open after it; returning true stops the scan.
    mutating func feed(_ bytes: UnsafeRawBufferPointer, lineEnded: (_ next: UInt64, _ wasBlank: Bool, _ lines: Int, _ inFence: Bool) -> Bool) -> Bool {
        feedWithSnapshot(bytes) { state, wasBlank in
            lineEnded(state.offset, wasBlank, state.line, state.inFence)
        }
    }

    mutating func feedWithSnapshot(
        _ bytes: UnsafeRawBufferPointer,
        shouldCancel: (() -> Bool)? = nil,
        lineEnded: (_ state: MarkdownLineScanner, _ wasBlank: Bool) -> Bool
    ) -> Bool {
        guard let base = bytes.baseAddress else { return false }
        let start = offset
        var index = 0
        // Cache the next LF index within this chunk so pure-CR short-line files stay strictly O(N)
        // instead of rescanning the remainder of a 4 MiB chunk on every line (S2-02).
        var nextLFIndex = -1
        var lineChecks = 0
        while index < bytes.count {
            if let shouldCancel, (lineChecks & 0xFFF) == 0, shouldCancel() {
                return true
            }
            if bomPhase == 3 && !pendingCR && !blank && (phase == 3 || (phase == 2 && trailing && (inFence || markerByte != 0x60 || infoHasBacktick))) {
                if nextLFIndex < index {
                    let remaining = bytes.count - index
                    if let lfPtr = memchr(base + index, 0x0A, remaining) {
                        nextLFIndex = base.distance(to: UnsafeRawPointer(lfPtr))
                    } else {
                        nextLFIndex = bytes.count
                    }
                }
                let crSearchLen = nextLFIndex - index
                let crPtr = crSearchLen > 0 ? memchr(base + index, 0x0D, crSearchLen) : nil
                let nextBreak = crPtr.map { base.distance(to: UnsafeRawPointer($0)) } ?? nextLFIndex
                if nextBreak >= bytes.count { break }
                index = nextBreak
            }
            let byte = bytes[index]
            index += 1
            lineChecks &+= 1
            let byteEndOffset = start + UInt64(index)

            // Skip UTF-8 BOM (EF BB BF) strictly once at physical file offset 0 while preserving exact physical byte offsets (S2-06).
            if bomPhase < 3 {
                if bomPhase == 0 {
                    if start == 0 && index == 1 && byte == 0xEF {
                        bomPhase = 1
                        offset = byteEndOffset
                        continue
                    } else {
                        bomPhase = 3
                    }
                } else if bomPhase == 1 {
                    if byte == 0xBB {
                        bomPhase = 2
                        offset = byteEndOffset
                        continue
                    } else {
                        bomPhase = 3
                        consumeNonNewlineByte(0xEF)
                    }
                } else if bomPhase == 2 {
                    bomPhase = 3
                    if byte == 0xBF {
                        offset = byteEndOffset
                        continue
                    } else {
                        consumeNonNewlineByte(0xEF)
                        consumeNonNewlineByte(0xBB)
                    }
                }
            }

            if pendingCR {
                pendingCR = false
                if byte == 0x0A {
                    let wasBlank = closeCurrentLine(nextOffset: byteEndOffset)
                    let snapshot = self
                    if lineEnded(snapshot, wasBlank) { return true }
                    continue
                }
                let wasBlank = closeCurrentLine(nextOffset: pendingCROffset)
                let snapshot = self
                if lineEnded(snapshot, wasBlank) { return true }
            }

            if byte == 0x0D {
                pendingCR = true
                pendingCROffset = byteEndOffset
                offset = byteEndOffset
                continue
            }
            if byte == 0x0A {
                let wasBlank = closeCurrentLine(nextOffset: byteEndOffset)
                let snapshot = self
                if lineEnded(snapshot, wasBlank) { return true }
                continue
            }
            consumeNonNewlineByte(byte)
        }
        offset = start + UInt64(bytes.count)
        return false
    }

    /// Flushes a trailing bare CR (or partial non-BOM prefix) at EOF so final line counts and fence state stay exact.
    @discardableResult
    mutating func finishWithSnapshot(lineEnded: (_ state: MarkdownLineScanner, _ wasBlank: Bool) -> Bool) -> Bool {
        if bomPhase == 1 {
            bomPhase = 3
            consumeNonNewlineByte(0xEF)
        } else if bomPhase == 2 {
            bomPhase = 3
            consumeNonNewlineByte(0xEF)
            consumeNonNewlineByte(0xBB)
        }
        guard pendingCR else { return false }
        pendingCR = false
        let wasBlank = closeCurrentLine(nextOffset: pendingCROffset)
        let snapshot = self
        return lineEnded(snapshot, wasBlank)
    }

    /// Feeds one decoded fixed-width UTF-16/UTF-32 unit with its exact post-unit file byte offset
    /// through the same top-level fence and blank-line state machine as the UTF-8 scanner (S2-16, S5-09, S5-10, Q28-05).
    mutating func feedFixedWidthScalar(
        _ scalar: UInt32,
        nextByteOffset: UInt64,
        isUTF16: Bool = false,
        lineEnded: (_ next: UInt64, _ wasBlank: Bool, _ lines: Int, _ inFence: Bool) -> Bool
    ) -> Bool {
        if pendingCR {
            pendingCR = false
            if scalar == 0x0A {
                let wasBlank = closeCurrentLine(nextOffset: nextByteOffset)
                return lineEnded(offset, wasBlank, line, inFence)
            }
            let wasBlank = closeCurrentLine(nextOffset: pendingCROffset)
            if lineEnded(offset, wasBlank, line, inFence) { return true }
        }
        if scalar == 0x0D {
            if pendingHighSurrogate {
                pendingHighSurrogate = false
                consumeNonNewlineByte(0x78)
            }
            pendingCR = true
            pendingCROffset = nextByteOffset
            offset = nextByteOffset
            return false
        }
        if scalar == 0x0A {
            if pendingHighSurrogate {
                pendingHighSurrogate = false
                consumeNonNewlineByte(0x78)
            }
            let wasBlank = closeCurrentLine(nextOffset: nextByteOffset)
            return lineEnded(offset, wasBlank, line, inFence)
        }
        if isUTF16 && (0xD800...0xDBFF).contains(scalar) {
            if pendingHighSurrogate {
                consumeNonNewlineByte(0x78)
            }
            pendingHighSurrogate = true
            offset = nextByteOffset
            return false
        }
        if isUTF16 && (0xDC00...0xDFFF).contains(scalar) {
            pendingHighSurrogate = false
            consumeNonNewlineByte(0x78)
            offset = nextByteOffset
            return false
        }
        if pendingHighSurrogate {
            pendingHighSurrogate = false
            consumeNonNewlineByte(0x78)
        }
        let byte: UInt8 = scalar <= 0x7F ? UInt8(scalar) : 0x78
        consumeNonNewlineByte(byte)
        offset = nextByteOffset
        return false
    }

    @discardableResult
    mutating func finishFixedWidth(
        lineEnded: (_ next: UInt64, _ wasBlank: Bool, _ lines: Int, _ inFence: Bool) -> Bool
    ) -> Bool {
        finishWithSnapshot { state, wasBlank in
            lineEnded(state.offset, wasBlank, state.line, state.inFence)
        }
    }
}

/// Identity and timestamps used to skip reading unchanged preview files.
struct PreviewFileRevision: Equatable {
    fileprivate let device: dev_t
    fileprivate let inode: ino_t
    let size: UInt64
    private let modified: timespec
    private let changed: timespec
    fileprivate let flags: UInt32

    var identity: FileIdentity { FileIdentity(device: device, inode: inode) }

    var fileRevisionSnapshot: BoundedFileReader.FileRevisionSnapshot {
        BoundedFileReader.FileRevisionSnapshot(
            identity: identity,
            size: size,
            modifiedSec: modified.tv_sec,
            modifiedNsec: modified.tv_nsec,
            changedSec: changed.tv_sec,
            changedNsec: changed.tv_nsec
        )
    }

    func hasSameIdentity(as other: PreviewFileRevision) -> Bool {
        device == other.device && inode == other.inode
    }

    var isAppendOnly: Bool {
        (flags & UInt32(UF_APPEND | SF_APPEND)) != 0
    }

    fileprivate init(_ status: stat) throws {
        guard status.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnsupportedScheme) }
        device = status.st_dev
        inode = status.st_ino
        size = UInt64(status.st_size)
        modified = status.st_mtimespec
        changed = status.st_ctimespec
        flags = status.st_flags
    }

    internal static func syntheticForTesting(size: UInt64, modifiedSec: Int = 1000, inode: ino_t = 42) -> PreviewFileRevision {
        var st = stat()
        st.st_mode = S_IFREG | 0o600
        st.st_dev = 1
        st.st_ino = inode
        st.st_size = off_t(size)
        st.st_mtimespec = timespec(tv_sec: modifiedSec, tv_nsec: 0)
        st.st_ctimespec = timespec(tv_sec: modifiedSec, tv_nsec: 0)
        return try! PreviewFileRevision(st)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.size == rhs.size &&
            lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec &&
            lhs.changed.tv_sec == rhs.changed.tv_sec && lhs.changed.tv_nsec == rhs.changed.tv_nsec
    }
}

enum PreviewFileReader {
    /// Captures scanner state at a line boundary <= cut. Only reused when the file revision is
    /// unchanged or OS-enforced append-only (`UF_APPEND`/`SF_APPEND`) guarantees the skipped prefix
    /// could not have mutated in-place.
    struct TailScanCheckpoint {
        fileprivate let device: dev_t
        fileprivate let inode: ino_t
        let scanner: MarkdownLineScanner
        let lastLineWasBlank: Bool
        let revision: PreviewFileRevision
        let encoding: String.Encoding?
    }

    struct Snapshot {
        let content: String
        let isTruncated: Bool
        let revision: PreviewFileRevision
        var size: UInt64 { revision.size }
        /// For a tail window: where it starts in the file, and how many lines precede it.
        var startByte: UInt64 = 0
        var startLine = 0
        /// Length in bytes of a leading BOM present at byte 0 of the file (0 when absent).
        /// Used to distinguish BOM-only tail offsets (`startByte == leadingBOMBytes`, zero text omitted)
        /// from genuine mid-document tail slices without altering raw byte counts (R44 F-10).
        var leadingBOMBytes: UInt64 = 0
        /// True only when bytes of actual document text (after any leading BOM) were omitted before `startByte`.
        var omitsLeadingContent: Bool { startByte > leadingBOMBytes }
        var tailCheckpoint: TailScanCheckpoint? = nil
        /// Diagnostic metric: bytes scanned while locating the tail window start.
        var bytesScanned: UInt64 = 0
        /// True when an oversized growing file exceeded `maxPrefixScanBytes` and bounded tail lookback was used (Q7-09).
        var prefixScanBounded: Bool = false
        /// Detected text encoding of the document.
        var encoding: String.Encoding = .utf8
        /// True when decoding dropped 1–3 incomplete trailing bytes (UTF-8 partial scalar,
        /// odd UTF-16 byte or trailing high surrogate, incomplete UTF-32 unit, or partial multi-byte
        /// legacy character) so callers record the actual decoded byte end and signal pending bytes (Q9-20, Q22-09).
        var hasIncompleteTrailingSequence: Bool = false
        /// Number of raw bytes actually sampled for this snapshot (e.g., `prefix.count` for truncated
        /// head reads, or `nil` when sampling extended to `revision.size`; Q23-06).
        var sampledByteCount: UInt64? = nil
        /// Number of trailing bytes trimmed during decoding because they formed an incomplete character (Q22-09).
        var trimmedTrailingBytes: Int = 0
        /// Byte offset of the decoded visible end of the snapshot (`sampledEnd - trimmedTrailingBytes`; Q22-09, Q23-06).
        var displayedEndByte: UInt64 {
            let sampledEnd = sampledByteCount.map { startByte + $0 } ?? revision.size
            let trimmed = UInt64(max(0, trimmedTrailingBytes))
            return sampledEnd >= trimmed ? sampledEnd - trimmed : sampledEnd
        }
        /// Exact raw file bytes when the entire file fit within the preview limit (non-truncated),
        /// enabling byte-faithful reload synchronization for TSV documents without a second read (H8-04).
        var rawData: Data? = nil
        /// True when descriptor or path revision changed while reading the snapshot so callers can
        /// retry for a consistent size/content pair before size-dependent actions like Search (Q13-08, Q15-05).
        var changedDuringRead: Bool = false
        /// True when a tail read observed in-place truncation, short read, or file replacement so
        /// callers preserve the last usable preview and resample instead of displaying an empty tail (Q15-05).
        var tailTruncatedOrReplaced: Bool = false
        /// Largest file size observed at post-read stability check when the file grew during a tail read
        /// (allowing threshold eligibility checks such as the 32 MiB host limit to see growth immediately
        /// while keeping `revision` at the opening snapshot so the next poll still renders appended bytes; Q17-06).
        var observedPostReadSize: UInt64? = nil
        /// Descriptor-verified canonical filesystem path of the opened inode (`F_GETPATH`), bound to
        /// the exact bytes read so symlink retargets never bind one file's text to another's history (R42 F-01).
        var canonicalPath: String? = nil
    }
    static let previewLimit = 500 * 1024
    /// Default bounded prefix-scan budget for ordinary non-append-only growing files in Follow mode (Q7-09).
    static let defaultMaxPrefixScanBytes: UInt64 = 16 * 1024 * 1024

    static func wrapMermaidIfNeeded(_ content: String, for url: URL) -> String {
        url.pathExtension.lowercased() == "mmd" ? "```mermaid\n\(content)\n```" : content
    }

    static func isSymbolicLink(at url: URL) -> Bool {
        var st = stat()
        let rc = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return lstat(path, &st)
        }
        return rc == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }

    static func revision(at url: URL, rejectSymlink: Bool = false) throws -> PreviewFileRevision {
        var status = stat()
        let result = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return rejectSymlink ? lstat(path, &status) : stat(path, &status)
        }
        guard result == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        if rejectSymlink && (status.st_mode & S_IFMT) == S_IFLNK {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        return try PreviewFileRevision(status)
    }

    private static func canonicalPath(of fd: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard Darwin.fcntl(fd, F_GETPATH, &buffer) == 0 else { return nil }
        let raw = String(cString: buffer)
        return raw.isEmpty ? nil : URL(fileURLWithPath: raw).standardizedFileURL.path
    }

    private static func openRegularFile(_ url: URL, rejectSymlink: Bool = false) throws -> (file: FileHandle, revision: PreviewFileRevision, fileRevision: BoundedFileReader.FileRevisionSnapshot, canonicalPath: String?) {
        let flags = O_RDONLY | O_NONBLOCK | O_CLOEXEC | (rejectSymlink ? O_NOFOLLOW : 0)
        let fd: Int32 = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.open(path, flags)
        }
        guard fd >= 0 else {
            if rejectSymlink && errno == ELOOP {
                throw CocoaError(.fileReadUnsupportedScheme)
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var status = stat()
        guard Darwin.fstat(fd, &status) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        let fdPath = canonicalPath(of: fd)
        do {
            // Derive both revision representations from ONE opening fstat so head/tail reads
            // never compare against a second pre-read stat after an intervening resize (Q15-05).
            let revision = try PreviewFileRevision(status)
            let fileRevision = BoundedFileReader.FileRevisionSnapshot(status)
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            return (handle, revision, fileRevision, fdPath)
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    /// Reads the raw decoded head of a document up to `limit` bytes.
    /// Does not inject synthetic wrappers (such as Mermaid fences for `.mmd`); callers
    /// apply preview-only formatting via `WebRendererHost.prepareRenderContent`.
    static func read(
        _ url: URL,
        limit: Int = previewLimit,
        rejectSymlink: Bool = false,
        shouldCancel: (() -> Bool)? = nil,
        onRevisionOpened: ((PreviewFileRevision) -> Void)? = nil
    ) throws -> Snapshot {
        try readWithRevision(
            url,
            limit: limit,
            rejectSymlink: rejectSymlink,
            shouldCancel: shouldCancel,
            onRevisionOpened: onRevisionOpened
        ).snapshot
    }

    /// Optional testing hooks injecting chunked reads for head cap-exact short reads (Q22-04)
    /// and fixed-width UTF-16/UTF-32 partial prefix chunks (Q22-10).
    static var headChunkReaderForTesting: ((FileHandle, Int) throws -> Data?)?
    static var fixedWidthChunkReaderForTesting: ((FileHandle, Int) throws -> Data?)?

    private static func readUpToExact(
        _ file: FileHandle,
        count: Int,
        shouldCancel: (() -> Bool)?,
        chunkReader: ((FileHandle, Int) throws -> Data?)? = nil
    ) throws -> Data {
        guard count > 0 else { return Data() }
        var data = Data()
        data.reserveCapacity(min(count, 256 * 1024))
        while data.count < count {
            if shouldCancel?() == true { throw CocoaError(.userCancelled) }
            let remaining = count - data.count
            let chunk: Data?
            if let chunkReader {
                chunk = try chunkReader(file, remaining)
            } else {
                chunk = try file.read(upToCount: remaining)
            }
            guard let chunk, !chunk.isEmpty else { break }
            data.append(chunk)
        }
        return data
    }

    private static func sha256Digest(of file: FileHandle, rangeStart: UInt64, length: UInt64, shouldCancel: (() -> Bool)?) -> Data? {
        var ctx = CC_SHA256_CTX()
        CC_SHA256_Init(&ctx)
        do {
            try file.seek(toOffset: rangeStart)
        } catch {
            return nil
        }
        var remaining = length
        while remaining > 0 {
            if shouldCancel?() == true { return nil }
            let toRead = Int(min(UInt64(256 * 1024), remaining))
            guard let chunk = try? file.read(upToCount: toRead), !chunk.isEmpty else {
                return nil
            }
            chunk.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                CC_SHA256_Update(&ctx, base, CC_LONG(raw.count))
            }
            remaining -= UInt64(chunk.count)
        }
        var digest = Data(count: Int(CC_SHA256_DIGEST_LENGTH))
        digest.withUnsafeMutableBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            CC_SHA256_Final(base, &ctx)
        }
        return digest
    }

    /// R46 F-03: Carries observed size and underlying decoding failure when a file was replaced
    /// or modified concurrently mid-read (`changedDuringRead == true`) so callers retry boundedly
    /// and keep monitoring alive instead of treating the torn mid-write bytes as a permanent error.
    struct UnstableDecodeError: Error {
        let observedSize: UInt64
        let underlying: Error
    }

    /// Reads at most `limit` bytes on a single open descriptor and verifies pre/post `fstat`
    /// and path revision so concurrent in-place rewrites are detected (H10-12, Q22-04, Q22-05, Q22-06).
    static func readWithRevision(
        _ url: URL,
        limit: Int = previewLimit,
        rejectSymlink: Bool = false,
        shouldCancel: (() -> Bool)? = nil,
        onRevisionOpened: ((PreviewFileRevision) -> Void)? = nil
    ) throws -> (snapshot: Snapshot, fileRevision: BoundedFileReader.FileRevisionSnapshot, changedDuringRead: Bool) {
        if shouldCancel?() == true { throw CocoaError(.userCancelled) }
        let (file, revision, preFileRevision, fdCanonicalPath) = try openRegularFile(url, rejectSymlink: rejectSymlink)
        defer { try? file.close() }
        onRevisionOpened?(revision)
        if shouldCancel?() == true { throw CocoaError(.userCancelled) }
        let targetReadCount = limit + 1
        let data = try readUpToExact(
            file,
            count: targetReadCount,
            shouldCancel: shouldCancel,
            chunkReader: headChunkReaderForTesting
        )
        if shouldCancel?() == true { throw CocoaError(.userCancelled) }
        var postStat = stat()
        let postOK = Darwin.fstat(file.fileDescriptor, &postStat) == 0
        let postFileRevision = postOK ? BoundedFileReader.FileRevisionSnapshot(postStat) : preFileRevision
        let pathRevision = BoundedFileReader.revision(at: url, rejectSymlink: rejectSymlink)
        // Require up to `min(limit + 1, openingSize)` bytes so a short return stopping exactly at `limit`
        // on a larger file is NEVER accepted as stable or complete (Q22-04).
        let expectedReadBytes = min(UInt64(targetReadCount), preFileRevision.size)
        let shortRead = UInt64(data.count) < expectedReadBytes
        let changedDuringRead = !postOK
            || shortRead
            || postFileRevision != preFileRevision
            || pathRevision != preFileRevision
        let observedMaxSize = max(
            preFileRevision.size,
            max(postOK ? postFileRevision.size : 0, pathRevision?.size ?? 0)
        )
        let truncated = data.count > limit
            || observedMaxSize > UInt64(limit)
        let prefix = Data(data.prefix(limit))
        let decoded: DocumentTextDecoder.Decoded
        do {
            decoded = try DocumentTextDecoder.decode(prefix, truncated: truncated)
        } catch {
            if changedDuringRead {
                throw UnstableDecodeError(observedSize: observedMaxSize, underlying: error)
            }
            throw error
        }
        let snapshot = Snapshot(
            content: decoded.text,
            isTruncated: truncated,
            revision: revision,
            encoding: decoded.encoding,
            hasIncompleteTrailingSequence: !truncated && decoded.trimmedTrailingBytes > 0,
            sampledByteCount: UInt64(prefix.count),
            trimmedTrailingBytes: decoded.trimmedTrailingBytes,
            rawData: truncated ? nil : prefix,
            changedDuringRead: changedDuringRead,
            observedPostReadSize: observedMaxSize > preFileRevision.size ? observedMaxSize : nil,
            canonicalPath: fdCanonicalPath
        )
        return (snapshot, preFileRevision, changedDuringRead)
    }

    private static func readSample(_ file: FileHandle, at offset: UInt64, length: Int) -> Data {
        guard length > 0 else { return Data() }
        do {
            try file.seek(toOffset: offset)
            return try file.read(upToCount: length) ?? Data()
        } catch {
            return Data()
        }
    }

    /// Reads the end of a file, at most `window` bytes, starting at a line that is
    /// outside a top-level fenced code block and follows a blank line. Without such
    /// a line it starts at the first line outside a fence after the cut, then at the
    /// first line after the cut, then at the first character boundary after it.
    /// Reuses a previous checkpoint only when the file revision is identical or the OS
    /// enforces append-only semantics (`UF_APPEND`/`SF_APPEND`), preventing silent line
    /// or fence corruption from in-place middle-of-file edits.
    private static func evaluateTailReadStability(
        file: FileHandle,
        url: URL,
        openFileRevision: BoundedFileReader.FileRevisionSnapshot,
        expectedBytes: UInt64,
        actualBytes: Int,
        rejectSymlink: Bool = false,
        scanRewriteDetected: Bool = false
    ) -> (changedDuringRead: Bool, shrunkOrReplaced: Bool, observedMaxSize: UInt64) {
        let shortRead = UInt64(actualBytes) < expectedBytes
        var postStat = stat()
        let postOK = Darwin.fstat(file.fileDescriptor, &postStat) == 0
        guard postOK else {
            return (true, true, openFileRevision.size)
        }
        let postFileRevision = BoundedFileReader.FileRevisionSnapshot(postStat)
        let pathRevision = BoundedFileReader.revision(at: url, rejectSymlink: rejectSymlink)
        let observedMaxSize = max(openFileRevision.size, max(postFileRevision.size, pathRevision?.size ?? 0))
        let fdIdentityChanged = postFileRevision.identity != openFileRevision.identity
        let pathIdentityChanged = pathRevision == nil || pathRevision!.identity != openFileRevision.identity
        let shrunk = postFileRevision.size < openFileRevision.size || (pathRevision?.size ?? 0) < openFileRevision.size
        let shrunkOrReplaced = shortRead || fdIdentityChanged || pathIdentityChanged || shrunk || scanRewriteDetected
        if shrunkOrReplaced {
            return (true, true, observedMaxSize)
        }
        // Pure append beyond the fully read opening window on the same inode lets a busy growing log
        // make forward progress once prefix continuity has been verified (Q15-05, Q22-07).
        // Carry `observedMaxSize` separately so crossing the 32 MiB host limit takes effect immediately (Q17-06).
        let pureAppendOnly = (postFileRevision.size > openFileRevision.size || (pathRevision?.size ?? 0) > openFileRevision.size)
            && !shortRead
        if pureAppendOnly {
            return (false, false, observedMaxSize)
        }
        let inPlaceModified = postFileRevision != openFileRevision || pathRevision != openFileRevision
        return (inPlaceModified, false, observedMaxSize)
    }

    static func readTail(
        _ url: URL,
        window: Int,
        previous: Snapshot? = nil,
        preferredEncoding: String.Encoding? = nil,
        rejectSymlink: Bool = false,
        maxPrefixScanBytes: UInt64 = defaultMaxPrefixScanBytes,
        shouldCancel: (() -> Bool)? = nil,
        onRevisionOpened: ((PreviewFileRevision) -> Void)? = nil,
        beforeFinalTailSeekForTesting: (() -> Void)? = nil,
        beforePostReadStabilityCheckForTesting: (() -> Void)? = nil
    ) throws -> Snapshot {
        if shouldCancel?() == true { throw CocoaError(.userCancelled) }
        let (file, initialRevision, initialOpenFileRevision, fdCanonicalPath) = try openRegularFile(url, rejectSymlink: rejectSymlink)
        defer { try? file.close() }
        var revision = initialRevision
        var openFileRevision = initialOpenFileRevision
        onRevisionOpened?(revision)
        var size = revision.size
        let cut = size > UInt64(window) ? size - UInt64(window) : 0
        var headerSample = Data()
        var detectedEncoding: String.Encoding? = nil
        if cut > 0 {
            headerSample = readSample(file, at: 0, length: Int(min(64 * 1024, size)))
            if let fixedUTF = DocumentTextDecoder.detectFixedWidthUTF(headerSample) {
                return try readFixedWidthUTFTail(
                    file: file,
                    url: url,
                    revision: revision,
                    openFileRevision: openFileRevision,
                    canonicalPath: fdCanonicalPath,
                    cut: cut,
                    info: fixedUTF,
                    rejectSymlink: rejectSymlink,
                    maxPrefixScanBytes: maxPrefixScanBytes,
                    shouldCancel: shouldCancel,
                    beforeFinalTailSeekForTesting: beforeFinalTailSeekForTesting,
                    beforePostReadStabilityCheckForTesting: beforePostReadStabilityCheckForTesting
                )
            }
            detectedEncoding = DocumentTextDecoder.detectEncoding(fromSample: headerSample, truncated: size > UInt64(headerSample.count))
            try file.seek(toOffset: 0)
        }
        var finder = WindowStartFinder(cut: cut, size: size)
        var scanner = MarkdownLineScanner()
        var scanned: UInt64 = 0
        var bytesReadForScan: UInt64 = 0
        var lastBeforeCutScanner = scanner
        var lastBeforeCutWasBlank = false
        var prefixScanBounded = false

        // Sound checkpoint reuse: only when the revision is completely unchanged,
        // or BOTH the previous checkpoint AND current revision were OS-enforced append-only
        // (preventing a middle-of-file edit followed by chflags uappend from reusing stale state),
        // AND the distance from the checkpoint to `cut` stays within `maxPrefixScanBytes` so a
        // growing newline-less final line falls back to bounded lookback instead of rescanning (Q35-06).
        var reusedCheckpoint = false
        if cut > 0, let cp = previous?.tailCheckpoint,
           cp.device == revision.device, cp.inode == revision.inode,
           cp.scanner.offset > 0, cp.scanner.offset <= cut,
           (cut - cp.scanner.offset) <= maxPrefixScanBytes {
            let canReuseUnchanged = (cp.revision == revision)
            let canReuseAppendOnly = cp.revision.isAppendOnly && revision.isAppendOnly && size > cp.revision.size
            if canReuseUnchanged || canReuseAppendOnly {
                reusedCheckpoint = true
                scanner = cp.scanner
                lastBeforeCutScanner = cp.scanner
                lastBeforeCutWasBlank = cp.lastLineWasBlank
                scanned = cp.scanner.offset
                if detectedEncoding == nil { detectedEncoding = cp.encoding }
                finder = WindowStartFinder(cut: cut, size: size)
                _ = finder.lineEnded(next: cp.scanner.offset, wasBlank: cp.lastLineWasBlank, lines: cp.scanner.line, inFence: cp.scanner.inFence)
                try file.seek(toOffset: scanned)
            }
        }
        if cut > 0 && !reusedCheckpoint {
            if cut > maxPrefixScanBytes {
                // Bounded tail lookback for oversized ordinary growing files so Follow never
                // re-scans 100+ MiB from byte 0 on every append (Q7-09).
                prefixScanBounded = true
                let rawStart = cut - maxPrefixScanBytes
                try file.seek(toOffset: rawStart)
                var alignedStart = rawStart
                if rawStart > 0 {
                    // Probe 4 KiB first (expanding up to 64 KiB only if a single line is longer)
                    // to align to a line boundary without scanning excess bytes (Q7-09).
                    var probeOffset = rawStart
                    let maxEnd = min(size, rawStart + UInt64(64 * 1024))
                    var step = 4 * 1024
                    while probeOffset < maxEnd {
                        let toRead = Int(min(UInt64(step), maxEnd - probeOffset))
                        guard let probe = try file.read(upToCount: toRead), !probe.isEmpty else { break }
                        bytesReadForScan += UInt64(probe.count)
                        if let nlIdx = probe.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                            var skip = probe.distance(from: probe.startIndex, to: nlIdx) + 1
                            if probe[nlIdx] == 0x0D, nlIdx + 1 < probe.endIndex, probe[nlIdx + 1] == 0x0A {
                                skip += 1
                            }
                            alignedStart = probeOffset + UInt64(skip)
                            break
                        }
                        probeOffset += UInt64(probe.count)
                        step = 16 * 1024
                    }
                    try file.seek(toOffset: alignedStart)
                }
                scanned = alignedStart
                scanner.seek(toByteOffset: alignedStart)
                lastBeforeCutScanner = scanner
            } else {
                try file.seek(toOffset: 0)
            }
        }

        // Retain scanned bytes across `[verifyWindowStart..<size]` and maintain a streaming SHA-256
        // digest over the scanned prefix `[scanDigestStart..<cut]` so any in-place rewrite anywhere
        // in the scanned prefix during concurrent growth is detected (Q21-02, Q22-07).
        let verifyPrefixContext: UInt64 = 64
        let verifyWindowStart: UInt64 = cut >= verifyPrefixContext ? (cut - verifyPrefixContext) : 0
        var scannedVerifyBuffer = Data()
        var scannedVerifyBaseOffset: UInt64? = nil
        let scanDigestStart: UInt64 = scanned
        var scanPrefixHasher = CC_SHA256_CTX()
        CC_SHA256_Init(&scanPrefixHasher)
        var scanPrefixHashedEnd: UInt64 = scanDigestStart
        let scanPrefixComplete = (cut > scanDigestStart)

        while cut > 0, finder.safe == nil, scanned < size {
            if shouldCancel?() == true { throw CocoaError(.userCancelled) }
            // Drain each chunk at once; otherwise a 1 GiB scan holds every chunk until the read returns.
            let more = try autoreleasepool { () throws -> Bool in
                let chunkStart = scanned
                guard let chunk = try file.read(upToCount: Int(min(4 * 1024 * 1024, size - scanned))), !chunk.isEmpty else { return false }
                let chunkEnd = chunkStart + UInt64(chunk.count)
                if scanPrefixComplete && chunkStart == scanPrefixHashedEnd && chunkStart < cut {
                    let hashEnd = min(chunkEnd, cut)
                    let hashCount = Int(hashEnd - chunkStart)
                    if hashCount > 0 {
                        chunk.withUnsafeBytes { raw in
                            guard let base = raw.baseAddress else { return }
                            CC_SHA256_Update(&scanPrefixHasher, base, CC_LONG(hashCount))
                        }
                        scanPrefixHashedEnd = hashEnd
                    }
                }
                if chunkEnd > verifyWindowStart {
                    let sliceStart = chunkStart < verifyWindowStart ? Int(verifyWindowStart - chunkStart) : 0
                    if scannedVerifyBaseOffset == nil {
                        scannedVerifyBaseOffset = chunkStart + UInt64(sliceStart)
                    }
                    let expectedNextOffset = (scannedVerifyBaseOffset ?? 0) + UInt64(scannedVerifyBuffer.count)
                    if chunkStart + UInt64(sliceStart) == expectedNextOffset {
                        scannedVerifyBuffer.append(chunk[chunk.startIndex + sliceStart ..< chunk.endIndex])
                    }
                }
                if detectedEncoding == nil, let highIdx = chunk.firstIndex(where: { $0 >= 0x80 }) {
                    let sampleStart = max(chunk.startIndex, highIdx - 256)
                    let sampleEnd = min(chunk.endIndex, sampleStart + 64 * 1024)
                    let slice = Data(chunk[sampleStart..<sampleEnd])
                    let isTrunc = (scanned + UInt64(sampleEnd - chunk.startIndex)) < size
                    detectedEncoding = DocumentTextDecoder.detectEncoding(fromSample: slice, truncated: isTrunc)
                }
                scanned += UInt64(chunk.count)
                bytesReadForScan += UInt64(chunk.count)
                var chunkCancelled = false
                _ = chunk.withUnsafeBytes { bytes in
                    scanner.feedWithSnapshot(bytes, shouldCancel: {
                        if shouldCancel?() == true {
                            chunkCancelled = true
                            return true
                        }
                        return false
                    }) { state, wasBlank in
                        if state.offset <= cut {
                            // Capture exact scanner state at the latest line end <= cut.
                            lastBeforeCutScanner = state
                            lastBeforeCutWasBlank = wasBlank
                        }
                        return finder.lineEnded(next: state.offset, wasBlank: wasBlank, lines: state.line, inFence: state.inFence)
                    }
                }
                if chunkCancelled { throw CocoaError(.userCancelled) }
                return true
            }
            if !more { break }
        }
        var finderBeforeEOF = finder
        if finder.safe == nil {
            _ = scanner.finishWithSnapshot { state, wasBlank in
                if state.offset <= cut {
                    lastBeforeCutScanner = state
                    lastBeforeCutWasBlank = wasBlank
                }
                return finder.lineEnded(next: state.offset, wasBlank: wasBlank, lines: state.line, inFence: state.inFence)
            }
            finderBeforeEOF = finder
            finder.finalizeEOF(hasTrailingVisibleBytes: scanner.hasNonWhitespaceOnCurrentLine)
        }
        func resolveChosenWindow(_ candidate: (byte: UInt64, line: Int)?) throws -> (chosen: (byte: UInt64, line: Int), cutMidLine: Bool) {
            let utf8BOM: UInt64 = ((detectedEncoding == nil || detectedEncoding == .utf8) && headerSample.starts(with: [0xEF, 0xBB, 0xBF])) ? 3 : 0
            if utf8BOM > 0 && cut > 0 && cut <= utf8BOM {
                return ((utf8BOM, 0), false)
            }
            var resolved: (byte: UInt64, line: Int) = cut == 0 ? (0, 0) : candidate ?? (cut, -1)
            let isMidLine = resolved.line < 0
            if isMidLine {
                if detectedEncoding == nil || detectedEncoding == .utf8 {
                    // One line spans the cut: begin at the next UTF-8 character boundary.
                    try file.seek(toOffset: cut)
                    let probe = try file.read(upToCount: 4) ?? Data()
                    let skip = probe.prefix { $0 >= 0x80 && $0 <= 0xBF }.count
                    resolved = (cut + UInt64(skip), finder.linesBeforeCut)
                } else {
                    // Legacy encoding: do not strip valid 0x80...0xBF legacy bytes as UTF-8 continuations.
                    resolved = (cut, finder.linesBeforeCut)
                }
            }
            if resolved.byte > 0 && resolved.byte < 3 && headerSample.starts(with: [0xEF, 0xBB, 0xBF]) {
                resolved.byte = 3
            }
            return (resolved, isMidLine)
        }
        let initialWindow = try resolveChosenWindow(finder.start)
        var chosen = initialWindow.chosen
        var cutMidLine = initialWindow.cutMidLine
        var checkpoint: TailScanCheckpoint? = nil
        if cut > 0 && !prefixScanBounded && lastBeforeCutScanner.offset > 0 {
            checkpoint = TailScanCheckpoint(
                device: revision.device,
                inode: revision.inode,
                scanner: lastBeforeCutScanner,
                lastLineWasBlank: lastBeforeCutWasBlank,
                revision: revision,
                encoding: detectedEncoding
            )
        }
        var scanPrefixDigest: Data? = nil
        if scanPrefixComplete && scanPrefixHashedEnd == cut && cut > scanDigestStart {
            var digest = Data(count: Int(CC_SHA256_DIGEST_LENGTH))
            digest.withUnsafeMutableBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                CC_SHA256_Final(base, &scanPrefixHasher)
            }
            scanPrefixDigest = digest
        }

        let isAllASCIIWhitespace: (String) -> Bool = { text in
            text.utf8.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D || $0 == 0x0A }
        }

        for decodeAttempt in 0..<2 {
            var prefixVerifyBytes = Data()
            var tailOverlapVerifyBytes = Data()
            if cut > 0, let baseOffset = scannedVerifyBaseOffset, !scannedVerifyBuffer.isEmpty {
                let verifyEnd = baseOffset + UInt64(scannedVerifyBuffer.count)
                let desiredPrefixStart = chosen.byte >= verifyPrefixContext ? (chosen.byte - verifyPrefixContext) : 0
                let prefixStart = max(baseOffset, desiredPrefixStart)
                let prefixEnd = min(chosen.byte, verifyEnd)
                if prefixEnd > prefixStart {
                    let lo = Int(prefixStart - baseOffset)
                    let hi = Int(prefixEnd - baseOffset)
                    prefixVerifyBytes = Data(scannedVerifyBuffer[lo..<hi])
                }
                if chosen.byte >= baseOffset && chosen.byte < verifyEnd {
                    let lo = Int(chosen.byte - baseOffset)
                    let hi = min(scannedVerifyBuffer.count, lo + Int(size >= chosen.byte ? (size - chosen.byte) : 0))
                    if hi > lo {
                        tailOverlapVerifyBytes = Data(scannedVerifyBuffer[lo..<hi])
                    }
                }
            }
            if decodeAttempt == 0 {
                beforeFinalTailSeekForTesting?()
            }
            if shouldCancel?() == true { throw CocoaError(.userCancelled) }
            var expectedTailBytes = size >= chosen.byte ? (size - chosen.byte) : 0
            let prefixLen = prefixVerifyBytes.count
            let readStart = chosen.byte - UInt64(prefixLen)
            try file.seek(toOffset: readStart)
            let combinedData = try readUpToExact(file, count: prefixLen + Int(expectedTailBytes), shouldCancel: shouldCancel)
            var scanRewriteDetected = false
            var data: Data
            if prefixLen > 0 {
                if combinedData.count < prefixLen {
                    scanRewriteDetected = true
                    data = Data()
                } else {
                    if combinedData.prefix(prefixLen) != prefixVerifyBytes {
                        scanRewriteDetected = true
                    }
                    data = Data(combinedData.dropFirst(prefixLen))
                }
            } else {
                data = combinedData
            }
            if !tailOverlapVerifyBytes.isEmpty {
                if data.count < tailOverlapVerifyBytes.count || data.prefix(tailOverlapVerifyBytes.count) != tailOverlapVerifyBytes {
                    scanRewriteDetected = true
                }
            }
            // Q33-04: When `cut == 0` on an ordinary (non-append-only) file, there is no scanned
            // prefix or overlap to confirm bytes `0..<size` were not rewritten in place during
            // concurrent growth. Re-read against the new size within a bounded retry budget while
            // it still fits in `window`; route unverifiable growth or window overflow through the
            // overwrite path so a torn prefix is never returned as a complete small file.
            if !scanRewriteDetected && cut == 0 && !revision.isAppendOnly {
                var remainingSmallGrowthRetries = 2
                while !scanRewriteDetected {
                    var postGrowStat = stat()
                    guard Darwin.fstat(file.fileDescriptor, &postGrowStat) == 0 else {
                        scanRewriteDetected = true
                        break
                    }
                    let postGrowRev = BoundedFileReader.FileRevisionSnapshot(postGrowStat)
                    let pathGrowRev = BoundedFileReader.revision(at: url, rejectSymlink: rejectSymlink)
                    let identityChanged = postGrowRev.identity != openFileRevision.identity
                        || pathGrowRev == nil
                        || pathGrowRev!.identity != openFileRevision.identity
                    if identityChanged {
                        scanRewriteDetected = true
                        break
                    }
                    let grew = postGrowRev.size > openFileRevision.size
                        || (pathGrowRev?.size ?? 0) > openFileRevision.size
                    guard grew else { break }
                    let targetSize = max(postGrowRev.size, pathGrowRev?.size ?? 0)
                    guard remainingSmallGrowthRetries > 0, targetSize <= UInt64(window) else {
                        scanRewriteDetected = true
                        break
                    }
                    remainingSmallGrowthRetries -= 1
                    if shouldCancel?() == true { throw CocoaError(.userCancelled) }
                    openFileRevision = postGrowRev
                    revision = try PreviewFileRevision(postGrowStat)
                    size = postGrowRev.size
                    expectedTailBytes = size
                    try file.seek(toOffset: 0)
                    data = try readUpToExact(file, count: Int(expectedTailBytes), shouldCancel: shouldCancel)
                    if UInt64(data.count) < expectedTailBytes {
                        scanRewriteDetected = true
                        break
                    }
                }
            }
            // If the file grew during the scan-to-tail window on a non-append-only inode, verify
            // the ENTIRE scanned prefix `[scanDigestStart..<cut]` (plus header if cut > 0) so an in-place
            // newline or fence rewrite anywhere between byte 0 and `chosen.byte` cannot publish stale
            // line offsets or fence state (Q21-02, Q22-07).
            if !scanRewriteDetected && cut > 0 && !revision.isAppendOnly {
                var postGrowStat = stat()
                let postGrowOK = Darwin.fstat(file.fileDescriptor, &postGrowStat) == 0
                let pathGrowRev = BoundedFileReader.revision(at: url, rejectSymlink: rejectSymlink)
                let grewDuringRead = (postGrowOK && UInt64(max(0, postGrowStat.st_size)) > openFileRevision.size)
                    || ((pathGrowRev?.size ?? 0) > openFileRevision.size)
                if grewDuringRead {
                    if let expectedDigest = scanPrefixDigest {
                        let currentDigest = sha256Digest(
                            of: file,
                            rangeStart: scanDigestStart,
                            length: cut - scanDigestStart,
                            shouldCancel: shouldCancel
                        )
                        if currentDigest != expectedDigest {
                            scanRewriteDetected = true
                        }
                    } else if cut > scanDigestStart {
                        // Could not verify scanned prefix continuity during concurrent growth.
                        scanRewriteDetected = true
                    }
                    if !scanRewriteDetected && scanDigestStart == 0 && !headerSample.isEmpty {
                        let headerCheckLen = min(headerSample.count, 4096)
                        let currentHeader = readSample(file, at: 0, length: headerCheckLen)
                        if currentHeader != headerSample.prefix(headerCheckLen) {
                            scanRewriteDetected = true
                        }
                    }
                    // Also verify `[cut ..< chosen.byte]` when `chosen.byte > cut` and outside `prefixVerifyBytes`.
                    if !scanRewriteDetected && chosen.byte > cut,
                       let baseOffset = scannedVerifyBaseOffset,
                       cut >= baseOffset {
                        let extraEnd = min(chosen.byte, baseOffset + UInt64(scannedVerifyBuffer.count))
                        if extraEnd > cut {
                            let lo = Int(cut - baseOffset)
                            let hi = Int(extraEnd - baseOffset)
                            let expectedSpan = Data(scannedVerifyBuffer[lo..<hi])
                            let currentSpan = readSample(file, at: cut, length: expectedSpan.count)
                            if currentSpan != expectedSpan {
                                scanRewriteDetected = true
                            }
                        }
                    }
                }
            }
            beforePostReadStabilityCheckForTesting?()
            var tailStability = evaluateTailReadStability(
                file: file,
                url: url,
                openFileRevision: openFileRevision,
                expectedBytes: expectedTailBytes,
                actualBytes: data.count,
                rejectSymlink: rejectSymlink,
                scanRewriteDetected: scanRewriteDetected
            )
            // R40 F-10: Require prefix verification covering the FINAL stability observation on
            // ordinary (non-append-only) files whenever growth was observed at `evaluateTailReadStability`,
            // so late growth after a same-size in-place prefix rewrite can never masquerade as a pure append.
            if !tailStability.shrunkOrReplaced && !scanRewriteDetected && !revision.isAppendOnly
                && tailStability.observedMaxSize > openFileRevision.size {
                if cut > 0 {
                    if let expectedDigest = scanPrefixDigest {
                        let currentDigest = sha256Digest(
                            of: file,
                            rangeStart: scanDigestStart,
                            length: cut - scanDigestStart,
                            shouldCancel: shouldCancel
                        )
                        if currentDigest != expectedDigest {
                            scanRewriteDetected = true
                        }
                    } else if cut > scanDigestStart {
                        scanRewriteDetected = true
                    }
                    if !scanRewriteDetected && scanDigestStart == 0 && !headerSample.isEmpty {
                        let headerCheckLen = min(headerSample.count, 4096)
                        let currentHeader = readSample(file, at: 0, length: headerCheckLen)
                        if currentHeader != headerSample.prefix(headerCheckLen) {
                            scanRewriteDetected = true
                        }
                    }
                    if !scanRewriteDetected && chosen.byte > cut,
                       let baseOffset = scannedVerifyBaseOffset,
                       cut >= baseOffset {
                        let extraEnd = min(chosen.byte, baseOffset + UInt64(scannedVerifyBuffer.count))
                        if extraEnd > cut {
                            let lo = Int(cut - baseOffset)
                            let hi = Int(extraEnd - baseOffset)
                            let expectedSpan = Data(scannedVerifyBuffer[lo..<hi])
                            let currentSpan = readSample(file, at: cut, length: expectedSpan.count)
                            if currentSpan != expectedSpan {
                                scanRewriteDetected = true
                            }
                        }
                    }
                } else if !data.isEmpty {
                    let currentHead = readSample(file, at: 0, length: data.count)
                    if currentHead != data {
                        scanRewriteDetected = true
                    }
                }
                if scanRewriteDetected {
                    tailStability = (true, true, tailStability.observedMaxSize)
                }
            }
            if scanRewriteDetected {
                prefixScanBounded = true
            }

            // Sample the visible tail window before considering any inherited legacy encoding, and
            // ONLY carry a prior legacy encoding across demonstrably verified continuity (unchanged
            // revision or OS-enforced append-only growth) so an in-place rewrite with an ASCII prefix
            // and UTF-8 suffix never inherits an obsolete legacy codec (Q10-01, Q22-08).
            let verifiedContinuityForEncoding: Bool = {
                guard cut > 0, let prev = previous else { return false }
                if prev.revision == revision { return true }
                return prev.revision.device == revision.device
                    && prev.revision.inode == revision.inode
                    && prev.revision.isAppendOnly
                    && revision.isAppendOnly
                    && size > prev.revision.size
            }()
            let tailDetectedEncoding: String.Encoding? = {
                guard cut > 0, detectedEncoding == nil, !data.isEmpty else { return nil }
                guard data.contains(where: { $0 >= 0x80 }) else { return nil }
                if (try? DocumentTextDecoder.decodeUTF8SliceWithTrailingCount(data, truncatedStart: cutMidLine, truncatedEnd: true)) != nil {
                    return .utf8
                }
                return DocumentTextDecoder.detectEncoding(fromSample: data, truncated: true)
            }()
            let inheritedEncoding: String.Encoding? = {
                guard verifiedContinuityForEncoding,
                      let prev = previous,
                      !prev.hasIncompleteTrailingSequence,
                      prev.encoding != .utf8 else { return nil }
                return prev.encoding
            }()
            let resolvedKnownEncoding = preferredEncoding ?? detectedEncoding ?? tailDetectedEncoding ?? inheritedEncoding

            let decodedText: String
            let finalEncoding: String.Encoding
            var hasIncompleteTrailingSequence = false
            var trimmedTrailingBytes = 0
            if let known = resolvedKnownEncoding, known != .utf8 {
                let legacyRes = try DocumentTextDecoder.decodeWithTrailingCount(
                    data,
                    using: known,
                    truncatedStart: cutMidLine,
                    truncatedEnd: cut > 0 && !DocumentTextDecoder.isSingleByteLegacyEncoding(known)
                )
                decodedText = legacyRes.text
                finalEncoding = known
                trimmedTrailingBytes = legacyRes.trimmedTrailingBytes
                hasIncompleteTrailingSequence = trimmedTrailingBytes > 0
            } else if cut == 0 {
                if preferredEncoding == .utf8 {
                    if let strictUTF8 = try? DocumentTextDecoder.decode(data, using: .utf8, truncatedStart: false, truncatedEnd: false) {
                        decodedText = strictUTF8
                        finalEncoding = .utf8
                    } else {
                        let partial = try DocumentTextDecoder.decodeUTF8SliceWithTrailingCount(data, truncatedStart: false, truncatedEnd: true)
                        decodedText = partial.text
                        finalEncoding = .utf8
                        trimmedTrailingBytes = partial.trimmedTrailingBytes
                        hasIncompleteTrailingSequence = true
                    }
                } else if let complete = try? DocumentTextDecoder.decode(data, truncated: false) {
                    // Whole file fits inside the window and decodes cleanly without dropping trailing bytes.
                    decodedText = complete.text
                    finalEncoding = complete.encoding
                } else {
                    // Without encoding metadata, a trailing high byte such as `43 61 66 E9` is inherently
                    // ambiguous between a complete Windows-1252 character ("Café") and the leading byte of
                    // a partial UTF-8 scalar being appended. Keep that ambiguity explicit via
                    // `hasIncompleteTrailingSequence` rather than presenting a silently shortened complete
                    // snapshot; callers with a known encoding pass `preferredEncoding` or `previous` (Q9-20, Q22-09).
                    let partial = try DocumentTextDecoder.decode(data, truncated: true)
                    decodedText = partial.text
                    finalEncoding = partial.encoding
                    trimmedTrailingBytes = partial.trimmedTrailingBytes
                    hasIncompleteTrailingSequence = true
                }
            } else if resolvedKnownEncoding == .utf8 && chosen.byte > 0 {
                // Confirmed nonzero UTF-8 tail slice: never strip an interior U+FEFF as a file BOM (Q7-11),
                // and derive `hasIncompleteTrailingSequence` strictly from trailing bytes trimmed after start alignment (Q20-12, Q22-09).
                let utf8Result = try DocumentTextDecoder.decodeUTF8SliceWithTrailingCount(
                    data,
                    truncatedStart: cutMidLine,
                    truncatedEnd: true
                )
                decodedText = utf8Result.text
                finalEncoding = .utf8
                trimmedTrailingBytes = utf8Result.trimmedTrailingBytes
                hasIncompleteTrailingSequence = trimmedTrailingBytes > 0
            } else if chosen.byte > 0 {
                // Pure-ASCII prefix with nonzero tail: try strict UTF-8 without BOM stripping first so
                // an interior U+FEFF is preserved (Q7-11), falling back to legacy detection if non-UTF-8.
                if let utf8Result = try? DocumentTextDecoder.decodeUTF8SliceWithTrailingCount(
                    data,
                    truncatedStart: cutMidLine,
                    truncatedEnd: true
                ) {
                    decodedText = utf8Result.text
                    finalEncoding = .utf8
                    trimmedTrailingBytes = utf8Result.trimmedTrailingBytes
                    hasIncompleteTrailingSequence = trimmedTrailingBytes > 0
                } else {
                    let decoded = try DocumentTextDecoder.decode(data, truncated: true)
                    decodedText = decoded.text
                    finalEncoding = decoded.encoding
                    trimmedTrailingBytes = decoded.trimmedTrailingBytes
                    hasIncompleteTrailingSequence = trimmedTrailingBytes > 0
                }
            } else {
                let decoded = try DocumentTextDecoder.decode(data, truncated: true)
                decodedText = decoded.text
                finalEncoding = decoded.encoding
                trimmedTrailingBytes = decoded.trimmedTrailingBytes
                hasIncompleteTrailingSequence = true
            }

            // Q27-04: If EOF promotion selected a blank-line boundary whose only trailing
            // non-whitespace bytes were an incomplete multi-byte character that got trimmed
            // away during decoding, fall back to the preceding valid complete-line boundary
            // so visible Follow content is never replaced by an empty preview!
            if decodeAttempt == 0 && cut > 0 && trimmedTrailingBytes > 0 && isAllASCIIWhitespace(decodedText) {
                let fallbackWindow = try resolveChosenWindow(finderBeforeEOF.start)
                if fallbackWindow.chosen.byte < chosen.byte {
                    chosen = fallbackWindow.chosen
                    cutMidLine = fallbackWindow.cutMidLine
                    continue
                }
            }

            let utf8BOMBytes: UInt64 = (finalEncoding == .utf8 && headerSample.starts(with: [0xEF, 0xBB, 0xBF])) ? 3 : 0
            return Snapshot(
                content: decodedText,
                isTruncated: false,
                revision: revision,
                startByte: chosen.byte,
                startLine: prefixScanBounded ? 0 : chosen.line,
                leadingBOMBytes: utf8BOMBytes,
                tailCheckpoint: tailStability.changedDuringRead ? nil : checkpoint,
                bytesScanned: bytesReadForScan,
                prefixScanBounded: prefixScanBounded,
                encoding: finalEncoding,
                hasIncompleteTrailingSequence: hasIncompleteTrailingSequence,
                trimmedTrailingBytes: trimmedTrailingBytes,
                changedDuringRead: tailStability.changedDuringRead,
                tailTruncatedOrReplaced: tailStability.shrunkOrReplaced,
                observedPostReadSize: tailStability.observedMaxSize > revision.size ? tailStability.observedMaxSize : nil,
                canonicalPath: fdCanonicalPath
            )
        }
        preconditionFailure("Tail decode loop must return within 2 attempts")
    }

    private static func readFixedWidthUTFTail(
        file: FileHandle,
        url: URL,
        revision: PreviewFileRevision,
        openFileRevision: BoundedFileReader.FileRevisionSnapshot,
        canonicalPath: String?,
        cut: UInt64,
        info: DocumentTextDecoder.FixedWidthUTFInfo,
        rejectSymlink: Bool = false,
        maxPrefixScanBytes: UInt64 = defaultMaxPrefixScanBytes,
        shouldCancel: (() -> Bool)?,
        beforeFinalTailSeekForTesting: (() -> Void)? = nil,
        beforePostReadStabilityCheckForTesting: (() -> Void)? = nil
    ) throws -> Snapshot {
        let size = revision.size
        let bom = UInt64(info.bomLength)
        let unit = info.unitBytes
        let unit64 = UInt64(unit)
        let bigEndian = info.encoding == .utf16BigEndian || info.encoding == .utf32BigEndian

        var alignedCut = max(bom, cut)
        let rem = (alignedCut - bom) % unit64
        if rem != 0 {
            alignedCut += unit64 - rem
        }
        if alignedCut > size { alignedCut = size }

        // Stream fixed-width units through the same fence & blank-line window finder as UTF-8,
        // bounding lookback to `maxPrefixScanBytes` for oversized files (S2-16, Q7-09).
        var finder = WindowStartFinder(cut: alignedCut, size: size)
        var scanner = MarkdownLineScanner()
        var pos = bom
        var prefixScanBounded = false
        if alignedCut > bom && (alignedCut - bom) > maxPrefixScanBytes {
            prefixScanBounded = true
            var lookbackStart = alignedCut - maxPrefixScanBytes
            let startRem = (lookbackStart - bom) % unit64
            if startRem != 0 { lookbackStart += unit64 - startRem }
            pos = min(lookbackStart, alignedCut)
            scanner.seek(toByteOffset: pos)
        }
        let scanDigestStart = pos
        var scanPrefixHasher = CC_SHA256_CTX()
        CC_SHA256_Init(&scanPrefixHasher)
        var scanPrefixHashedEnd = scanDigestStart
        let scanPrefixExpected = alignedCut > scanDigestStart

        var bytesScanned: UInt64 = 0
        let alignedSize = bom + ((size >= bom ? (size - bom) : 0) / unit64) * unit64
        try file.seek(toOffset: pos)

        let verifyPrefixContext: UInt64 = 64
        let verifyWindowStart: UInt64 = alignedCut >= verifyPrefixContext ? (alignedCut - verifyPrefixContext) : bom
        var scannedVerifyBuffer = Data()
        var scannedVerifyBaseOffset: UInt64? = nil
        let chunkBytes = 1024 * 1024 // multiple of 4
        var carry = Data()
        var prematureScanEOF = false
        let chunkReader = fixedWidthChunkReaderForTesting

        while finder.safe == nil && (pos + UInt64(carry.count)) < alignedSize {
            if shouldCancel?() == true { throw CocoaError(.userCancelled) }
            let unreadRemaining = alignedSize - (pos + UInt64(carry.count))
            let toRead = Int(min(UInt64(chunkBytes), unreadRemaining))
            let rawChunk: Data?
            if let chunkReader {
                rawChunk = try chunkReader(file, toRead)
            } else {
                rawChunk = try file.read(upToCount: toRead)
            }
            guard let rawChunk, !rawChunk.isEmpty else {
                // Short EOF before reaching alignedCut/alignedSize (Q22-10).
                if pos < alignedCut || finder.start == nil {
                    prematureScanEOF = true
                }
                break
            }
            let combined: Data
            if carry.isEmpty {
                combined = rawChunk
            } else {
                var merged = carry
                merged.append(rawChunk)
                combined = merged
                carry.removeAll(keepingCapacity: true)
            }
            let usable = (combined.count / unit) * unit
            if usable < combined.count {
                carry = Data(combined.suffix(combined.count - usable))
            }
            if usable == 0 {
                continue
            }
            let chunkEnd = pos + UInt64(usable)
            if scanPrefixExpected && pos == scanPrefixHashedEnd && pos < alignedCut {
                let hashEnd = min(chunkEnd, alignedCut)
                let hashCount = Int(hashEnd - pos)
                if hashCount > 0 {
                    combined.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        CC_SHA256_Update(&scanPrefixHasher, base, CC_LONG(hashCount))
                    }
                    scanPrefixHashedEnd = hashEnd
                }
            }
            if chunkEnd > verifyWindowStart {
                let sliceStart = pos < verifyWindowStart ? Int(verifyWindowStart - pos) : 0
                if scannedVerifyBaseOffset == nil {
                    scannedVerifyBaseOffset = pos + UInt64(sliceStart)
                }
                let expectedNextOffset = (scannedVerifyBaseOffset ?? 0) + UInt64(scannedVerifyBuffer.count)
                if pos + UInt64(sliceStart) == expectedNextOffset && usable > sliceStart {
                    scannedVerifyBuffer.append(combined[combined.startIndex + sliceStart ..< combined.startIndex + usable])
                }
            }
            var stopped = false
            combined.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                let bytes = raw.bindMemory(to: UInt8.self)
                var i = 0
                while i + unit <= usable {
                    let scalar: UInt32
                    if unit == 2 {
                        let b0 = UInt16(bytes[i])
                        let b1 = UInt16(bytes[i + 1])
                        let u: UInt16 = bigEndian ? ((b0 << 8) | b1) : ((b1 << 8) | b0)
                        scalar = UInt32(u)
                    } else {
                        let b0 = UInt32(bytes[i])
                        let b1 = UInt32(bytes[i + 1])
                        let b2 = UInt32(bytes[i + 2])
                        let b3 = UInt32(bytes[i + 3])
                        if bigEndian {
                            scalar = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
                        } else {
                            scalar = (b3 << 24) | (b2 << 16) | (b1 << 8) | b0
                        }
                    }
                    let nextOffset = pos + UInt64(i + unit)
                    let found = scanner.feedFixedWidthScalar(
                        scalar,
                        nextByteOffset: nextOffset,
                        isUTF16: unit == 2,
                        lineEnded: { next, wasBlank, lines, inFence in
                            finder.lineEnded(next: next, wasBlank: wasBlank, lines: lines, inFence: inFence)
                        }
                    )
                    if found {
                        stopped = true
                        break
                    }
                    i += unit
                }
            }
            pos += UInt64(usable)
            bytesScanned += UInt64(usable)
            if stopped { break }
        }
        if !carry.isEmpty && pos < alignedCut {
            prematureScanEOF = true
        }
        if finder.safe == nil {
            _ = scanner.finishFixedWidth { next, wasBlank, lines, inFence in
                finder.lineEnded(next: next, wasBlank: wasBlank, lines: lines, inFence: inFence)
            }
            finder.finalizeEOF(hasTrailingVisibleBytes: scanner.hasNonWhitespaceOnCurrentLine)
        }

        // Handle start-of-file / exact-BOM boundary or mid-line cut fallback with UTF-16 surrogate alignment.
        var chosen: (byte: UInt64, line: Int)
        if alignedCut <= bom {
            chosen = (bom, 0)
        } else if let found = finder.start {
            chosen = found
        } else {
            // Single line spans the cut: check if alignedCut lands on a UTF-16 trailing surrogate and skip it.
            var startByte = alignedCut
            if unit == 2 && startByte + 2 <= size {
                let probe = readSample(file, at: startByte, length: 2)
                if probe.count == 2 {
                    let firstUnit = DocumentTextDecoder.utf16Unit(in: probe, at: probe.startIndex, bigEndian: bigEndian)
                    if (0xDC00...0xDFFF).contains(firstUnit) {
                        startByte += 2
                    }
                }
            }
            chosen = (startByte, finder.linesBeforeCut)
        }

        var prefixVerifyBytes = Data()
        var tailOverlapVerifyBytes = Data()
        if let baseOffset = scannedVerifyBaseOffset, !scannedVerifyBuffer.isEmpty {
            let verifyEnd = baseOffset + UInt64(scannedVerifyBuffer.count)
            let desiredPrefixStart = chosen.byte >= verifyPrefixContext ? (chosen.byte - verifyPrefixContext) : bom
            let prefixStart = max(baseOffset, desiredPrefixStart)
            let prefixEnd = min(chosen.byte, verifyEnd)
            if prefixEnd > prefixStart {
                prefixVerifyBytes = Data(scannedVerifyBuffer[Int(prefixStart - baseOffset) ..< Int(prefixEnd - baseOffset)])
            }
            if chosen.byte >= baseOffset && chosen.byte < verifyEnd {
                let lo = Int(chosen.byte - baseOffset)
                let hi = min(scannedVerifyBuffer.count, lo + Int(size >= chosen.byte ? (size - chosen.byte) : 0))
                if hi > lo {
                    tailOverlapVerifyBytes = Data(scannedVerifyBuffer[lo..<hi])
                }
            }
        }

        var scanPrefixDigest: Data? = nil
        if scanPrefixExpected && scanPrefixHashedEnd == alignedCut && alignedCut > scanDigestStart {
            var digest = Data(count: Int(CC_SHA256_DIGEST_LENGTH))
            digest.withUnsafeMutableBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                CC_SHA256_Final(base, &scanPrefixHasher)
            }
            scanPrefixDigest = digest
        }

        beforeFinalTailSeekForTesting?()
        if shouldCancel?() == true { throw CocoaError(.userCancelled) }
        let expectedTailBytes = size >= chosen.byte ? (size - chosen.byte) : 0
        let prefixLen = prefixVerifyBytes.count
        try file.seek(toOffset: chosen.byte - UInt64(prefixLen))
        let combinedTail = try readUpToExact(file, count: prefixLen + Int(expectedTailBytes), shouldCancel: shouldCancel)
        var scanRewriteDetected = prematureScanEOF
        let rawTail: Data
        if prefixLen > 0 {
            if combinedTail.count < prefixLen {
                scanRewriteDetected = true
                rawTail = Data()
            } else {
                if combinedTail.prefix(prefixLen) != prefixVerifyBytes {
                    scanRewriteDetected = true
                }
                rawTail = Data(combinedTail.dropFirst(prefixLen))
            }
        } else {
            rawTail = combinedTail
        }
        if !tailOverlapVerifyBytes.isEmpty {
            if rawTail.count < tailOverlapVerifyBytes.count || rawTail.prefix(tailOverlapVerifyBytes.count) != tailOverlapVerifyBytes {
                scanRewriteDetected = true
            }
        }
        // Verify scanned fixed-width prefix continuity on concurrent growth (Q22-07).
        if !scanRewriteDetected && alignedCut > scanDigestStart && !revision.isAppendOnly {
            var postGrowStat = stat()
            let postGrowOK = Darwin.fstat(file.fileDescriptor, &postGrowStat) == 0
            let pathGrowRev = BoundedFileReader.revision(at: url, rejectSymlink: rejectSymlink)
            let grewDuringRead = (postGrowOK && UInt64(max(0, postGrowStat.st_size)) > openFileRevision.size)
                || ((pathGrowRev?.size ?? 0) > openFileRevision.size)
            if grewDuringRead {
                if let expectedDigest = scanPrefixDigest {
                    let currentDigest = sha256Digest(
                        of: file,
                        rangeStart: scanDigestStart,
                        length: alignedCut - scanDigestStart,
                        shouldCancel: shouldCancel
                    )
                    if currentDigest != expectedDigest {
                        scanRewriteDetected = true
                    }
                } else {
                    scanRewriteDetected = true
                }
                if !scanRewriteDetected && chosen.byte > alignedCut,
                   let baseOffset = scannedVerifyBaseOffset,
                   alignedCut >= baseOffset {
                    let extraEnd = min(chosen.byte, baseOffset + UInt64(scannedVerifyBuffer.count))
                    if extraEnd > alignedCut {
                        let lo = Int(alignedCut - baseOffset)
                        let hi = Int(extraEnd - baseOffset)
                        let expectedSpan = Data(scannedVerifyBuffer[lo..<hi])
                        let currentSpan = readSample(file, at: alignedCut, length: expectedSpan.count)
                        if currentSpan != expectedSpan {
                            scanRewriteDetected = true
                        }
                    }
                }
            }
        }
        beforePostReadStabilityCheckForTesting?()
        var tailStability = evaluateTailReadStability(
            file: file,
            url: url,
            openFileRevision: openFileRevision,
            expectedBytes: expectedTailBytes,
            actualBytes: rawTail.count,
            rejectSymlink: rejectSymlink,
            scanRewriteDetected: scanRewriteDetected
        )
        // R40 F-10: Verify fixed-width scanned prefix continuity covering the final stability
        // observation when late growth occurs on a non-append-only file.
        if !tailStability.shrunkOrReplaced && !scanRewriteDetected && !revision.isAppendOnly
            && tailStability.observedMaxSize > openFileRevision.size {
            if alignedCut > scanDigestStart {
                if let expectedDigest = scanPrefixDigest {
                    let currentDigest = sha256Digest(
                        of: file,
                        rangeStart: scanDigestStart,
                        length: alignedCut - scanDigestStart,
                        shouldCancel: shouldCancel
                    )
                    if currentDigest != expectedDigest {
                        scanRewriteDetected = true
                    }
                } else {
                    scanRewriteDetected = true
                }
                if !scanRewriteDetected && chosen.byte > alignedCut,
                   let baseOffset = scannedVerifyBaseOffset,
                   alignedCut >= baseOffset {
                    let extraEnd = min(chosen.byte, baseOffset + UInt64(scannedVerifyBuffer.count))
                    if extraEnd > alignedCut {
                        let lo = Int(alignedCut - baseOffset)
                        let hi = Int(extraEnd - baseOffset)
                        let expectedSpan = Data(scannedVerifyBuffer[lo..<hi])
                        let currentSpan = readSample(file, at: alignedCut, length: expectedSpan.count)
                        if currentSpan != expectedSpan {
                            scanRewriteDetected = true
                        }
                    }
                }
            } else if !rawTail.isEmpty {
                let currentSpan = readSample(file, at: chosen.byte, length: rawTail.count)
                if currentSpan != rawTail {
                    scanRewriteDetected = true
                }
            }
            if scanRewriteDetected {
                prefixScanBounded = true
                tailStability = (true, true, tailStability.observedMaxSize)
            }
        }
        let decodedRes = try DocumentTextDecoder.decodeFixedWidthUTFWithTrailingCount(rawTail, encoding: info.encoding, truncated: true)
        return Snapshot(
            content: decodedRes.text,
            isTruncated: false,
            revision: revision,
            startByte: chosen.byte,
            startLine: prefixScanBounded ? 0 : chosen.line,
            leadingBOMBytes: bom,
            tailCheckpoint: nil,
            bytesScanned: bytesScanned,
            prefixScanBounded: prefixScanBounded,
            encoding: info.encoding,
            hasIncompleteTrailingSequence: decodedRes.trimmedTrailingBytes > 0,
            trimmedTrailingBytes: decodedRes.trimmedTrailingBytes,
            changedDuringRead: tailStability.changedDuringRead,
            tailTruncatedOrReplaced: tailStability.shrunkOrReplaced,
            observedPostReadSize: tailStability.observedMaxSize > revision.size ? tailStability.observedMaxSize : nil,
            canonicalPath: canonicalPath
        )
    }

    static func decode(_ input: Data, limit: Int = previewLimit) throws -> (content: String, isTruncated: Bool) {
        let truncated = input.count > limit
        let data = Data(input.prefix(limit))
        let decoded = try DocumentTextDecoder.decode(data, truncated: truncated)
        return (decoded.text, truncated)
    }
}

/// Separates active logical probe admission from timed-out physical workers still blocked in the
/// filesystem, preventing stalled mounted volumes from permanently starving healthy paths while
/// enforcing a hard ceiling on quarantined physical workers and reserving a serialized healthy
/// lane for unrelated paths when quarantine is saturated (R51 Q-01, R52 Q-01).
final class BoundedProbeAdmission: @unchecked Sendable {
    final class Ticket: @unchecked Sendable {
        fileprivate enum State { case active, retiredStalled, completed }
        fileprivate var state: State = .active
        fileprivate let isReserve: Bool
        fileprivate let pathKey: String?
        fileprivate weak var owner: BoundedProbeAdmission?

        fileprivate init(owner: BoundedProbeAdmission, isReserve: Bool, pathKey: String?) {
            self.owner = owner
            self.isReserve = isReserve
            self.pathKey = pathKey
        }

        /// Moves this ticket from active admission into the bounded stalled quarantine when its
        /// logical deadline expires, freeing active admission for healthy callers at most once.
        func markTimedOut() {
            owner?.markTimedOut(self)
        }

        /// Releases whichever bucket (`active` or `retiredStalled`) this ticket occupies,
        /// guaranteed at most once even under concurrent timeout and worker return.
        func finishPhysicalWork() {
            owner?.finishPhysicalWork(self)
        }
    }

    private let condition = NSCondition()
    private let maxActive: Int
    private let maxStalledTotal: Int
    private var activeCount = 0
    private var reserveActiveCount = 0
    private var reserveStalledCount = 0
    private let maxReserveStalled = 1
    private var stalledCount = 0
    private var stalledByPath: [String: Int] = [:]

    init(maxActive: Int, maxStalledTotal: Int? = nil) {
        self.maxActive = max(1, maxActive)
        self.maxStalledTotal = max(self.maxActive, maxStalledTotal ?? (self.maxActive * 4))
    }

    var counts: (active: Int, stalled: Int) {
        condition.lock()
        defer { condition.unlock() }
        return (activeCount + reserveActiveCount, stalledCount)
    }

    private var isHardExhaustedLocked: Bool {
        stalledCount >= maxStalledTotal
            && reserveStalledCount >= maxReserveStalled
            && activeCount == 0
            && reserveActiveCount == 0
    }

    /// True when both the normal stalled quarantine and the single healthy reserve lane are
    /// occupied by timed-out physical workers with no active worker running to free a slot (R58 Q-03).
    var isAdmissionExhausted: Bool {
        condition.lock()
        defer { condition.unlock() }
        return isHardExhaustedLocked
    }

    private func tryAcquireLocked(pathKey: String?) -> Ticket? {
        if activeCount < maxActive && stalledCount < maxStalledTotal {
            activeCount += 1
            return Ticket(owner: self, isReserve: false, pathKey: pathKey)
        }
        // R52 Q-01 & R54 Q-01: When the stalled quarantine is saturated, keep a single serialized
        // healthy reserve lane open for paths that do NOT already have a stalled worker, while
        // enforcing a hard reserve-stalled ceiling (`maxReserveStalled = 1`) so repeated reserve
        // timeouts can never grow physical workers without bound.
        if stalledCount >= maxStalledTotal && reserveActiveCount == 0 && reserveStalledCount < maxReserveStalled {
            if let pathKey, (stalledByPath[pathKey] ?? 0) > 0 {
                return nil
            }
            reserveActiveCount += 1
            return Ticket(owner: self, isReserve: true, pathKey: pathKey)
        }
        return nil
    }

    func tryAcquire(pathKey: String? = nil) -> Ticket? {
        condition.lock()
        defer { condition.unlock() }
        return tryAcquireLocked(pathKey: pathKey)
    }

    func acquire(
        until deadline: DispatchTime,
        pathKey: String? = nil,
        isCancelled: () -> Bool = { false }
    ) -> Ticket? {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if isCancelled() { return nil }
            if let ticket = tryAcquireLocked(pathKey: pathKey) {
                return ticket
            }
            // R58 Q-03: Fail immediately when both normal stalled quarantine and the reserve lane
            // are hard-exhausted instead of waiting behind permanently unavailable slots.
            if isHardExhaustedLocked {
                return nil
            }
            let nowNanos = DispatchTime.now().uptimeNanoseconds
            let deadlineNanos = deadline.uptimeNanoseconds
            if nowNanos >= deadlineNanos {
                return nil
            }
            let remainingSeconds = TimeInterval(deadlineNanos - nowNanos) / 1_000_000_000.0
            let wakeDate = Date(timeIntervalSinceNow: min(remainingSeconds, 0.05))
            _ = condition.wait(until: wakeDate)
        }
    }

    fileprivate func markTimedOut(_ ticket: Ticket) {
        condition.lock()
        if ticket.state == .active {
            ticket.state = .retiredStalled
            if ticket.isReserve {
                reserveActiveCount = max(0, reserveActiveCount - 1)
                reserveStalledCount += 1
            } else {
                activeCount = max(0, activeCount - 1)
            }
            stalledCount += 1
            if let key = ticket.pathKey {
                stalledByPath[key, default: 0] += 1
            }
            condition.broadcast()
        }
        condition.unlock()
    }

    fileprivate func finishPhysicalWork(_ ticket: Ticket) {
        condition.lock()
        switch ticket.state {
        case .active:
            ticket.state = .completed
            if ticket.isReserve {
                reserveActiveCount = max(0, reserveActiveCount - 1)
            } else {
                activeCount = max(0, activeCount - 1)
            }
            condition.broadcast()
        case .retiredStalled:
            ticket.state = .completed
            stalledCount = max(0, stalledCount - 1)
            if ticket.isReserve {
                reserveStalledCount = max(0, reserveStalledCount - 1)
            }
            if let key = ticket.pathKey {
                let rem = (stalledByPath[key] ?? 1) - 1
                if rem <= 0 {
                    stalledByPath.removeValue(forKey: key)
                } else {
                    stalledByPath[key] = rem
                }
            }
            condition.broadcast()
        case .completed:
            break
        }
        condition.unlock()
    }
}
