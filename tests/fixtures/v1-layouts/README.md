# Independent version-1 layout vectors

Generated once with Python's `struct.pack` (explicit little-endian fields) and
`zlib.crc32`, independently of Ceto and lisp-binary. Do not regenerate them with
the implementation under test. The regression checks exact encoding and typed
decoding for all six record kinds.

IDs are sixteen repeated bytes: volume 1, cache 2, journal generation 3, owner 4,
node 5. Geometry is 8,192 bytes / 512-byte sectors. The head is dirty. The write
has sequence 7, offset 512, and payload `ABC`; the frontier has sequence 7 / end
552. The owner path is `/cache/` (7 bytes). These are codec vectors, not a
semantically attachable journal. No real host identity or private path is used.
