# Version 1 persistence fixture

These three binary files were written by the original Ceto implementation,
before replacing the CRC32, entropy and integer helpers with Ironclad.
Source: retained run `0FFC7B0FDB30454DECA21AF5D4A39FC8`, fixture `budget`,
2026-12-04. They contain generated test IDs, not user data or credentials.

The volume is 4 KiB with 4 KiB logical sectors. Its journal contains one flushed
write: four bytes of value 7 at offset 0, sequence 1. All other bytes are
unallocated. The compatibility test copies the fixture before opening it,
verifies replay, then appends and flushes sequence 2 using the current library.
Do not regenerate these files with the current encoder: that would weaken the
compatibility check. No lock file is part of the frozen fixture.
