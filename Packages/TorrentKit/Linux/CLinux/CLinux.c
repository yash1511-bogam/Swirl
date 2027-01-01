#define _GNU_SOURCE
#include "CLinux.h"

#include <errno.h>
#include <fcntl.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <net/if.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

int swirl_accept4(int fd, struct sockaddr *address, socklen_t *length, int flags) { return accept4(fd, address, length, flags); }

int swirl_fallocate(int fd, int mode, off_t offset, off_t length) { return fallocate(fd, mode, offset, length); }

int swirl_rename_exclusive(const char *from, const char *to) {
#if __GLIBC_PREREQ(2, 28)
  if (renameat2(AT_FDCWD, from, AT_FDCWD, to, RENAME_NOREPLACE) == 0) return 0;
  // Some network and older file systems don't know the flag.
  if (errno != EINVAL && errno != ENOSYS) return -1;
#endif
  if (access(to, F_OK) == 0 || errno != ENOENT) {
    errno = EEXIST;
    return -1;
  }
  return rename(from, to);
}

int swirl_spawn_close_from(posix_spawn_file_actions_t *actions, int from) {
#if __GLIBC_PREREQ(2, 34)
  return posix_spawn_file_actions_addclosefrom_np(actions, from);
#else
  // Older ones can't. Swirl opens everything with O_CLOEXEC all the same.
  (void)actions;
  (void)from;
  return ENOSYS;
#endif
}

int swirl_spawn_change_folder(posix_spawn_file_actions_t *actions, const char *path) {
#if __GLIBC_PREREQ(2, 29)
  return posix_spawn_file_actions_addchdir_np(actions, path);
#else
  (void)actions;
  (void)path;
  return ENOSYS;
#endif
}

int swirl_bind_to_device(int fd, const char *name) {
  size_t length = strlen(name);
  if (length == 0 || length >= IFNAMSIZ) return ENODEV;
  return setsockopt(fd, SOL_SOCKET, SO_BINDTODEVICE, name, (socklen_t)length + 1) == 0 ? 0 : errno;
}

int swirl_netlink_open(void) {
  int fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC | SOCK_NONBLOCK, NETLINK_ROUTE);
  if (fd < 0) return -1;
  struct sockaddr_nl address;
  memset(&address, 0, sizeof address);
  address.nl_family = AF_NETLINK;
  address.nl_groups = RTMGRP_LINK | RTMGRP_IPV4_IFADDR | RTMGRP_IPV6_IFADDR | RTMGRP_IPV4_ROUTE | RTMGRP_IPV6_ROUTE;
  if (bind(fd, (struct sockaddr *)&address, sizeof address) != 0) {
    int code = errno;
    close(fd);
    errno = code;
    return -1;
  }
  return fd;
}
