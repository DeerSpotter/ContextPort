# Offline Perl recovery

ContextPort's requested IPA build includes the unmodified upstream Procursus rootless Perl 5.32.1 DEB (iphoneos-arm64; 8,340,854 bytes). It is a data resource, not a bundled app executable. Access it through Workspace > Recovery > Offline Perl recovery package and export using the normal iOS share sheet.

Source: https://apt.procurs.us/pool/main/iphoneos-arm64-rootless/1900/perl/perl_5.32.1_iphoneos-arm64.deb
Repository index: https://apt.procurs.us/dists/1900/main/binary-iphoneos-arm64/Packages.xz

The build checks exact package/version/architecture/path/size and verifies SHA-256 against the HTTPS upstream index. This is not independent APT signature verification. It checks the final IPA (including cached builds), and the app checks the archive against its manifest before sharing. The existing CI failure reporter retains actual errors. The package is not converted, extracted, executed, or installed by ContextPort. The unchanged archive retains upstream package contents; Perl source is available at https://www.cpan.org/src/5.0/perl-5.32.1.tar.gz and Procursus build recipes at https://github.com/ProcursusTeam/Procursus. Perl is distributed under its original licensing terms.

The upstream package requires libiosexec1 >= 1.2.2. This does not guarantee compatibility with a customized nathanlr bootstrap or repair dpkg. No dependency updates, SystemFiles changes, signing changes, privilege changes, or automatic system-file writes occur. The user's working SystemFiles 1.8.4-15 should be preserved. Obtain the exact Sileo diagnostic before attempting a repair.

Device validation remains necessary: check that export offers the original DEB, verify hash, and compare package dependency state. No assumption that Fish or system-wide process enumeration will work.
