import Foundation

/// MacRufus deviation (no Windows counterpart): macOS gates raw access to removable media behind the
/// "Removable Volumes" privacy permission (TCC) of the responsible app, even for root. A plain open(2) is refused
/// with EPERM and never asks the user; /usr/libexec/authopen checks the same permission on the responsible process
/// and shows the system consent prompt. Once the user allows it, the grant applies to MacRufus as a whole, so later
/// plain opens (including those of newfs_* and the bundled file system libraries) succeed too.
enum AuthOpen {
    nonisolated(unsafe) static var tool = "/usr/libexec/authopen"

    /// Opens `path` with `flags` through authopen and returns the descriptor passed back over SCM_RIGHTS.
    static func open(_ path: String, flags: Int32) -> Int32? {
        var sv: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sv) == 0 else { return nil }
        defer { Darwin.close(sv[0]) }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, sv[1], STDOUT_FILENO)
        posix_spawn_file_actions_addclose(&actions, sv[0])
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)

        let args = [tool, "-stdoutpipe", "-o", String(flags), path]
        var cargs = args.map { strdup($0) } + [nil]
        defer { cargs.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, args[0], &actions, nil, &cargs, environ)
        Darwin.close(sv[1])
        guard rc == 0 else { return nil }

        let fd = receiveDescriptor(sv[0])
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        return fd
    }

    private static func receiveDescriptor(_ sock: Int32) -> Int32? {
        var byte: UInt8 = 0
        let space = MemoryLayout<cmsghdr>.size + MemoryLayout<Int32>.size + 16
        let control = UnsafeMutableRawPointer.allocate(byteCount: space, alignment: MemoryLayout<cmsghdr>.alignment)
        defer { control.deallocate() }
        return withUnsafeMutablePointer(to: &byte) { bp -> Int32? in
            var iov = iovec(iov_base: UnsafeMutableRawPointer(bp), iov_len: 1)
            return withUnsafeMutablePointer(to: &iov) { iovp -> Int32? in
                var msg = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: iovp, msg_iovlen: 1,
                                 msg_control: control, msg_controllen: socklen_t(space), msg_flags: 0)
                var n: Int
                repeat { n = recvmsg(sock, &msg, 0) } while n < 0 && errno == EINTR
                guard n > 0, msg.msg_controllen >= socklen_t(MemoryLayout<cmsghdr>.size) else { return nil }
                let cmsg = control.assumingMemoryBound(to: cmsghdr.self)
                guard cmsg.pointee.cmsg_level == SOL_SOCKET, cmsg.pointee.cmsg_type == SCM_RIGHTS else { return nil }
                // CMSG_DATA: the payload follows the header, aligned to 4 bytes on Darwin
                let hdr = (MemoryLayout<cmsghdr>.size + 3) & ~3
                return control.load(fromByteOffset: hdr, as: Int32.self)
            }
        }
    }
}
