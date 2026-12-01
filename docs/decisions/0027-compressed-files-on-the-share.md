# 0027: The guest kernel treats a file as data where the share cannot say where its holes are

- Status: Accepted
- Date: 2026-12-01

## Context

Copying a file that APFS stores compressed (`UF_COMPRESSED`) out of `/mnt/mac` with GNU `cp`
produced a file of the right size whose every byte was zero, without an error. `cat` and other
plain reads returned the file's bytes. The defect was found during phase 09 A and recorded in
`docs/known-limitations.md` for a fix/ branch.

The figures below come from integration tests on a test distribution under the test daemon,
on an M1 Pro with 16 GB running macOS 27.0.1 (26A434), on 2026-12-01, with the guest files of
`799729a` (Linux 6.18.57-maw), GNU coreutils 9.4, GNU tar 1.35, rsync 3.2.7, and Python 3.12.3.
Every file was made in the run's own directory under `/mnt/mac`: copies of `/usr/bin/true`
(133,184 bytes), `/usr/bin/vim` (8,469,280 bytes), and `/usr/bin/bzmore` (1,259 bytes) made with
`FileManager.copyItem`, which keeps their compression; and files whose holes were made with
`fcntl(F_PUNCHHOLE)`, because APFS allocates the blocks that `pwrite` and `ftruncate` skip.

## What the platform does

**The answers to `lseek(2)`.** The guest's answers through `/mnt/mac` were the Mac's own, in
every case:

| File | `SEEK_DATA` below the end | `SEEK_HOLE` below the end |
|------|---------------------------|---------------------------|
| A compressed file | `ENXIO` | `ENXIO` |
| A file without holes | the offset | the size |
| A hole at the end, at an offset inside it | `ENXIO` | the offset |
| A hole in the middle, at an offset inside it | the start of the next data | the offset |
| A file that is all hole | `ENXIO` | the offset |

At the end, both answers were `ENXIO` for every file. Only the compressed files received an
answer that is never correct below the end: `ENXIO` to `SEEK_HOLE`, as if the file had no end.
Virtualization.framework's virtiofs server passes macOS's answer on.

**Which programs lose the data.** A program asks where the data is only when the file looks
sparse, that is, when its allocated blocks hold less than its size. The two larger compressed
files do (24 and 9,936 blocks of 512 bytes); `bzmore` (8 blocks for 1,259 bytes) does not, and
every program copied it intact.

- Zeros of the right size: `cp`, with `--sparse=auto`, `never`, or `always`; `cp` into the share;
  `install`; `mv` to the guest's disk; `tar -S`. `cp --debug` reported `sparse detection:
  SEEK_HOLE`.
- Intact: `cat`, `sha256sum`, `dd` and `dd conv=sparse`, `tar` without `-S`, `tar -S
  --hole-detection=raw`, `rsync` and `rsync --sparse`, Python's `shutil.copyfile`, and
  `os.sendfile`.

**`copy_file_range(2)` plays no part.** `cp` found no data to copy, and reported `copy offload:
unknown`. `os.copy_file_range` from the share to `/var/tmp` fails with `EXDEV` (errno 18,
`Invalid cross-device link`) for every file, compressed or not, because the two are different
file systems; `cp` then reads and writes. Into the share it copied the compressed file intact.

## Options

| Option | Real holes | Speed | Maintenance |
|--------|-----------|-------|-------------|
| A kernel patch to FUSE's `lseek`: below the end, treat `ENXIO` as "cannot tell" unless `SEEK_HOLE` at the same offset answers the offset or less | kept | unchanged, except up to two more requests after an `ENXIO` | about 60 lines: `fuse_lseek`'s request moved into a new `fuse_lseek_ask`, a new `fuse_lseek_enxio`, and `fuse_lseek` calling both |
| A kernel patch that turns off `FUSE_LSEEK` for virtiofs, so that every file is data | lost: a copy of a sparse file is as large as its size | holes are read as zeros through the share | about 10 lines |
| A mount option | Linux 6.18's virtiofs accepts only `dax`, so an option means the patch above, chosen per mount | as above | as above, and a setting |
| A change in the agent | the agent does not see other programs' `lseek`; it could only put a FUSE file system of its own in front of the share, or preload a library, which does not reach static programs | every read through user space | large |
| A change on the Mac | Apple's virtiofs server is not maw's | | |

## Decision

1. **maw's kernel carries a second patch**, `Guest/kernel/patches/0002-fuse-lseek-unknown-holes.patch`,
   in `fs/fuse/file.c`. When the server answers `SEEK_DATA` with `ENXIO`, the kernel asks for
   `SEEK_HOLE` at the same offset, and an answer at or below the offset keeps `ENXIO`.
   Otherwise, and when the server answers `SEEK_HOLE` with `ENXIO`, the kernel marks the file's
   size stale and fetches it from the server, so that a size cached in the guest cannot decide;
   only where the guest's own cached writes make its size the one that counts
   (`writeback_cache`) is the guest's size used. At or past the end, the answer stays `ENXIO`.
   Below the end, a `SEEK_DATA` is answered with the offset and a `SEEK_HOLE` with the size: the
   rest of the file is data, as the kernel already treats every file of a server without
   `FUSE_LSEEK`. If the `SEEK_HOLE` request fails with an error other than `ENXIO`, or the size
   fetch fails, `lseek` returns that error, as it returns an error of its first request other
   than `ENOSYS`: the server's `ENXIO` may be the wrong answer of a compressed file, and passing
   it on would let `cp` write zeros again. This applies to `ENOSYS` from the `SEEK_HOLE` request
   too, which only a server that implements `FUSE_LSEEK` for one `whence` and not the other
   would give; such a server's correct `ENXIO` to `SEEK_DATA` would then reach the program as
   `ENOSYS` ([docs/known-limitations.md](../known-limitations.md), "No phase yet").
   `fuse_lseek` and the new code send `FUSE_LSEEK` through one function, so that a change to the
   request in a later kernel stops the patch from applying instead of leaving a second copy
   behind.

   The kernel's answers below the end, in the measured cases. `MacShareIntegrationTests`
   checks each of them against the kernel that runs, on every integration run; pull request
   #42 lists the runs with each revision of the patch.

   | File | `SEEK_DATA` | `SEEK_HOLE` |
   |------|-------------|-------------|
   | A compressed file | the offset (was `ENXIO`) | the size (was `ENXIO`) |
   | A hole at the end, inside it | `ENXIO`, unchanged | the offset, unchanged |
   | A hole in the middle, inside it | unchanged: the new code does not run | unchanged |
   | A file that is all hole | `ENXIO`, unchanged | the offset, unchanged |

   A correct server's answers are never changed while its requests succeed. The new code runs
   only after an `ENXIO`, and for a correct server it returns `ENXIO` again; if one of the
   further requests fails as described above, `lseek` returns that error, also where the
   server's `ENXIO` was right, for example at the end of a file whose size cannot be fetched.
   That costs, for `SEEK_DATA`, one `SEEK_HOLE` request and, unless that request answers the
   offset or less or fails with an error other than `ENXIO`, one request for the file's
   attributes; for `SEEK_HOLE`, one request for the file's attributes. Other answers do not
   reach it. The patch applies to every FUSE file system, because that holds for each of them.

   When the file changes on the Mac between these requests, the answer is right for the file as
   it was at one of them, as any answer about a file that another system is changing can only
   be. A file cut below the offset in between gets `ENXIO`, because the size is fetched after
   the `SEEK_HOLE` request.

2. **Only the guest files change.** The guest protocol, the daemon interface, the initramfs,
   and the host's code stay as they were.

This adds to [decision record 0021](0021-mac-share.md), decision 3, which added maw's first
kernel patch. `Guest/README.md`, "Bumping the kernel", describes how both are refreshed.

## Consequences

- Every program copies a compressed file's bytes. A compressed file is copied as data from
  start to end, as `cat` reads it, so the copy is as large as the file on the guest's disk.
- Files with real holes keep them in copies made by `cp`, `install`, `tar -S`, and
  `rsync --sparse` (`MacShareIntegrationTests.keepsTheHolesOfSparseFiles`).
- A copy within the share loses a hole in the middle of a file: `cp` into the share wrote 16,512
  blocks for a file of 256. The bytes are intact. This is unrelated to the patch
  ([docs/known-limitations.md](../known-limitations.md), phase 12).
- macOS's answer is itself wrong below the end of a compressed file, for programs on the Mac
  too. A report to Apple through Feedback Assistant is the owner's to file.
- `MacShareIntegrationTests.copiesACompressedFileIntact` failed before the patch, with the
  guest files of `799729a`, with `ENXIO` to both questions and the zeros of seven programs on
  both files; `keepsTheHolesOfSparseFiles` passed.
