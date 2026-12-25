// Loaded into a server that listens on every address (`DYLD_INSERT_LIBRARIES`, macOS):
// it then listens on this computer's own address only.
#include <netinet/in.h>
#include <string.h>
#include <sys/socket.h>

static int bind_here(int fd, const struct sockaddr *address, socklen_t length) {
    struct sockaddr_in here;
    if (address->sa_family == AF_INET && length >= sizeof here) {
        memcpy(&here, address, sizeof here);
        here.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        return bind(fd, (struct sockaddr *)&here, sizeof here);
    }
    if (address->sa_family == AF_INET6 && length >= sizeof(struct sockaddr_in6)) {
        struct sockaddr_in6 local;
        memcpy(&local, address, sizeof local);
        // 127.0.0.1, as such a socket names it: Java listens for both kinds with one.
        local.sin6_addr = (struct in6_addr){{{0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1}}};
        return bind(fd, (struct sockaddr *)&local, sizeof local);
    }
    return bind(fd, address, length);
}

__attribute__((used, section("__DATA,__interpose"))) static struct {
    const void *mine, *theirs;
} swapped = {(const void *)bind_here, (const void *)bind};
