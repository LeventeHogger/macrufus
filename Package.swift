// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "MacRufus",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "RufusCore",
            dependencies: ["CBled", "CCdio", "CWimlib", "CMsSys"],
            // Its public API is only used inside this package's executables, which link it statically: without this,
            // every public symbol is kept, and each executable carries all of RufusCore (the GUI the FormatEx and FFU
            // writers, the helper the UI rules)
            swiftSettings: [.unsafeFlags(["-Xfrontend", "-internalize-at-link"], .when(configuration: .release))],
            linkerSettings: [.linkedLibrary("icucore"), .linkedFramework("IOKit"), .linkedFramework("DiskArbitration"), .linkedFramework("Carbon")]
        ),
        // Rufus' Bled decompression library (busybox derived, GPLv2+), with a small POSIX shim
        .target(
            name: "CBled",
            // decompress_unxz.c #includes these (they reference its static xz_crc32)
            exclude: ["xz_dec_bcj.c", "xz_dec_lzma2.c", "xz_dec_stream.c"],
            // -O2 instead of the release default -Os: xz/bzip2 decompression of DD images runs ~10% faster
            cSettings: [.define("BLED_EXPECT_DISK_IMAGE"), .unsafeFlags(["-Wno-unknown-pragmas", "-Wno-unused"]),
                        .unsafeFlags(["-O2"], .when(configuration: .release))]
        ),
        // Rufus' bundled libcdio (ISO9660 + Joliet + Rock Ridge, UDF) and a private copy of Syslinux' libfat
        // (iso.c HasEfiImgBootLoaders/DumpFatDir), with a small macOS shim (config.h, UCS-2 conversion)
        .target(
            name: "CCdio",
            cSettings: [.define("HAVE_CONFIG_H"), .headerSearchPath("."), .headerSearchPath("driver"),
                        .headerSearchPath("iso9660"), .headerSearchPath("udf"), .headerSearchPath("mmc"),
                        .unsafeFlags(["-Wno-unused", "-Wno-unknown-pragmas", "-Wno-deprecated-declarations",
                                      "-Wno-pointer-sign", "-Wno-sign-compare"])]
        ),
        // libntfs-3g + mkntfs (tuxera/ntfs-3g 2026.11.30, GPLv2+/LGPLv2+), built without FUSE, with a raw-device
        // I/O layer and a small C API (include/macrufus_ntfs.h). See Sources/CNTFS3G/VENDOR.md.
        .target(
            name: "CNTFS3G",
            exclude: ["VENDOR.md", "COPYING", "COPYING.LIB", "AUTHORS", "CREDITS"],
            cSettings: [
                .define("HAVE_CONFIG_H"),
                .headerSearchPath("."),
                .headerSearchPath("internal/ntfs-3g"),
                .headerSearchPath("ntfsprogs"),
                .unsafeFlags(["-Wno-unused", "-Wno-pointer-sign", "-Wno-sign-compare", "-Wno-format",
                              "-Wno-deprecated-declarations", "-Wno-shorten-64-to-32", "-Wno-unknown-pragmas"]),
            ]
        ),
        // libwim from wimlib 1.14.5 (GPLv3+ as linked with NTFS-3G), with the NTFS-3G apply/capture backend linked
        // against CNTFS3G and without FUSE. Rufus uses wimlib in-process too. See Sources/CWimlib/VENDOR.md.
        .target(
            name: "CWimlib",
            dependencies: ["CNTFS3G"],
            exclude: ["VENDOR.md", "COPYING", "COPYING.GPLv3", "COPYING.LGPL"],
            cSettings: [
                .define("HAVE_CONFIG_H"),
                .headerSearchPath("."),
                .headerSearchPath("internal"),
                .headerSearchPath("../CNTFS3G/internal"),
                // -std=gnu99 as upstream's Makefile (its STATIC_ASSERT() needs the pre-C11 form); no clang modules:
                // the Darwin module would make Mach's thread_create() visible, which clashes with threads.h
                .unsafeFlags(["-std=gnu99", "-fno-common", "-fno-modules", "-Wno-unused", "-Wno-pointer-sign", "-Wno-sign-compare",
                              "-Wno-format", "-Wno-shorten-64-to-32", "-Wno-unknown-pragmas",
                              "-Wno-deprecated-declarations"]),
            ]
        ),
        // Rufus 4.16's src/ext2fs (e2fsprogs subset) with a POSIX I/O manager in place of nt_io.c, plus the
        // FormatExtFs() port and a small writer (include/macrufus_ext2.h). See Sources/CExt2fs/VENDOR.md.
        .target(
            name: "CExt2fs",
            exclude: ["VENDOR.md", "ext2fs/LICENSE.txt"],
            cSettings: [
                .headerSearchPath("."),
                .headerSearchPath("ext2fs"),
                .unsafeFlags(["-Wno-unused", "-Wno-pointer-sign", "-Wno-sign-compare", "-Wno-format",
                              "-Wno-shorten-64-to-32", "-Wno-unknown-pragmas", "-Wno-implicit-function-declaration"]),
            ]
        ),
        // Rufus' ms-sys (MBR/PBR writers, GPLv2+), with a file-descriptor shim replacing the Windows HANDLE I/O
        .target(
            name: "CMsSys",
            cSettings: [.headerSearchPath("inc")]
        ),
        // Rufus' copy of the Syslinux installer (libfat + libinstaller, GPLv2+)
        .target(
            name: "CSyslinux",
            cSettings: [.headerSearchPath("compat"), .define("uprintf", to: "syslinux_uprintf"), .unsafeFlags(["-Wno-unused", "-Wno-sign-compare", "-Wno-address-of-packed-member"])]
        ),
        .executableTarget(
            name: "macrufus-helper",
            dependencies: ["RufusCore", "CBled", "CCdio", "CNTFS3G", "CWimlib", "CExt2fs", "CMsSys", "CSyslinux"],
            linkerSettings: [.linkedFramework("DiskArbitration")]
        ),
        .executableTarget(
            name: "MacRufus",
            dependencies: ["RufusCore"],
            // Nothing hot in the GUI's own code (the image scan and hashing are in RufusCore)
            swiftSettings: [.unsafeFlags(["-Osize"], .when(configuration: .release))],
            linkerSettings: [.linkedFramework("DiskArbitration"), .linkedFramework("Carbon")]
        ),
        .testTarget(
            name: "RufusCoreTests",
            dependencies: ["RufusCore", "CMsSys", "CSyslinux", "CWimlib", "CNTFS3G"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
