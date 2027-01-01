#ifndef CLINUX_H
#define CLINUX_H
// Calls of Linux's C library that glibc only declares for _GNU_SOURCE, which Swift's Glibc module is built without, and the
// netlink socket that says when the network changes. Package.swift only builds this for Linux.
#include <spawn.h>
#include <sys/socket.h>
#include <sys/types.h>

// accept4(2): the new connection is non-blocking and closed on exec from the start.
int swirl_accept4(int fd, struct sockaddr *_Nullable address, socklen_t *_Nullable length, int flags);

// fallocate(2).
int swirl_fallocate(int fd, int mode, off_t offset, off_t length);

// Renames without ever replacing what's at `to`: renameat2 with RENAME_NOREPLACE, or on a file system that can't, a look
// first. 0, or -1 with errno.
int swirl_rename_exclusive(const char *_Nonnull from, const char *_Nonnull to);

// posix_spawn's actions that close every descriptor from `from` on, and that change the folder. 0, or the error.
int swirl_spawn_close_from(posix_spawn_file_actions_t *_Nonnull actions, int from);
int swirl_spawn_change_folder(posix_spawn_file_actions_t *_Nonnull actions, const char *_Nonnull path);

// Binds a socket to one interface (SO_BINDTODEVICE), so that it uses no other. 0, or the error.
int swirl_bind_to_device(int fd, const char *_Nonnull name);

// A non-blocking netlink socket that hears of changes to interfaces, addresses and routes. -1 with errno when it can't be made.
int swirl_netlink_open(void);

// What FFmpeg's command line may do on Swirl Server, and the program that stands in for FFmpeg and QuickJS (ToolGuard.c).
#include "ToolGuard.h"

#endif
