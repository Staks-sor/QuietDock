// SPDX-License-Identifier: GPL-2.0-or-later
#import "Bridge.h"
#import "KernariumRuntimeLoader.h"
#include <arpa/inet.h>
#include <mach/mach.h>
#include <ifaddrs.h>
#include <unistd.h>
#include <sys/socket.h>
#include <cstdlib>
#include <cerrno>
#include <poll.h>
#include <cstring>

NSString *QDPrepare(void (^console)(NSString *), int ram, BOOL lan, BOOL ssh, NSString *webIP) {
    unsetenv("QUIETDOCK_WEB_FORWARD");
    if (ssh && webIP) {
        NSString *web = [NSString stringWithFormat:@"tcp:%@:8081-10.0.2.15:80", webIP];
        if (setenv("QUIETDOCK_WEB_FORWARD", web.UTF8String, 1))
            return @"Не удалось задать веб-порт";
    }
    if (lan || ssh) {
        const char *forward = ssh ? "tcp:0.0.0.0:2225-10.0.2.15:22" : "tcp:0.0.0.0:8080-10.0.2.15:8080";
        if (setenv("KERNARIUM_HOST_FORWARD",forward,1))
            return @"Не удалось задать порт";
    } else {
        unsetenv("KERNARIUM_HOST_FORWARD");
    }
    if (kernarium_runtime_loader_select(KERNARIUM_RUNTIME_GUEST_LINUX))
        return @"Не загрузился KRuntime_6_18_4K. Проверьте подпись и версию.";
    uint32_t limit = kernarium_runtime_loader_guest_memory_ceiling_mib();
    fprintf(stderr, "QuietDock RAM: requested=%d MiB ceiling=%u MiB\n", ram, limit);
    if (!kernarium_runtime_loader_guest_memory_admitted(ram)) {
        if (limit < 512)
            return @"iOS не выделила адресное пространство даже для 512 МиБ. Linux не запущен.";
        return [NSString stringWithFormat:@"Предел памяти Linux на этом устройстве — %u МиБ. Выберите меньший объём.", limit];
    }
    kernarium_runtime_loader_set_bounded_console_output_handler(nil,
        ^(NSData *d, uint64_t dropped, uint64_t epoch) {
            NSString *str = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
            if (str) console(str);
            if (dropped) console(@"\n[Часть вывода пропущена]\n");
        });
    kernarium_runtime_loader_mark_console_boundary();
    return nil;
}

int QDBoot(MTKView *view, NSString *image, NSString *dataPath, int ram, int cpus) {
    kernarium_runtime_boot b{};
    b.struct_size = sizeof b;
    b.width = 640; b.height = 480; b.dots_per_inch = 160;
    b.guest_memory_mib = ram;
    b.guest_processor_count = cpus;
    b.image_path = image.fileSystemRepresentation;
    b.image_init = "/opt/qd/init";
    b.data_disk_path = dataPath.fileSystemRepresentation;
    b.data_gib = 16;
    b.data_layout = 2;
    b.use_jit = 0;
    return kernarium_runtime_loader_run(view, &b);
}

uint64_t QDFootprintBytes(void) {
    task_vm_info_data_t info{};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&info), &count)
        != KERN_SUCCESS || count < TASK_VM_INFO_REV1_COUNT) return 0;
    return info.phys_footprint;
}

int QDThrottle(BOOL enabled) {
    return kernarium_runtime_loader_set_background_throttle(enabled);
}

NSData *QDExchange(NSData *request) {
    int fd = kernarium_runtime_loader_connect_vsock(47001, 1800);
    if (fd < 0) return nil;
    struct Close { int fd; ~Close() { close(fd); } } closer{fd};
    int yes = 1;
    timeval timeout{10,0};
    if (setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&yes,sizeof yes) ||
        setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,sizeof timeout) ||
        setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&timeout,sizeof timeout)) return nil;
    auto bytes = static_cast<const char *>(request.bytes);
    size_t left = request.length;
    while (left) {
        ssize_t n = send(fd,bytes,left,0);
        if(n < 0 && errno == EINTR) continue;
        if(n <= 0) return nil;
        bytes += n;
        left -= n;
    }
    NSMutableData *answer = [NSMutableData data];
    char buf[4096];
    while (answer.length < 150000) {
        pollfd waiting{fd, POLLIN, 0};
        int ready = poll(&waiting, 1, 10000);
        if(ready < 0 && errno == EINTR) continue;
        if(ready <= 0 || !(waiting.revents & POLLIN)) return nil;
        ssize_t n = recv(fd,buf,sizeof buf,0);
        if(n < 0 && errno == EINTR) continue;
        if(n <= 0) return nil;
        [answer appendBytes:buf length:n];
        if(memchr(buf,'\n',n)) return answer;
    }
    return nil;
}

NSString *QDAddress() {
    ifaddrs *list = nullptr;
    if (getifaddrs(&list)) return nil;
    NSString *result = nil;
    for (auto *p = list; p; p = p->ifa_next) {
        if (p->ifa_addr && p->ifa_addr->sa_family == AF_INET && !strcmp(p->ifa_name,"en0")) {
            char ip[INET_ADDRSTRLEN];
            auto *addr = reinterpret_cast<sockaddr_in *>(p->ifa_addr);
            if (inet_ntop(AF_INET,&addr->sin_addr,ip,sizeof ip))
                result = [NSString stringWithUTF8String:ip];
        }
    }
    freeifaddrs(list);
    return result;
}

// A separate full-duplex stream keeps large images off the management channel.
// Frames have a 32-bit big-endian size. Only the wait for a new job is unbounded.
static bool readFrameBytes(int fd, void *target, size_t count) {
    auto out = static_cast<uint8_t *>(target);
    while (count) {
        ssize_t n = recv(fd, out, count, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        out += n;
        count -= n;
    }
    return true;
}

void QDServeOCR(void (^connected)(void), NSData *(^recognize)(NSData *)) {
    int fd = kernarium_runtime_loader_connect_vsock(47002, 2000);
    if (fd < 0) return;
    struct Close { int fd; ~Close() { close(fd); } } closer{fd};
    int yes = 1;
    timeval timeout{15, 0};
    if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof yes) ||
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout) ||
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout)) return;
    connected();
    for (;;) {
        pollfd p{fd, POLLIN, 0};
        int ready = poll(&p, 1, -1);
        if (ready < 0 && errno == EINTR) continue;
        if (ready <= 0 || !(p.revents & POLLIN)) return;
        @autoreleasepool {
            uint32_t size;
            if (!readFrameBytes(fd, &size, sizeof size)) return;
            size = ntohl(size);
            if (!size || size > (8u << 20)) return;
            NSMutableData *image = [NSMutableData dataWithLength:size];
            if (!readFrameBytes(fd, image.mutableBytes, size)) return;
            NSData *reply = recognize(image);
            if (!reply.length || reply.length > (1u << 20)) return;
            uint32_t header = htonl((uint32_t)reply.length);
            NSMutableData *frame = [NSMutableData dataWithBytes:&header length:sizeof header];
            [frame appendData:reply];
            size_t offset = 0;
            while (offset < frame.length) {
                ssize_t n = send(fd, (const uint8_t *)frame.bytes + offset, frame.length - offset, 0);
                if (n < 0 && errno == EINTR) continue;
                if (n <= 0) return;
                offset += n;
            }
        }
    }
}
