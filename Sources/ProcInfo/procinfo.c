#include "include/procinfo.h"

#ifdef __linux__
// Linux: readlink /proc/<pid>/cwd. No libproc here.
#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

size_t proc_cwd(pid_t pid, char* buf, size_t len) {
    char path[64];
    // snprintf is safe: fixed format, bounded buffer.
    snprintf(path, sizeof(path), "/proc/%d/cwd", (int)pid);
    ssize_t n = readlink(path, buf, len - 1);
    if (n <= 0) return 0;
    buf[n] = '\0';
    return (size_t)n;
}

size_t proc_cmdline(pid_t pid, char* buf, size_t len) {
    char path[64];
    snprintf(path, sizeof(path), "/proc/%d/cmdline", (int)pid);
    FILE* f = fopen(path, "r");
    if (!f) return 0;
    size_t n = fread(buf, 1, len - 1, f);
    fclose(f);
    // argv is NUL-separated; the trailing NUL ends the last argument.
    if (n > 0 && buf[n - 1] == '\0') n--;
    for (size_t i = 0; i < n; i++) {
        if (buf[i] == '\0') buf[i] = ' ';
    }
    buf[n] = '\0';
    return n;
}

size_t proc_exe(pid_t pid, char* buf, size_t len) {
    char path[64];
    snprintf(path, sizeof(path), "/proc/%d/exe", (int)pid);
    ssize_t n = readlink(path, buf, len - 1);
    if (n <= 0) return 0;
    buf[n] = '\0';
    return (size_t)n;
}

size_t proc_argv(pid_t pid, char* buf, size_t len) {
    char path[64];
    snprintf(path, sizeof(path), "/proc/%d/cmdline", (int)pid);
    FILE* f = fopen(path, "r");
    if (!f) return 0;
    size_t n = fread(buf, 1, len, f);
    fclose(f);
    // A full buffer means there may be more.
    return n < len ? n : 0;
}

size_t proc_parents(pid_t* pids, pid_t* ppids, size_t cap) {
    DIR* d = opendir("/proc");
    if (!d) return 0;

    size_t n = 0;
    struct dirent* e;
    while (n < cap && (e = readdir(d))) {
        int pid = atoi(e->d_name);
        if (pid <= 0) continue;

        char path[64], line[512];
        snprintf(path, sizeof(path), "/proc/%d/stat", pid);
        FILE* f = fopen(path, "r");
        if (!f) continue;
        size_t got = fread(line, 1, sizeof(line) - 1, f);
        fclose(f);
        line[got] = '\0';

        // "12 (a ) b) S 1 ...": the name may hold anything, so count from
        // the last parenthesis.
        char* after = strrchr(line, ')');
        int ppid;
        if (!after || sscanf(after + 1, " %*c %d", &ppid) != 1) continue;

        pids[n] = pid;
        ppids[n++] = ppid;
    }
    closedir(d);
    return n;
}

#define MAX_SOCKETS 256
#define TCP_LISTEN 0x0A

// The kernel prints addresses as hex words in host order.
static int local_reaches(const char* hex) {
    return strcmp(hex, "00000000") == 0                              // 0.0.0.0
        || strcmp(hex, "0100007F") == 0                              // 127.0.0.1
        || strcmp(hex, "00000000000000000000000000000000") == 0      // ::
        || strcmp(hex, "00000000000000000000000001000000") == 0      // ::1
        || strcmp(hex, "0000000000000000FFFF00000100007F") == 0;     // ::ffff:127.0.0.1
}

static size_t listening(pid_t pid, const char* table, const unsigned long* inodes, size_t count,
                        unsigned short* ports, size_t cap) {
    char path[64], line[512];
    snprintf(path, sizeof(path), "/proc/%d/net/%s", (int)pid, table);
    FILE* f = fopen(path, "r");
    if (!f) return 0;

    size_t n = 0;
    while (n < cap && fgets(line, sizeof(line), f)) {
        char addr[64];
        unsigned port, state;
        unsigned long inode;
        if (sscanf(line, " %*d: %63[0-9A-F]:%X %*[0-9A-F]:%*X %X %*s %*s %*s %*s %*s %lu",
                   addr, &port, &state, &inode) != 4) continue;
        if (state != TCP_LISTEN || !local_reaches(addr)) continue;

        for (size_t i = 0; i < count; i++) {
            if (inodes[i] != inode) continue;
            ports[n++] = (unsigned short)port;
            break;
        }
    }
    fclose(f);
    return n;
}

size_t proc_listen_ports(pid_t pid, unsigned short* ports, size_t cap) {
    char path[64];
    snprintf(path, sizeof(path), "/proc/%d/fd", (int)pid);
    DIR* d = opendir(path);
    if (!d) return 0;

    unsigned long inodes[MAX_SOCKETS];
    size_t count = 0;
    struct dirent* e;
    while (count < MAX_SOCKETS && (e = readdir(d))) {
        char target[64];
        ssize_t n = readlinkat(dirfd(d), e->d_name, target, sizeof(target) - 1);
        if (n <= 0) continue;
        target[n] = '\0';
        if (sscanf(target, "socket:[%lu]", &inodes[count]) == 1) count++;
    }
    closedir(d);
    if (count == 0) return 0;

    size_t n = listening(pid, "tcp", inodes, count, ports, cap);
    return n + listening(pid, "tcp6", inodes, count, ports + n, cap - n);
}
#else
// macOS: libproc PIDVNODEPATHINFO.
#include <arpa/inet.h>
#include <libproc.h>
#include <netinet/in.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>

size_t proc_cwd(pid_t pid, char* buf, size_t len) {
    struct proc_vnodepathinfo vpi;
    int n = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vpi, sizeof(vpi));
    if (n != sizeof(vpi)) return 0;
    if (vpi.pvi_cdir.vip_path[0] == '\0') return 0;
    size_t i = 0;
    while (i + 1 < len && vpi.pvi_cdir.vip_path[i] != '\0') {
        buf[i] = vpi.pvi_cdir.vip_path[i];
        i++;
    }
    buf[i] = '\0';
    return i;
}

// KERN_PROCARGS2 layout: int argc, exec path, NUL padding, then argc
// NUL-terminated argv strings (the environment follows; ignored).
size_t proc_cmdline(pid_t pid, char* buf, size_t len) {
    int mib[3] = { CTL_KERN, KERN_PROCARGS2, (int)pid };
    size_t size = 0;
    if (sysctl(mib, 3, NULL, &size, NULL, 0) != 0 || size < sizeof(int)) return 0;

    char* raw = malloc(size);
    if (!raw) return 0;
    if (sysctl(mib, 3, raw, &size, NULL, 0) != 0 || size < sizeof(int)) {
        free(raw);
        return 0;
    }

    int argc;
    memcpy(&argc, raw, sizeof(argc));
    char* p = raw + sizeof(argc);
    char* end = raw + size;

    while (p < end && *p != '\0') p++;   // exec path
    while (p < end && *p == '\0') p++;   // padding

    size_t out = 0;
    for (int i = 0; i < argc && p < end; i++) {
        size_t n = strnlen(p, (size_t)(end - p));
        if (i > 0 && out + 1 < len) buf[out++] = ' ';
        for (size_t k = 0; k < n && out + 1 < len; k++) buf[out++] = p[k];
        p += n + 1;
    }
    buf[out] = '\0';
    free(raw);
    return out;
}

size_t proc_exe(pid_t pid, char* buf, size_t len) {
    int n = proc_pidpath(pid, buf, (uint32_t)len);
    if (n <= 0) return 0;
    return (size_t)n;
}

size_t proc_argv(pid_t pid, char* buf, size_t len) {
    int mib[3] = { CTL_KERN, KERN_PROCARGS2, (int)pid };
    size_t size = 0;
    if (sysctl(mib, 3, NULL, &size, NULL, 0) != 0 || size < sizeof(int)) return 0;

    char* raw = malloc(size);
    if (!raw) return 0;
    if (sysctl(mib, 3, raw, &size, NULL, 0) != 0 || size < sizeof(int)) {
        free(raw);
        return 0;
    }

    int argc;
    memcpy(&argc, raw, sizeof(argc));
    char* p = raw + sizeof(argc);
    char* end = raw + size;
    while (p < end && *p != '\0') p++;   // exec path
    while (p < end && *p == '\0') p++;   // padding

    size_t out = 0;
    for (int i = 0; i < argc && p < end; i++) {
        size_t n = strnlen(p, (size_t)(end - p));
        if (out + n + 1 > len) {
            out = 0;
            break;
        }
        memcpy(buf + out, p, n);
        buf[out + n] = '\0';
        out += n + 1;
        p += n + 1;
    }
    free(raw);
    return out;
}

size_t proc_parents(pid_t* pids, pid_t* ppids, size_t cap) {
    int found = proc_listallpids(pids, (int)(cap * sizeof(pid_t)));
    if (found <= 0) return 0;

    // Compact in place: a pid that ended since, or isn't ours to see, goes.
    size_t n = 0;
    for (int i = 0; i < found; i++) {
        struct proc_bsdshortinfo info;
        if (proc_pidinfo(pids[i], PROC_PIDT_SHORTBSDINFO, 0, &info, sizeof(info)) != sizeof(info)) continue;

        pids[n] = pids[i];
        ppids[n++] = (pid_t)info.pbsi_ppid;
    }
    return n;
}

static int local_reaches(const struct in_sockinfo* s) {
    if (s->insi_vflag & INI_IPV4) {
        in_addr_t a = s->insi_laddr.ina_46.i46a_addr4.s_addr;
        return a == htonl(INADDR_ANY) || a == htonl(INADDR_LOOPBACK);
    }
    const struct in6_addr* a = &s->insi_laddr.ina_6;
    return IN6_IS_ADDR_UNSPECIFIED(a) || IN6_IS_ADDR_LOOPBACK(a);
}

size_t proc_listen_ports(pid_t pid, unsigned short* ports, size_t cap) {
    int size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
    if (size <= 0) return 0;

    struct proc_fdinfo* fds = malloc((size_t)size);
    if (!fds) return 0;
    size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, size);

    size_t n = 0;
    int count = size / (int)sizeof(*fds);
    for (int i = 0; i < count && n < cap; i++) {
        if (fds[i].proc_fdtype != PROX_FDTYPE_SOCKET) continue;

        struct socket_fdinfo s;
        if (proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDSOCKETINFO, &s, sizeof(s)) != sizeof(s)) continue;
        if (s.psi.soi_kind != SOCKINFO_TCP) continue;

        const struct tcp_sockinfo* tcp = &s.psi.soi_proto.pri_tcp;
        if (tcp->tcpsi_state != TSI_S_LISTEN || !local_reaches(&tcp->tcpsi_ini)) continue;
        ports[n++] = ntohs((unsigned short)tcp->tcpsi_ini.insi_lport);
    }
    free(fds);
    return n;
}
#endif
