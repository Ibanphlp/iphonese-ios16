/* Link the built-in speech workaround into the two stock 20B82 clients. */
#include <CommonCrypto/CommonDigest.h>
#include <err.h>
#include <fcntl.h>
#include <libkern/OSByteOrder.h>
#include <mach-o/loader.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

static const struct client {
    const char *name, *sha256;
    size_t size, first_section, signature;
} clients[] = {
    {"corespeechd", "c9f0852cf446c44cd9ab04a16668b622b8a96bb48548b1a1cda168fc2f6a4595", 2645360, 8524, 0x277610},
    {"Preferences", "a4c141ecffdeb3f12eeff685eeae8c85e75e2e24d1fb3b904c4858cd785538f7", 230704, 15908, 0x1f5e0},
};

int main(int argc, char **argv) {
    if (argc != 3) errx(1, "usage: speechroute <stock-client> <output>");
    const char *slash = strrchr(argv[1], '/');
    const char *name = slash ? slash + 1 : argv[1];
    const struct client *client = NULL;
    for (size_t i = 0; i < sizeof(clients) / sizeof(clients[0]); i++)
        if (!strcmp(name, clients[i].name)) client = &clients[i];
    if (!client) errx(1, "unsupported client: %s", name);

    int fd = open(argv[1], O_RDONLY);
    struct stat st;
    if (fd < 0 || fstat(fd, &st)) err(1, "%s", argv[1]);
    size_t size = client->size;
    if (!S_ISREG(st.st_mode) || st.st_size != (off_t)size)
        errx(1, "%s: expected an unmodified 20B82 client", name);
    unsigned char *data = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
    if (data == MAP_FAILED) err(1, "mmap");
    close(fd);
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    char hex[2 * sizeof(digest) + 1];
    CC_SHA256(data, (CC_LONG)size, digest);
    for (size_t i = 0; i < sizeof(digest); i++) snprintf(hex + 2 * i, 3, "%02x", digest[i]);
    if (strcmp(hex, client->sha256)) errx(1, "%s: expected an unmodified 20B82 client", name);

    static const char library[] = "/usr/lib/SpeechRouteSE.dylib";
    struct mach_header_64 *header = (void *)data;
    size_t end = sizeof(*header) + header->sizeofcmds;
    size_t length = (sizeof(struct dylib_command) + sizeof(library) + 7) & ~(size_t)7;
    if (end + length > client->first_section) errx(1, "no load-command padding");
    for (size_t i = end; i < end + length; i++)
        if (data[i]) errx(1, "occupied load-command padding");
    struct dylib_command *cmd = (void *)(data + end);
    cmd->cmd = LC_LOAD_DYLIB;
    cmd->cmdsize = (uint32_t)length;
    cmd->dylib.name.offset = sizeof(*cmd);
    memcpy(cmd + 1, library, sizeof(library));
    header->ncmds++;
    header->sizeofcmds += cmd->cmdsize;

    /* The pinned files use one SHA-256 CodeDirectory with 4K pages.
     * Refresh only changed code pages, leaving entitlements and resources intact. */
    unsigned char *sig = data + client->signature;
    unsigned char *cd = sig + OSReadBigInt32(sig, 16);
    unsigned char *hashes = cd + OSReadBigInt32(cd, 16);
    for (size_t p = 0; p <= (end + length - 1) / 4096; p++)
        if (p == 0 || p >= end / 4096)
            CC_SHA256(data + p * 4096, 4096, hashes + p * sizeof(digest));

    FILE *out = fopen(argv[2], "wbx");
    if (!out || fwrite(data, 1, size, out) != size || fclose(out)) err(1, "%s", argv[2]);
    munmap(data, size);
    return 0;
}
