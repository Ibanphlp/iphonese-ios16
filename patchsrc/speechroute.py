"""Add the built-in speech route fix to the two stock 20B82 speech clients."""
import hashlib
from pathlib import Path
import struct
import sys


LIBRARY = b"/usr/lib/SpeechRouteSE.dylib\0"
# Stock file digest, first section offset, embedded ad-hoc signature offset.
CLIENTS = {
    "corespeechd": ("c9f0852cf446c44cd9ab04a16668b622b8a96bb48548b1a1cda168fc2f6a4595", 8524, 0x277610),
    "Preferences": ("a4c141ecffdeb3f12eeff685eeae8c85e75e2e24d1fb3b904c4858cd785538f7", 15908, 0x1f5e0),
}


def patch(source, output):
    data = bytearray(source.read_bytes())
    digest, first_section, signature = CLIENTS[source.name]
    if hashlib.sha256(data).hexdigest() != digest:
        sys.exit(f"{source}: expected an unmodified 20B82 client")

    ncmds, sizeofcmds = struct.unpack_from("<II", data, 16)
    end = 32 + sizeofcmds
    length = (24 + len(LIBRARY) + 7) & ~7
    if end + length > first_section or any(data[end:end + length]):
        sys.exit(f"{source}: no load-command padding")
    struct.pack_into("<II", data, 16, ncmds + 1, sizeofcmds + length)
    struct.pack_into("<6I", data, end, 0xc, length, 24, 0, 0, 0)  # LC_LOAD_DYLIB
    data[end + 24:end + 24 + len(LIBRARY)] = LIBRARY

    # Both pinned binaries have one SHA-256 CodeDirectory, with 4K pages.
    # Preserve all other slots (including Info.plist, resources and entitlements).
    slot, relative = struct.unpack_from(">II", data, signature + 12)
    cd = signature + relative
    if slot != 0 or data[cd:cd + 4] != b"\xfa\xde\x0c\x02" or data[cd+36:cd+40] != bytes((32, 2, 0, 12)):
        sys.exit(f"{source}: unexpected CodeDirectory")
    hashes = cd + struct.unpack_from(">I", data, cd + 16)[0]
    for page in {0, end // 4096, (end + length - 1) // 4096}:
        at = hashes + page * 32
        data[at:at+32] = hashlib.sha256(data[page*4096:(page+1)*4096]).digest()
    output.write_bytes(data)


if __name__ == "__main__":
    patch(Path(sys.argv[1]), Path(sys.argv[2]))
