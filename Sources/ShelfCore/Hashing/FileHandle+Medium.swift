import Foundation

#if canImport(Darwin)
    import Darwin
#endif

/// Past the Mac's memory, to the disk itself.
///
/// A file just written is still in memory, and reading it back normally reads
/// that. A card that lost the data would then be proved good by the Mac's own
/// copy ([ADR 0002](../../../docs/adr/0002-copy-verify-then-trust.md), addendum
/// of 28 December 2026). Both switches are Darwin's; elsewhere a copy is read
/// back the ordinary way.
extension FileHandle {

    /// Neither fills the memory nor is served from it. It has to be set for the
    /// writing *and* for the reading: pages left behind by an ordinary write are
    /// used whatever the reader asked for.
    func bypassCache() {
        #if canImport(Darwin)
            _ = fcntl(fileDescriptor, F_NOCACHE, 1)
        #endif
    }

    /// Asks the drive to empty its own buffer too, which `synchronize` does not.
    /// Not every file system can; then it is `synchronize` as before.
    func synchronizeToMedium() throws {
        #if canImport(Darwin)
            if fcntl(fileDescriptor, F_FULLFSYNC) != -1 { return }
        #endif
        try synchronize()
    }
}
