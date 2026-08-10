#ifndef STRUDEL_CSYSTEM_H
#define STRUDEL_CSYSTEM_H

#include <stddef.h>
#include <sys/types.h>

int strudel_unix_socket_listen(const char *path, int mode);
int strudel_unix_socket_accept(int listener);
int strudel_unix_socket_connect(const char *path);
ssize_t strudel_socket_read(int descriptor, void *buffer, size_t count);
ssize_t strudel_socket_write(int descriptor, const void *buffer, size_t count);
int strudel_socket_shutdown(int descriptor, int how);
int strudel_socket_close(int descriptor);
int strudel_socket_errno(void);

#endif
