// Bounded reads from a regular file that the OS permits this process to open.
#import <Foundation/Foundation.h>
#import <fcntl.h>
#import <sys/stat.h>
#import <unistd.h>
#import <errno.h>
#import <string.h>

static inline NSData *WQEditorReadFile(NSString *path, NSUInteger maxLength, NSString **reason)
{
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) {
        if (reason) *reason = [NSString stringWithUTF8String:strerror(errno)];
        return nil;
    }
    struct stat st;
    NSMutableData *data = nil;
    if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_size >= 0) {
        NSUInteger count = (NSUInteger)MIN((unsigned long long)st.st_size, maxLength);
        data = [NSMutableData dataWithLength:count];
        NSUInteger pos = 0;
        while (pos < count) {
            ssize_t n = pread(fd, (uint8_t *)data.mutableBytes + pos, count - pos, (off_t)pos);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) { data = nil; break; }
            pos += (NSUInteger)n;
        }
    }
    close(fd);
    if (!data && reason) *reason = @"Cannot read the complete file.";
    return data;
}
