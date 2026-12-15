"""Read the same bounded npm metadata on the runner and in the collector."""
import gzip
import json
import tarfile


class PackageHeader(tarfile.TarInfo):
    def _proc_member(self, archive):
        # Python 3.15 no longer dispatches headers through public frombuf().
        # Check the size before tarfile consumes extended records internally.
        if self.type in (tarfile.XHDTYPE, tarfile.XGLTYPE, tarfile.GNUTYPE_LONGNAME,
                         tarfile.GNUTYPE_LONGLINK, tarfile.SOLARIS_XHDTYPE):
            assert 0 <= self.size <= 2 * 1024**2, "oversized tar header"
        if self.type == tarfile.XGLTYPE:
            archive.global_header_bytes = getattr(archive, "global_header_bytes", 0) + self.size
            assert archive.global_header_bytes <= 2 * 1024**2, "oversized global tar metadata"
        return super()._proc_member(archive)


class PackageStream(gzip.GzipFile):
    def read(self, size=-1):
        # Streaming tar reads are bounded and sequential, including padding.
        assert 0 <= size <= 1024**2, "unbounded package read"
        block = super().read(size)
        assert self.tell() <= 1024**3, "package expansion exceeds ceiling"
        return block


def package_metadata(stream):
    """Apply the release inspector limits before parsing candidate metadata."""
    records = {}
    total = 0
    with PackageStream(fileobj=stream, mode="rb") as decoded, tarfile.open(
        fileobj=decoded, mode="r|", tarinfo=PackageHeader,
    ) as package:
        for count, entry in enumerate(iter(package.next, None), 1):
            # Installation archives are scanned once. Drop each cached copy
            # of the active global headers before advancing to the next file.
            package.members.clear()
            total += entry.size
            assert count <= 100000 and total <= 1024**3, "package expansion exceeds ceiling"
            if entry.name in ("package/package.json", "package/dist/build-info.json"):
                assert entry.isfile() and entry.size <= 2 * 1024**2, "invalid package metadata"
                assert entry.name not in records, "duplicate package metadata"
                records[entry.name] = json.load(package.extractfile(entry))
    return records
