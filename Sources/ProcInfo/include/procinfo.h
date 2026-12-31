#ifndef PROCINFO_H
#define PROCINFO_H

#include <sys/types.h>
#include <stddef.h>

// Copies the current working directory of `pid` into `buf` (NUL-terminated).
// Returns the string length, or 0 on failure.
size_t proc_cwd(pid_t pid, char* buf, size_t len);

// Copies the command line of `pid` into `buf` (NUL-terminated), arguments
// joined by single spaces. Returns the string length, or 0 on failure.
size_t proc_cmdline(pid_t pid, char* buf, size_t len);

// Copies the path of the executable `pid` runs into `buf` (NUL-terminated).
// Returns the string length, or 0 on failure.
size_t proc_exe(pid_t pid, char* buf, size_t len);

// Copies the arguments of `pid` into `buf`, each ended by a NUL. Returns the
// bytes used, or 0 on failure or when they don't all fit.
size_t proc_argv(pid_t pid, char* buf, size_t len);

// Every process and its parent, up to `cap`. Returns how many.
size_t proc_parents(pid_t* pids, pid_t* ppids, size_t cap);

// TCP ports `pid` listens on that its localhost reaches (bound to loopback
// or to every address), up to `cap`, repeats included. Returns how many.
size_t proc_listen_ports(pid_t pid, unsigned short* ports, size_t cap);

#endif
