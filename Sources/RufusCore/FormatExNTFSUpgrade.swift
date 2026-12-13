import Foundation

/// ntfs.sys' NTFS 1.2 → 3.1 upgrade: what Windows writes the first time it mounts the elementary volume FormatEx leaves
/// ($Volume flagged "upgrade on mount"), so the volume Rufus hands over is NTFS 3.1 as on Windows: libntfs-3g's
/// compression, $Secure, $Extend and reparse points need 3.x. Measured on volumes Windows 11 (build 26100) upgraded in
/// WinPE (4–64 KB clusters, 7 MB–256 GB), and with 512 B–2 KB clusters on 1 GB volumes Windows 11 (build 26300)
/// formatted; FormatExNTFSUpgradeTests holds the numbers.
///
/// What the upgrade writes:
/// - $Volume: version 3.1, flags 0x80 (the "upgrade on mount" bit cleared).
/// - $Secure (record 9, $Quota's record in 1.2): $SDS with 5 security descriptors (ids 0x100–0x104), $SDH, $SII. The
///   system files' inline $SECURITY_DESCRIPTORs go: $STANDARD_INFORMATION grows to 72 bytes with the security id
///   (records 0–4, 6, 8, 10; the root and $Boot keep their 1.2 attributes).
/// - $Extend (record 11) with $Quota, $ObjId, $Reparse, $Deleted and $RmMetadata (TxF: $Repair, $Txf, $TxfLog with
///   $Tops, the CLFS log $TxfLog.blf and its two containers) in new records from 24 (from 32 when the MFT had 32); an
///   MFT under 64 KB grows to 256 KB, and its $BITMAP to 4104 bytes. Under 10.5 MB TxF finds no room for the
///   containers and keeps a log without them; under 9 MB it deletes the log too.
/// - $AttrDef: the NTFS 3 definitions (2560 bytes); $UpCase gains its $Info stream; the root a $TXF_DATA stream.
/// - Clusters: first fit from LCN 0 outside the MFT zone, in this order: the MFT bitmap's second cluster, $Deleted's
///   index allocation, $SDS, $Tops:$T, $TxfLog.blf, the containers. Of the new files only the first clusters of $SDS,
///   its mirror at 256 KB, the log and the first container's first cluster are written.
///
/// Every record and index is edited as ntfs.sys edits it (memmove()), so the bytes left past a record's end and in an
/// index entry's padding are Windows' too. The free records of the grown MFT are written as zeros: Windows leaves
/// them as the drive had them.
extension FormatExNTFS {
    /// $Secure's security descriptors, by id: files, $Volume and the views, $RmMetadata's directories, the CLFS log,
    /// its containers.
    static let sidFile: UInt32 = 0x100, sidVolume: UInt32 = 0x101, sidMetadata: UInt32 = 0x102, sidLog: UInt32 = 0x103
    static let sidContainer: UInt32 = 0x104

    /// The size of each of TxF's two CLFS log containers: 1 MB per 2,048,000,000 bytes of volume (rounded up), 2 to
    /// 10 MB; 1 MB on volumes under 42 MB; none under 10.5 MB.
    public static func txfContainerBytes(volumeBytes v: UInt64) -> UInt64 {
        if v < 10_500_000 { return 0 }
        if v < 42_000_000 { return 1 << 20 }
        return min(max(FormatEx.ceilDiv(v, 2_048_000_000), 2), 10) << 20
    }

    /// Whether TxF keeps its log $TxfLog.blf on a volume too small for containers: when the volume has at least
    /// 4,258,816 bytes free once the upgrade's other files have their clusters (Windows 11 build 26300: kept with
    /// 4,258,816 and 4,259,840 bytes free on 1 and 4 KB clusters, deleted again with 4,254,720 and 4,255,744; about
    /// 8.16 MB volumes). Otherwise it creates the log and deletes it, so its record stays behind, free.
    public static func txfKeepsLog(freeBytes: UInt64) -> Bool { freeBytes >= 4_258_816 }

    /// The clock readings of the upgrade (FILETIMEs, 100 ns), in the order ntfs.sys takes them: the files it creates
    /// in one go ($Quota, $ObjId, $Reparse, $RmMetadata, $Repair, $Deleted, $TxfLog, the root's access), then TxF's
    /// ($Txf and $Tops), the log, each container, and the writes to the log and the containers. Measured (Windows 11,
    /// build 26300): $Secure and $Extend keep the format's time, each group above has one time, the groups are
    /// milliseconds apart, and the index entries carry the times of the files' records.
    public struct MountTimes: Sendable, Equatable {
        public var created: UInt64
        public var txf: UInt64
        public var log: UInt64
        public var container1: UInt64
        /// also $TxfLog's modification: the second container joins its index
        public var container2: UInt64
        public var container2Written: UInt64
        /// the log and the first container written
        public var logWritten: UInt64

        /// One time for every event.
        public init(_ t: UInt64) {
            (created, txf, log, container1, container2, container2Written, logWritten) = (t, t, t, t, t, t, t)
        }

        /// The events read from a clock in order, each later than the one before.
        public static func reading(_ clock: () -> UInt64) -> MountTimes {
            var last: UInt64 = 0
            func next() -> UInt64 {
                last = max(clock(), last + 1)
                return last
            }
            var m = MountTimes(next())
            m.txf = next(); m.log = next(); m.container1 = next(); m.container2 = next()
            m.container2Written = next(); m.logWritten = next()
            return m
        }
    }

    /// Whether upgrade() knows the layout: the cluster sizes FormatEx offers, 512 bytes to 64 KB. Leaving a volume at
    /// NTFS 1.2 would refuse every reparse point written before Windows mounts it (WinToGo junctions, Rock Ridge
    /// symlinks; libntfs-3g needs 3.x).
    public static func canUpgrade(_ l: Layout) -> Bool {
        l.clusterBytes >= 512 && l.clusterBytes <= 65536 && l.clusterBytes & (l.clusterBytes - 1) == 0
    }

    /// What ntfs.sys writes to upgrade the volume structures() wrote (same layout, label, time and indexing), as
    /// (offset in the partition, bytes), cluster-aligned. `guid`: the TxF log's GUID (MachineIdentity.timeGUID()); the
    /// containers and $Tops get the next two.
    /// MacRufus deviation: records and index blocks keep LSN 0; the log's path names volume txfVolumeNumber.
    public static func upgrade(_ l: Layout, label: String, fileTime t: UInt64, notContentIndexed: Bool,
                               mount times: MountTimes, guid: [UInt8], fixedMedia: Bool = false) -> [(offset: UInt64, data: [UInt8])]? {
        let mt = times.created
        guard canUpgrade(l), guid.count == 16 else { return nil }
        let cs = l.clusterBytes
        let initial = l.mftRecords
        let extend = initial < 64
        let count = extend ? 256 : initial
        let firstNew = extend ? max(24, initial) : 24
        let containerBytes = txfContainerBytes(volumeBytes: l.volumeBytes)
        // small: no containers; noLog: no log either
        let small = containerBytes == 0
        func g(_ k: Int) -> [UInt8] {
            var x = guid
            FormatEx.put32(&x, 0, UInt32(truncatingIfNeeded: get32(guid, 0) + k))
            return x
        }

        // The MFT as FormatEx wrote it; the records it grows by are free
        let m = mft(l, label: label, time: t, notContentIndexed: notContentIndexed, fixedMedia: fixedMedia)
        var r = (0..<count).map { n in
            n < initial ? MFTRecordImage(protected: Array(m[(n * recordSize)..<((n + 1) * recordSize)]))
                        : MFTRecordImage(zero: ())
        }

        // Clusters
        var bm = ClusterMap(l)
        bm.mark(l.mftLCN, UInt64(count * recordSize) / cs)
        let mftBitmapBytes: UInt64 = extend ? 0x1008 : 8
        // the grown bitmap takes 8 KB on clusters of 4 KB and smaller
        let mftBitmapAlloc = FormatEx.alignUp(mftBitmapBytes, extend ? max(cs, 4096) : cs)
        var mftBitmapRuns: [(UInt64?, UInt64)] = [(l.mftBitmapLCN, 1)]
        if mftBitmapAlloc > cs {
            guard let c = bm.allocate(mftBitmapAlloc / cs - 1) else { return nil }
            mftBitmapRuns.append((c, mftBitmapAlloc / cs - 1))
        }
        let deletedBytes = FormatEx.alignUp(0x10000, cs)
        // $SDS is sized for its first three descriptors (and the copy 256 KB on); the log's descriptor, added once
        // $TxfLog.blf has its clusters, grows it into the next free cluster where that does not fit (512-byte
        // clusters), before the containers get theirs
        let sdsBytes: UInt64 = small ? 0x1F8 : 0x274
        let sdsAlloc = FormatEx.alignUp(0x40000 + 0x1F8, cs)
        let sdsGrown = FormatEx.alignUp(0x40000 + sdsBytes, cs)
        let topsTBytes: UInt64 = 0x10_0000
        let blfBytes = FormatEx.alignUp(0x10000, cs)
        guard let deletedLCN = bm.allocate(deletedBytes / cs), let sdsLCN = bm.allocate(sdsAlloc / cs),
              let topsTLCN = bm.allocate(topsTBytes / cs) else { return nil }
        var sdsRuns: [(UInt64?, UInt64)] = [(sdsLCN, sdsAlloc / cs)]
        var blfLCN: UInt64 = 0, c1LCN: UInt64 = 0, c2LCN: UInt64 = 0
        // noLog: no log either
        let noLog = small && !txfKeepsLog(freeBytes: bm.free * cs)
        if !noLog {
            guard let b = bm.allocate(blfBytes / cs) else { return nil }
            blfLCN = b
        }
        if !small {
            if sdsGrown > sdsAlloc {
                guard let e = bm.allocate((sdsGrown - sdsAlloc) / cs) else { return nil }
                sdsRuns.append((e, (sdsGrown - sdsAlloc) / cs))
            }
            guard let x = bm.allocate(containerBytes / cs), let y = bm.allocate(containerBytes / cs) else { return nil }
            (c1LCN, c2LCN) = (x, y)
        }

        // Records
        let q = firstNew, oid = q + 1, rp = q + 2, rm = q + 3, repair = q + 4, del = q + 5, txfLog = q + 6, txf = q + 7
        let tops = q + 8, blf = q + 9, c1 = q + 10, c2 = q + 11
        let seq = r.map { $0.sequence == 0 ? UInt16(1) : $0.sequence }
        func ref(_ n: Int) -> UInt64 { UInt64(n) | UInt64(seq[n]) << 48 }
        let root = ref(5), ext = ref(11)
        func attr(_ type: UInt32, _ id: UInt16, _ value: [UInt8], name: String = "", indexed: Bool = false,
                  unnamedOffset: UInt16? = 0) -> [UInt8] {
            var a = Attribute(type: type, id: id, name: name, value: value, indexed: indexed)
            a.unnamedOffset = unnamedOffset
            return a.bytes()
        }
        func data(_ id: UInt16, type: UInt32 = 0x80, name: String = "", lcn: UInt64?, alloc: UInt64, real: UInt64,
                  initialized: UInt64) -> [UInt8] {
            var a = Attribute(type: type, id: id, name: name)
            a.unnamedOffset = 0
            a.nonResident = (alloc, real, initialized, alloc == 0 ? UInt64.max : alloc / cs - 1,
                             lcn.map { [($0, alloc / cs)] } ?? [])
            return a.bytes()
        }
        // `changed`: the modification, MFT change and access times, when they are later than the creation
        func si(_ time: UInt64, _ fa: UInt32, _ sid: UInt32, unnamedOffset: UInt16? = 0, changed: UInt64? = nil) -> [UInt8] {
            var v = standardInformation(time, attributes: fa) + [UInt8](repeating: 0, count: 24)
            if let changed { for i in 1..<4 { FormatEx.put64(&v, 8 * i, changed) } }
            FormatEx.put32(&v, 0x34, sid)
            return attr(0x10, 0, v, unnamedOffset: unnamedOffset)
        }
        func fn(_ id: UInt16, parent: UInt64, _ name: String, time: UInt64? = nil, fa: UInt32, alloc: UInt64 = 0,
                real: UInt64 = 0, namespace: UInt8 = 0) -> [UInt8] {
            attr(0x30, id, fileNameValue(parent: parent, name, time: time ?? mt, alloc: alloc, real: real, attributes: fa,
                                         namespace: namespace), indexed: true)
        }
        func view(_ v: [UInt8]) -> [UInt8] {
            var v = v
            v[12] = l.indexBlockClustersField
            return v
        }
        // an index entry: the duplicated information carries the times of the file's $STANDARD_INFORMATION
        func entry(_ n: Int, parent: UInt64, _ name: String, fa: UInt32, alloc: UInt64 = 0, real: UInt64 = 0,
                   time: UInt64? = nil, changed: UInt64? = nil) -> (UInt64, [UInt8]) {
            var k = fileNameValue(parent: parent, name, time: time ?? mt, alloc: alloc, real: real, attributes: fa, namespace: 0)
            if let changed { for i in 1..<4 { FormatEx.put64(&k, 8 + 8 * i, changed) } }
            return (ref(n), k)
        }
        func i30(_ entries: [(UInt64, [UInt8])]) -> [UInt8] {
            indexRoot(inserting: entries, clustersField: l.indexBlockClustersField)
        }
        let dir: UInt32 = 0x1000_0006, viewFile: UInt32 = 0x2000_0006, hs: UInt32 = 0x06, archive: UInt32 = 0x20

        // The system files lose their security descriptors to $Secure: ntfs.sys first makes its other changes, then
        // deletes $SECURITY_DESCRIPTOR, then grows $STANDARD_INFORMATION
        func convert(_ n: Int, _ sid: UInt32) {
            r[n].remove(at: r[n].find(0x50)!)
            r[n].growStandardInformation(securityID: sid)
        }
        if extend {
            let o = r[0].find(0x80)!
            var d = Attribute(type: 0x80, id: 6)
            let mb = UInt64(count * recordSize)
            d.nonResident = (mb, mb, mb, mb / cs - 1, [(l.mftLCN, mb / cs)])
            r[0].replace(at: o, with: d.bytes())
            var b = Attribute(type: 0xB0, id: 5)
            b.nonResident = (mftBitmapAlloc, mftBitmapBytes, mftBitmapBytes, mftBitmapAlloc / cs - 1, mftBitmapRuns)
            r[0].replace(at: r[0].find(0xB0)!, with: b.bytes())
        }
        convert(0, sidFile)
        convert(1, sidFile)
        convert(2, sidFile)
        convert(3, sidVolume)
        let vi = r[3].find(0x70)! + 0x18
        r[3].b[vi + 8] = 3; r[3].b[vi + 9] = 1; FormatEx.put16(&r[3].b, vi + 10, 0x0080)
        let ad = r[4].find(0x80)!
        FormatEx.put64(&r[4].b, ad + 0x30, UInt64(FormatExNTFSUpgradeData.attrDef31Bytes))
        FormatEx.put64(&r[4].b, ad + 0x38, UInt64(FormatExNTFSUpgradeData.attrDef31Bytes))
        convert(4, sidFile)
        FormatEx.put64(&r[5].b, r[5].find(0x10)! + 0x18 + 0x18, mt)   // the root's access time
        r[5].insert(attr(0x100, 9, FormatExNTFSUpgradeData.rootTxfData, name: "$TXF_DATA"), at: r[5].used - 8)
        FormatEx.put16(&r[5].b, 0x28, 10)
        convert(6, sidFile)
        convert(8, sidFile)
        r[10].insert(attr(0x80, 4, upcaseInfo, name: "$Info"), at: r[10].used - 8)
        FormatEx.put16(&r[10].b, 0x28, 5)
        convert(10, sidFile)

        // $Secure and $Extend take over records 9 and 11. Without containers, the last descriptor is never added.
        var sdsAttribute = Attribute(type: 0x80, id: 8, name: "$SDS")
        sdsAttribute.unnamedOffset = 0
        sdsAttribute.nonResident = (sdsGrown, 0x40000 + sdsBytes, 0x40000 + sdsBytes, sdsGrown / cs - 1, sdsRuns)
        r[9] = MFTRecordImage(number: 9, sequence: 9, flags: 9, nextID: 9, endFill: 0, [
            si(t, viewFile, sidVolume, unnamedOffset: nil),
            fn(7, parent: root, "$Secure", time: t, fa: viewFile, namespace: 3),
            sdsAttribute.bytes(),
            attr(0x90, 6, view(small ? FormatExNTFSUpgradeData.sdhSmall : FormatExNTFSUpgradeData.sdh), name: "$SDH"),
            attr(0x90, 5, view(small ? FormatExNTFSUpgradeData.siiSmall : FormatExNTFSUpgradeData.sii), name: "$SII"),
        ])
        r[11] = MFTRecordImage(number: 11, sequence: 11, flags: 3, nextID: 5, endFill: 0, [
            si(t, hs, sidVolume, unnamedOffset: nil),
            fn(3, parent: root, "$Extend", time: t, fa: dir, namespace: 3),
            attr(0x90, 4, i30([entry(q, parent: ext, "$Quota", fa: viewFile), entry(oid, parent: ext, "$ObjId", fa: viewFile),
                                entry(rp, parent: ext, "$Reparse", fa: viewFile), entry(rm, parent: ext, "$RmMetadata", fa: dir),
                                entry(del, parent: ext, "$Deleted", fa: dir)]), name: "$I30"),
        ])
        // an entry of 0x68 bytes was deleted before the last 0x68: their bytes stay past the end
        let u11 = r[11].used
        r[11].b.replaceSubrange(u11..<(u11 + 0x68), with: r[11].b[(u11 - 0x68)..<u11])

        // The new records
        func new(_ n: Int, flags: UInt16, nextID: UInt16, _ a: [[UInt8]]) {
            r[n] = MFTRecordImage(number: n, sequence: seq[n], flags: flags, nextID: nextID, endFill: 0x1147_7982, a)
        }
        var quotaQ = view(FormatExNTFSUpgradeData.quotaQ)
        FormatEx.put64(&quotaQ, 0x44, mt)
        FormatEx.put64(&quotaQ, 0x8C, mt)
        new(q, flags: 0x0D, nextID: 4, [si(mt, viewFile, sidVolume), fn(1, parent: ext, "$Quota", fa: viewFile),
                                       attr(0x90, 3, view(FormatExNTFSUpgradeData.quotaO), name: "$O"),
                                       attr(0x90, 2, quotaQ, name: "$Q")])
        new(oid, flags: 0x0D, nextID: 3, [si(mt, viewFile, sidVolume), fn(1, parent: ext, "$ObjId", fa: viewFile),
                                         attr(0x90, 2, view(FormatExNTFSUpgradeData.objIdO), name: "$O")])
        new(rp, flags: 0x0D, nextID: 3, [si(mt, viewFile, sidVolume), fn(1, parent: ext, "$Reparse", fa: viewFile),
                                        attr(0x90, 2, view(FormatExNTFSUpgradeData.reparseR), name: "$R")])
        new(rm, flags: 3, nextID: 3, [si(mt, hs, sidMetadata), fn(1, parent: ext, "$RmMetadata", fa: dir),
                                     attr(0x90, 2, i30([entry(repair, parent: ref(rm), "$Repair", fa: hs),
                                                        entry(txfLog, parent: ref(rm), "$TxfLog", fa: dir),
                                                        entry(txf, parent: ref(rm), "$Txf", fa: dir, time: times.txf)]),
                                          name: "$I30")])
        new(repair, flags: 5, nextID: 5, [si(mt, hs, sidVolume), fn(1, parent: ref(rm), "$Repair", fa: hs),
                                         data(4, lcn: nil, alloc: 0, real: 0, initialized: 0),
                                         attr(0x80, 2, FormatExNTFSUpgradeData.repairConfig, name: "$Config")])
        new(del, flags: 7, nextID: 5, [si(mt, hs, sidVolume), fn(1, parent: ext, "$Deleted", fa: dir),
                                      attr(0x90, 2, view(FormatExNTFSUpgradeData.deletedI30), name: "$I30"),
                                      data(3, type: 0xA0, name: "$I30", lcn: deletedLCN, alloc: deletedBytes, real: 0, initialized: 0),
                                      attr(0xB0, 4, [UInt8](repeating: 0, count: 8), name: "$I30")])
        var logEntries = [entry(tops, parent: ref(txfLog), "$Tops", fa: hs, time: times.txf)]
        if !noLog {
            // without containers the index keeps the log as it was created: no size, its creation time
            logEntries.append(entry(blf, parent: ref(txfLog), "$TxfLog.blf", fa: archive, alloc: blfBytes, real: small ? 0 : blfBytes,
                                    time: times.log, changed: small ? times.log : times.logWritten))
        }
        if !small {
            logEntries += [entry(c1, parent: ref(txfLog), "$TxfLogContainer00000000000000000001", fa: archive,
                                 alloc: containerBytes, real: containerBytes, time: times.container1, changed: times.logWritten),
                           entry(c2, parent: ref(txfLog), "$TxfLogContainer00000000000000000002", fa: archive,
                                 alloc: containerBytes, real: containerBytes, time: times.container2,
                                 changed: times.container2Written)]
        }
        new(txfLog, flags: 3, nextID: 3, [si(mt, hs, sidMetadata, changed: small ? times.log : times.container2),
                                         fn(1, parent: ref(rm), "$TxfLog", fa: dir),
                                         attr(0x90, 2, i30(logEntries), name: "$I30")])
        new(txf, flags: 3, nextID: 4, [si(times.txf, 0x8000_0006, sidMetadata),
                                      fn(1, parent: ref(rm), "$Txf", time: times.txf, fa: dir),
                                      attr(0x90, 2, view(FormatExNTFSUpgradeData.txfI30), name: "$I30"),
                                      attr(0x100, 3, FormatExNTFSUpgradeData.txfTxfData, name: "$TXF_DATA")])
        var topsData = small ? FormatExNTFSUpgradeData.topsSmall : FormatExNTFSUpgradeData.tops
        if !small { topsData.replaceSubrange(8..<24, with: g(2)) }
        new(tops, flags: 1, nextID: 5, [si(times.txf, hs, sidMetadata), fn(1, parent: ref(txfLog), "$Tops", time: times.txf, fa: hs),
                                       attr(0x80, 2, topsData, unnamedOffset: nil),
                                       data(4, name: "$T", lcn: topsTLCN, alloc: topsTBytes, real: topsTBytes,
                                            initialized: topsTBytes)])
        if noLog {
            // TxF created its log, found no room for the containers and deleted it: a free record
            r[blf] = MFTRecordImage(number: blf, sequence: seq[blf] + 1, flags: 0, nextID: 1, endFill: 0x1147_7982,
                                    [si(times.log, archive, sidLog)])
            FormatEx.put16(&r[blf].b, 0x12, 0)
        } else {
            new(blf, flags: 1, nextID: 3, [si(times.log, archive, sidLog, changed: times.logWritten),
                                          fn(2, parent: ref(txfLog), "$TxfLog.blf", time: times.log, fa: archive, alloc: blfBytes),
                                          data(1, lcn: blfLCN, alloc: blfBytes, real: blfBytes, initialized: blfBytes)])
            for (n, lcn, k, c, w) in [(c1, c1LCN, 1, times.container1, times.logWritten),
                                      (c2, c2LCN, 2, times.container2, times.container2Written)] where !small {
                new(n, flags: 1, nextID: 3, [si(c, archive, sidContainer, changed: w),
                                            fn(2, parent: ref(txfLog), "$TxfLogContainer0000000000000000000\(k)", time: c,
                                               fa: archive, alloc: containerBytes),
                                            data(1, lcn: lcn, alloc: containerBytes, real: containerBytes,
                                                 initialized: containerBytes)])
            }
        }

        // The update sequence numbers: how many times ntfs.sys wrote each record
        var usn = [UInt16](repeating: 1, count: count)
        for n in 0..<12 { usn[n] = 2 }
        usn[5] = 4; usn[6] = 3
        for k in 0..<(small ? 10 : 12) {
            usn[firstNew + k] = small ? 2 : k < 4 ? 2 : k < 8 ? (cs <= 16384 ? 3 : 4) : 3   // a log without containers: written once
        }
        var newMFT: [UInt8] = []
        for n in 0..<count {
            if n >= initial && r[n].isZero { newMFT += r[n].b; continue }
            newMFT += r[n].protected(usn: usn[n])
        }
        // The MFT's bitmap: the system records and the new ones
        var mftBitmap = [UInt8](repeating: 0, count: Int(mftBitmapAlloc))
        for n in 0..<count where n < 16 || (n >= firstNew && n < firstNew + (small ? 10 : 12) && !(noLog && n == blf)) {
            mftBitmap[n / 8] |= 1 << UInt8(n % 8)
        }

        // The root's index block: $Secure in $Quota's place, $Extend, the root's access time
        let rootBlock = rootIndexUpgraded(l, time: t, notContentIndexed: notContentIndexed, mountTime: mt)

        // The writes: the new files' data, the bitmaps, $AttrDef, the root's index, the MFT and its mirror
        var w: [(offset: UInt64, data: [UInt8])] = []
        var sds = [UInt8](repeating: 0, count: Int(FormatEx.alignUp(sdsBytes, cs)))
        sds.replaceSubrange(0..<Int(sdsBytes), with: FormatExNTFSUpgradeData.sds.prefix(Int(sdsBytes)))
        w.append((sdsLCN * cs, sds))
        // the copy at 256 KB, cluster by cluster through the runs (its end may be in the cluster $SDS grew into)
        for k in 0..<(sds.count / Int(cs)) {
            var vcn = 0x40000 / cs + UInt64(k), lcn: UInt64 = 0
            for (start, n) in sdsRuns {
                if vcn < n { lcn = start! + vcn; break }
                vcn -= n
            }
            w.append((lcn * cs, Array(sds[(k * Int(cs))..<((k + 1) * Int(cs))])))
        }
        if !noLog {
            w.append((blfLCN * cs, txfLogFile(guid: g(0), containerBytes: containerBytes, sectorSize: l.bytesPerSector)
                      + [UInt8](repeating: 0, count: Int(blfBytes) - 0x10000)))
        }
        if !small {
            // the container's first three blocks (0x600 bytes, 0x3000 on 4 KB sectors: a cluster, or the clusters
            // that hold them)
            var c = [UInt8](repeating: 0, count: 0x600)
            for (o, h) in FormatExNTFSUpgradeData.containerHeader { let d = hex(h); c.replaceSubrange(o..<(o + d.count), with: d) }
            c.replaceSubrange(0xA4..<0xB4, with: g(1))
            c.replaceSubrange(0x370..<0x380, with: g(2))
            c.replaceSubrange(0x4F0..<0x500, with: g(2))
            if l.bytesPerSector == 4096 { c = CLFS4K.containerStart(c) }
            c += [UInt8](repeating: 0, count: Int(FormatEx.alignUp(UInt64(c.count), cs)) - c.count)
            w.append((c1LCN * cs, c))
        }
        // The MFT's bitmap, run by run (on 4 KB clusters and smaller it grows into clusters from the free space)
        var bo = 0
        for (lcn, n) in mftBitmapRuns {
            let k = Int(n * cs)
            w.append((lcn! * cs, Array(mftBitmap[bo..<(bo + k)])))
            bo += k
        }
        let oldBitmap = bitmapFile(l)
        for k in stride(from: 0, to: oldBitmap.count, by: Int(cs)) where bm.bytes[k..<(k + Int(cs))] != oldBitmap[k..<(k + Int(cs))] {
            w.append(((l.bitmapLCN + UInt64(k) / cs) * cs, Array(bm.bytes[k..<(k + Int(cs))])))
        }
        var attrDef = [UInt8](repeating: 0, count: Int(FormatEx.alignUp(UInt64(FormatExNTFSUpgradeData.attrDef31Bytes), cs)))
        for (o, h) in FormatExNTFSUpgradeData.attrDef31 { let d = hex(h); attrDef.replaceSubrange(o..<(o + d.count), with: d) }
        w.append((l.attrDefLCN * cs, attrDef))
        w.append((l.rootIndexLCN * cs, rootBlock))
        w.append((l.mftLCN * cs, newMFT))
        // $MFTMirr: its first cluster, the system records updated; the free records of a bigger cluster stay
        let mirror = Int(l.mftMirrBytes), sys = min(mirror, systemRecords * recordSize)
        w.append((l.mftMirrLCN * cs, Array(newMFT.prefix(sys)) + Array(m[sys..<mirror])))
        return w
    }

    /// $UpCase:$Info (32 bytes): its size, the up-case table's CRC-64, then the Windows version that wrote the table
    /// (major, minor, build, service pack). Desktop Windows 11 (build 26300) leaves the version zero, as on the
    /// volumes Rufus formats; WinPE (build 26100) wrote 10.0.26100.
    static let upcaseInfo: [UInt8] = Array(FormatExNTFSUpgradeData.upcaseInfo.prefix(16)) + [UInt8](repeating: 0, count: 16)

    /// The root's index block after the upgrade.
    static func rootIndexUpgraded(_ l: Layout, time t: UInt64, notContentIndexed: Bool, mountTime mt: UInt64) -> [UInt8] {
        var b = rootIndexBlock(l, time: t, notContentIndexed: notContentIndexed)
        unprotect(&b, usaOffset: 0x28)
        var entries: [(UInt64, [UInt8])] = []
        var o = 0x18 + get32(b, 0x18)
        while b[o + 12] & 2 == 0 {
            let len = get16(b, o + 8), kl = get16(b, o + 10)
            var key = Array(b[(o + 16)..<(o + 16 + kl)])
            let ref = get64(b, o)
            if ref & 0xFFFF_FFFF_FFFF == 9 {
                key = fileNameValue(parent: 5 | 5 << 48, "$Secure", time: t, alloc: 0, real: 0, attributes: 0x2000_0006,
                                    namespace: 3)
            } else if ref & 0xFFFF_FFFF_FFFF == 5 && get64(key, 0x20) != 0 {
                FormatEx.put64(&key, 0x20, mt)
            }
            entries.append((ref, key))
            o += len
        }
        entries.append((11 | 11 << 48, fileNameValue(parent: 5 | 5 << 48, "$Extend", time: t, alloc: 0, real: 0,
                                                     attributes: 0x1000_0006, namespace: 3)))
        entries.sort { keyName($0.1).lexicographicallyPrecedes(keyName($1.1)) }
        o = 0x18 + get32(b, 0x18)
        for (ref, key) in entries {
            let len = (16 + key.count + 7) & ~7
            b.replaceSubrange(o..<(o + len), with: [UInt8](repeating: 0, count: len))
            FormatEx.put64(&b, o, ref)
            FormatEx.put16(&b, o + 8, UInt16(len)); FormatEx.put16(&b, o + 10, UInt16(key.count))
            b.replaceSubrange((o + 16)..<(o + 16 + key.count), with: key)
            o += len
        }
        b.replaceSubrange(o..<(o + 16), with: [UInt8](repeating: 0, count: 16))
        FormatEx.put16(&b, o + 8, 16); b[o + 12] = 2
        FormatEx.put32(&b, 0x1C, UInt32(o + 16 - 0x18))
        protect(&b, usaOffset: 0x28, usn: 10)
        return b + [UInt8](repeating: 0, count: Int(FormatEx.alignUp(UInt64(b.count), l.clusterBytes)) - b.count)
    }

    /// $TxfLog.blf (64 KB): the CLFS log Windows writes, its GUID, path and containers set, the block checksums redone;
    /// on 4 KB sectors laid out as CLFS does there.
    static func txfLogFile(guid: [UInt8], containerBytes: UInt64, volume: Int = txfVolumeNumber,
                           sectorSize: UInt32 = 512) -> [UInt8] {
        var f = [UInt8](repeating: 0, count: 0x10000)
        func put(_ base: Int, _ runs: [(Int, String)]) {
            for (o, h) in runs { let d = hex(h); f.replaceSubrange((base + o)..<(base + o + d.count), with: d) }
        }
        put(0, FormatExNTFSUpgradeData.blfControl)
        put(0x800, FormatExNTFSUpgradeData.blfBase)
        put(0x8200, FormatExNTFSUpgradeData.blfBase)
        f[0x8270] += 1   // the shadow block's dump count
        put(0xFC00, FormatExNTFSUpgradeData.blfScratch)
        for base in [0x800, 0x8200] {
            f.replaceSubrange((base + 0x78)..<(base + 0x88), with: guid)
            txfLogBase(&f, at: base, volume: volume, containerBytes: containerBytes)
        }
        let fourK = sectorSize == 4096
        if fourK { f = CLFS4K.logFile(f) }
        for base in fourK ? [0, 0x4000, 0x9000, 0xE000] : [0, 0x800, 0x8200, 0xFC00] {
            let size = get16(f, base + 4) * 512   // the block's sectors
            FormatEx.put32(&f, base + 0x0C, 0)
            FormatEx.put32(&f, base + 0x0C, CRC32.checksum(Array(f[base..<(base + size)])))
        }
        return f
    }

    /// A $FILE_NAME value, also an index key.
    static func fileNameValue(parent: UInt64, _ name: String, time: UInt64, alloc: UInt64, real: UInt64,
                              attributes: UInt32, namespace: UInt8) -> [UInt8] {
        let n = Array(name.utf16)
        var b = [UInt8](repeating: 0, count: 66 + 2 * n.count)
        FormatEx.put64(&b, 0, parent)
        for i in 0..<4 { FormatEx.put64(&b, 8 + 8 * i, time) }
        FormatEx.put64(&b, 0x28, alloc); FormatEx.put64(&b, 0x30, real); FormatEx.put32(&b, 0x38, attributes)
        b[0x40] = UInt8(n.count); b[0x41] = namespace
        for (k, c) in n.enumerated() { FormatEx.put16(&b, 0x42 + 2 * k, c) }
        return b
    }

    /// A small $I30 index root as ntfs.sys builds it, the entries (file reference, key) inserted in creation order:
    /// each insertion moves the entries after it with memmove() and writes the new entry's header and key, so its
    /// padding keeps the bytes that were there.
    static func indexRoot(inserting entries: [(UInt64, [UInt8])], clustersField: UInt8) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 0x30)
        FormatEx.put32(&b, 0, 0x30); FormatEx.put32(&b, 4, 1); FormatEx.put32(&b, 8, UInt32(indexBlockSize))
        b[12] = clustersField
        b[0x28] = 16; b[0x2C] = 2
        for (ref, key) in entries {
            let len = (16 + key.count + 7) & ~7
            var p = 0x20
            while b[p + 12] & 2 == 0,
                  !keyName(key).lexicographicallyPrecedes(keyName(Array(b[(p + 16)..<(p + 16 + get16(b, p + 10))]))) {
                p += get16(b, p + 8)
            }
            let tail = Array(b[p...])
            b += [UInt8](repeating: 0, count: len)
            b.replaceSubrange((p + len)..<b.count, with: tail)
            FormatEx.put64(&b, p, ref); FormatEx.put16(&b, p + 8, UInt16(len)); FormatEx.put16(&b, p + 10, UInt16(key.count))
            FormatEx.put32(&b, p + 12, 0)
            b.replaceSubrange((p + 16)..<(p + 16 + key.count), with: key)
        }
        FormatEx.put32(&b, 16, 16); FormatEx.put32(&b, 20, UInt32(b.count - 16)); FormatEx.put32(&b, 24, UInt32(b.count - 16))
        return b
    }

    static let upcase = upcaseTable()

    /// A $FILE_NAME key's name, up-cased: what $I30 sorts by.
    static func keyName(_ k: [UInt8]) -> [UInt16] { (0..<Int(k[0x40])).map { upcase[get16(k, 0x42 + 2 * $0)] } }

    static func unprotect(_ b: inout [UInt8], usaOffset: Int) {
        for k in 1...(b.count / 512) {
            b[k * 512 - 2] = b[usaOffset + 2 * k]; b[k * 512 - 1] = b[usaOffset + 2 * k + 1]
        }
    }

    static func get16(_ b: [UInt8], _ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 }
    static func get32(_ b: [UInt8], _ o: Int) -> Int { get16(b, o) | get16(b, o + 2) << 16 }
    static func get64(_ b: [UInt8], _ o: Int) -> UInt64 { UInt64(get32(b, o)) | UInt64(get32(b, o + 4)) << 32 }
}

/// A FILE record being edited as ntfs.sys edits it: attributes move with memmove(), so what a shrinking record leaves
/// past its end stays there.
struct MFTRecordImage {
    var b: [UInt8]

    init(protected p: [UInt8]) {
        b = p
        FormatExNTFS.unprotect(&b, usaOffset: 0x30)
    }

    init(zero: Void) { b = [UInt8](repeating: 0, count: FormatExNTFS.recordSize) }

    /// A record ntfs.sys builds: the header, the attributes, the end marker and `endFill` after it.
    init(number: Int, sequence: UInt16, flags: UInt16, nextID: UInt16, endFill: UInt32, _ attributes: [[UInt8]]) {
        b = [UInt8](repeating: 0, count: FormatExNTFS.recordSize)
        b.replaceSubrange(0..<4, with: Array("FILE".utf8))
        FormatEx.put16(&b, 4, 0x30); FormatEx.put16(&b, 6, UInt16(FormatExNTFS.recordSize / 512 + 1))
        FormatEx.put16(&b, 0x10, sequence); FormatEx.put16(&b, 0x12, 1); FormatEx.put16(&b, 0x14, 0x38)
        FormatEx.put16(&b, 0x16, flags)
        var o = 0x38
        for a in attributes {
            b.replaceSubrange(o..<(o + a.count), with: a)
            o += a.count
        }
        FormatEx.put32(&b, o, 0xFFFF_FFFF); FormatEx.put32(&b, o + 4, endFill)
        FormatEx.put32(&b, 0x18, UInt32(o + 8)); FormatEx.put32(&b, 0x1C, UInt32(FormatExNTFS.recordSize))
        FormatEx.put16(&b, 0x28, nextID); FormatEx.put32(&b, 0x2C, UInt32(number))
    }

    var isZero: Bool { !b.contains { $0 != 0 } }
    var sequence: UInt16 { UInt16(FormatExNTFS.get16(b, 0x10)) }
    var used: Int { FormatExNTFS.get32(b, 0x18) }

    func find(_ type: UInt32) -> Int? {
        var o = FormatExNTFS.get16(b, 0x14)
        while o < used {
            let t = UInt32(FormatExNTFS.get32(b, o))
            if t == 0xFFFF_FFFF { return nil }
            if t == type { return o }
            o += FormatExNTFS.get32(b, o + 4)
        }
        return nil
    }

    /// memmove() of the bytes from `from` to the end to `to`; the record's size follows.
    mutating func move(from: Int, to: Int) {
        let n = used - from
        let tail = Array(b[from..<(from + n)])
        b.replaceSubrange(to..<(to + n), with: tail)
        FormatEx.put32(&b, 0x18, UInt32(used + to - from))
    }

    mutating func remove(at o: Int) { move(from: o + FormatExNTFS.get32(b, o + 4), to: o) }

    mutating func insert(_ a: [UInt8], at o: Int) {
        move(from: o, to: o + a.count)
        b.replaceSubrange(o..<(o + a.count), with: a)
    }

    mutating func replace(at o: Int, with a: [UInt8]) {
        let old = FormatExNTFS.get32(b, o + 4)
        if old != a.count { move(from: o + old, to: o + a.count) }
        b.replaceSubrange(o..<(o + a.count), with: a)
    }

    /// $STANDARD_INFORMATION from NTFS 1.2's 48 bytes to 72: owner id 0, the security id, quota and USN 0.
    mutating func growStandardInformation(securityID: UInt32) {
        let o = find(0x10)!
        let old = FormatExNTFS.get32(b, o + 4)
        move(from: o + old, to: o + old + 24)
        FormatEx.put32(&b, o + 4, UInt32(old + 24)); FormatEx.put32(&b, o + 0x10, 72)
        let v = o + FormatExNTFS.get16(b, o + 0x14)
        b.replaceSubrange((v + 48)..<(v + 72), with: [UInt8](repeating: 0, count: 24))
        FormatEx.put32(&b, v + 0x34, securityID)
    }

    func protected(usn: UInt16) -> [UInt8] {
        var p = b
        FormatExNTFS.protect(&p, usaOffset: 0x30, usn: usn)
        return p
    }
}

/// $Bitmap as FormatEx wrote it, and ntfs.sys' allocator: the first free run that fits, never in the MFT zone.
struct ClusterMap {
    var bytes: [UInt8]
    let clusters: UInt64
    let zone: Range<UInt64>

    init(_ l: FormatExNTFS.Layout) {
        bytes = FormatExNTFS.bitmapFile(l)
        clusters = l.clusterCount
        let zoneEnd = ((l.mftLCN + min(l.clusterCount >> 3, (200 << 20) / l.clusterBytes)) & ~31) + 32
        zone = l.mftLCN..<zoneEnd
    }

    func used(_ c: UInt64) -> Bool { bytes[Int(c / 8)] & (1 << UInt8(c % 8)) != 0 }

    /// The free clusters, those of the MFT zone included
    var free: UInt64 { (0..<clusters).reduce(0) { used($1) ? $0 : $0 + 1 } }

    mutating func mark(_ lcn: UInt64, _ n: UInt64) {
        for c in lcn..<(lcn + n) { bytes[Int(c / 8)] |= 1 << UInt8(c % 8) }
    }

    mutating func allocate(_ n: UInt64) -> UInt64? {
        var start: UInt64 = 0
        var c: UInt64 = 0
        while c < clusters {
            if zone.contains(c) {
                c = zone.upperBound
                start = c
                continue
            }
            if used(c) {
                c += 1
                start = c
                continue
            }
            c += 1
            if c - start == n {
                mark(start, n)
                return start
            }
        }
        return nil
    }
}
