#include "csystem.h"

#include <errno.h>
#include <fcntl.h>
#include <stddef.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

int strudel_unix_socket_listen(const char *path, int mode) {
    if (unlink(path) != 0 && errno != ENOENT) {
        return -1;
    }

    int listener = socket(AF_UNIX, SOCK_STREAM, 0);
    if (listener < 0) {
        return -1;
    }

    struct sockaddr_un address;
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;

    size_t path_length = strlen(path);
    if (path_length >= sizeof(address.sun_path)) {
        close(listener);
        errno = ENAMETOOLONG;
        return -1;
    }
    memcpy(address.sun_path, path, path_length + 1);

    socklen_t address_length = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + path_length + 1);
    if (bind(listener, (struct sockaddr *)&address, address_length) != 0) {
        close(listener);
        return -1;
    }
    if (chmod(path, (mode_t)mode) != 0 || listen(listener, 16) != 0) {
        close(listener);
        unlink(path);
        return -1;
    }

    return listener;
}

int strudel_unix_socket_accept(int listener) {
    int client = accept(listener, NULL, NULL);
    if (client < 0) {
        return -1;
    }

    // A Docker attach client can disconnect while a workload is still writing.
    // Convert that condition to EPIPE for Swift to handle instead of allowing
    // SIGPIPE to terminate the daemon process.
    int enabled = 1;
    if (setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled)) != 0) {
        close(client);
        return -1;
    }
    return client;
}

int strudel_unix_socket_connect(const char *path) {
    int client = socket(AF_UNIX, SOCK_STREAM, 0);
    if (client < 0) {
        return -1;
    }

    struct sockaddr_un address;
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    size_t path_length = strlen(path);
    if (path_length >= sizeof(address.sun_path)) {
        close(client);
        errno = ENAMETOOLONG;
        return -1;
    }
    memcpy(address.sun_path, path, path_length + 1);
    socklen_t address_length = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + path_length + 1);
    if (connect(client, (struct sockaddr *)&address, address_length) != 0) {
        close(client);
        return -1;
    }
    int enabled = 1;
    if (setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled)) != 0) {
        close(client);
        return -1;
    }
    return client;
}

ssize_t strudel_socket_read(int descriptor, void *buffer, size_t count) {
    return read(descriptor, buffer, count);
}

ssize_t strudel_socket_write(int descriptor, const void *buffer, size_t count) {
    return write(descriptor, buffer, count);
}

int strudel_socket_shutdown(int descriptor, int how) {
    return shutdown(descriptor, how);
}

int strudel_socket_close(int descriptor) {
    return close(descriptor);
}

int strudel_socket_errno(void) {
    return errno;
}
