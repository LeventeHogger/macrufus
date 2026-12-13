import Foundation

// How file content reaches a freshly formatted volume. Every file system is written without mounting it: FAT,
// exFAT and UDF by MacRufus' own writers, as Windows' drivers write them; NTFS and ext through their libraries
// (libntfs-3g, ext2fs). Only a UDF layout the UDF writer does not take is mounted by macOS and written through paths.
// The ISO extraction writes only through this protocol; the file system layer provides the implementations.
// Paths are relative to the volume root, '/' separated, case preserved.

protocol FileSink: AnyObject {
    func write(_ data: UnsafeRawBufferPointer) throws
    /// Flush, set the final size, close.
    func close() throws
}

protocol VolumeWriter: AnyObject {
    func makeDirectory(_ rel: String) throws
    func createFile(_ rel: String, size: UInt64) throws -> FileSink
    func setTimes(_ rel: String, created: Date?, modified: Date?, accessed: Date?) throws
    func setHidden(_ rel: String, _ hidden: Bool) throws
    func exists(_ rel: String) -> Bool
    func remove(_ rel: String) throws
    /// MoveFile(): fails when `to` names another file or directory; a new case of the same name renames it.
    func rename(_ from: String, _ to: String) throws
    /// Read back (verification, md5sum updates). Returns nil if the file does not exist.
    func read(_ rel: String, body: (UnsafeRawBufferPointer) throws -> Void) throws -> Bool
    /// Commit everything to the device (unmount / ntfs_umount / ext2fs_close).
    func finish() throws
}

/// Extra capability of a volume writer: Rock Ridge symlinks (CreateSymbolicLinkU() in iso.c, NTFS only in Rufus).
/// Not part of the VolumeWriter contract; writers that can do it also conform to this.
protocol SymlinkCapableVolume: AnyObject {
    func createSymlink(_ rel: String, target: String, isDirectory: Bool) throws
}

/// Extra capability of a volume writer: the DOS attribute byte (FAT, exFAT), for the files Rufus creates with
/// attributes (CreateFile(..., FILE_ATTRIBUTE_READONLY | FILE_ATTRIBUTE_SYSTEM | FILE_ATTRIBUTE_HIDDEN, ...)).
/// The archive bit is added as the Windows drivers add it to every new file.
protocol DOSAttributesVolume: AnyObject {
    /// False for a wrapper whose wrapped writer has no DOS attributes
    var storesDOSAttributes: Bool { get }
    func setDOSAttributes(_ rel: String, _ attributes: UInt8) throws
}

extension VolumeWriter {
    /// The attributes Rufus passes to CreateFile() for a file it creates (FILE_ATTRIBUTE_READONLY, _HIDDEN, _SYSTEM),
    /// set right after the file is written; writers without DOS attributes get the hidden flag only.
    func setCreateAttributes(_ rel: String, _ attributes: UInt8) throws {
        if let a = self as? DOSAttributesVolume, a.storesDOSAttributes {
            try a.setDOSAttributes(rel, attributes)
        } else if attributes & 0x02 != 0 {
            try setHidden(rel, true)
        }
    }
}

extension DOSAttributesVolume {
    var storesDOSAttributes: Bool { true }
}
