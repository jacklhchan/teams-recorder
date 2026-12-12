// coreaudiod runs under a different uid. Give it a read-only descriptor,
// leaving the POSIX shared-memory object accessible only to its owner.
#pragma once

#include <cerrno>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <pwd.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

namespace vmipc {

inline bool endpoint(uid_t owner, const char *leaf, sockaddr_un &address, bool createDirectory) {
    char directory[64] {};
    std::snprintf(directory, sizeof(directory), "/private/tmp/lmr-vm-%u", owner);
    if (createDirectory && mkdir(directory, 0711) != 0 && errno != EEXIST) return false;
    struct stat info {};
    if (createDirectory && (lstat(directory, &info) != 0 || !S_ISDIR(info.st_mode)
        || info.st_uid != owner || (info.st_mode & 0022) != 0)) return false;
    if (createDirectory && chmod(directory, 0711) != 0) return false;
    address.sun_family = AF_UNIX;
    address.sun_len = sizeof(address);
    const int size = std::snprintf(address.sun_path, sizeof(address.sun_path), "%s/%s", directory, leaf);
    return size > 0 && static_cast<size_t>(size) < sizeof(address.sun_path);
}

inline bool peerIs(int connection, uid_t allowed) {
    uid_t uid;
    gid_t gid;
    return getpeereid(connection, &uid, &gid) == 0 && uid == allowed;
}

inline void sendReadDescriptor(int socketFd, int readFd, int lifetimeFd) {
    char byte = 'R';
    iovec payload { &byte, 1 };
    alignas(cmsghdr) char control[CMSG_SPACE(2 * sizeof(int))] {};
    msghdr message {};
    message.msg_iov = &payload;
    message.msg_iovlen = 1;
    message.msg_control = control;
    message.msg_controllen = sizeof(control);
    auto *header = CMSG_FIRSTHDR(&message);
    header->cmsg_level = SOL_SOCKET;
    header->cmsg_type = SCM_RIGHTS;
    header->cmsg_len = CMSG_LEN(2 * sizeof(int));
    const int descriptors[] = {readFd, lifetimeFd};
    std::memcpy(CMSG_DATA(header), descriptors, sizeof(descriptors));
    const int enabled = 1;
    if (setsockopt(socketFd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled)) == 0)
        (void)sendmsg(socketFd, &message, MSG_DONTWAIT);
}

class Broker {
public:
    ~Broker() {
        if (started) {
            const char wake = 1;
            while (write(stopWrite, &wake, 1) < 0 && errno == EINTR) {}
            close(stopWrite);
            stopWrite = -1;
            (void)pthread_join(thread, nullptr);
        }
        if (stopWrite >= 0) close(stopWrite);
        if (socketBound) unlink(address.sun_path);
        if (listener >= 0) close(listener);
        if (readFd >= 0) close(readFd);
        if (stopRead >= 0) close(stopRead);
    }

    bool start(int ownedReadFd, uid_t owner, uid_t allowedPeer, const char *leaf = "reader.sock") {
        readFd = ownedReadFd;
        authorized = allowedPeer;
        if (!endpoint(owner, leaf, address, true)) return false;
        listener = socket(AF_UNIX, SOCK_STREAM, 0);
        if (listener < 0 || fcntl(listener, F_SETFD, FD_CLOEXEC) < 0
            || fcntl(listener, F_SETFL, O_NONBLOCK) < 0) return false;
        // Caller holds the exclusive producer lease. A prior crash may leave a socket.
        if (unlink(address.sun_path) != 0 && errno != ENOENT) return false;
        if (bind(listener, reinterpret_cast<const sockaddr *>(&address), sizeof(address)) != 0) return false;
        socketBound = true;
        if (chmod(address.sun_path, 0622) != 0 || listen(listener, 8) != 0) return false;
        int wake[2];
        if (pipe(wake) != 0) return false;
        stopRead = wake[0];
        stopWrite = wake[1];
        if (fcntl(stopRead, F_SETFD, FD_CLOEXEC) < 0 || fcntl(stopWrite, F_SETFD, FD_CLOEXEC) < 0) return false;
        started = pthread_create(&thread, nullptr, &Broker::run, this) == 0;
        return started;
    }

private:
    static void *run(void *context) {
        auto &broker = *static_cast<Broker *>(context);
        pollfd events[] = {{broker.stopRead, POLLIN, 0}, {broker.listener, POLLIN, 0}};
        for (;;) {
            const int count = poll(events, 2, -1);
            if (count < 0 && errno == EINTR) continue;
            if (count <= 0 || events[0].revents || !(events[1].revents & POLLIN)) return nullptr;
            const int connection = accept(broker.listener, nullptr, nullptr);
            if (connection < 0) continue;
            if (fcntl(connection, F_SETFD, FD_CLOEXEC) == 0 && peerIs(connection, broker.authorized))
                sendReadDescriptor(connection, broker.readFd, broker.stopRead);
            close(connection);
        }
    }

    sockaddr_un address {};
    int readFd = -1, listener = -1, stopRead = -1, stopWrite = -1;
    bool socketBound = false, started = false;
    uid_t authorized = static_cast<uid_t>(-1);
    pthread_t thread {};
};

inline int receiveReadDescriptor(uid_t owner, int *lifetime, const char *leaf = "reader.sock") {
    *lifetime = -1;
    sockaddr_un address {};
    if (!endpoint(owner, leaf, address, false)) return -1;
    const int connection = socket(AF_UNIX, SOCK_STREAM, 0);
    if (connection < 0) return -1;
    int result = -1;
    const timeval timeout {0, 25000};
    if (fcntl(connection, F_SETFD, FD_CLOEXEC) == 0
        && setsockopt(connection, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout)) == 0
        && setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) == 0
        && connect(connection, reinterpret_cast<const sockaddr *>(&address), sizeof(address)) == 0
        && peerIs(connection, owner)) {
        char byte = 0;
        iovec payload { &byte, 1 };
        alignas(cmsghdr) char control[CMSG_SPACE(2 * sizeof(int))] {};
        msghdr message {};
        message.msg_iov = &payload;
        message.msg_iovlen = 1;
        message.msg_control = control;
        message.msg_controllen = sizeof(control);
        if (recvmsg(connection, &message, 0) == 1) {
            for (auto *header = CMSG_FIRSTHDR(&message); header; header = CMSG_NXTHDR(&message, header)) {
                if (header->cmsg_level != SOL_SOCKET || header->cmsg_type != SCM_RIGHTS
                    || header->cmsg_len < CMSG_LEN(sizeof(int))) continue;
                const size_t n = (header->cmsg_len - CMSG_LEN(0)) / sizeof(int);
                for (size_t index = 0; index < n; ++index) {
                    int fd;
                    std::memcpy(&fd, CMSG_DATA(header) + index * sizeof(fd), sizeof(fd));
                    const int flags = fcntl(fd, F_GETFL);
                    if (byte == 'R' && !(message.msg_flags & MSG_CTRUNC) && n == 2 && flags >= 0
                        && (flags & O_ACCMODE) == O_RDONLY && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0) {
                        if (index == 0) result = fd; else *lifetime = fd;
                    } else close(fd);
                }
            }
        }
    }
    close(connection);
    if (result < 0 || *lifetime < 0) {
        if (result >= 0) close(result);
        if (*lifetime >= 0) close(*lifetime);
        *lifetime = -1;
        return -1;
    }
    return result;
}

} // namespace vmipc
