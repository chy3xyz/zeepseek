/* C surface for translate-c.
   Non-Windows targets use the target libc headers so struct layouts stay real.
   Windows cross-compiles from macOS must not open the host MacOSX SDK. */

#if !defined(_WIN32)

#include <dirent.h>
#include <stdio.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <unistd.h>
#include <sys/stat.h>

#if defined(__APPLE__)
#include <sandbox.h>
#endif

#else

typedef struct ZeepFile ZeepFile;
ZeepFile *fopen(const char *path, const char *mode);
int fclose(ZeepFile *fp);
int fseek(ZeepFile *fp, long offset, int whence);
long ftell(ZeepFile *fp);
unsigned long long fread(void *ptr, unsigned long long size, unsigned long long nmemb, ZeepFile *fp);
unsigned long long fwrite(const void *ptr, unsigned long long size, unsigned long long nmemb, ZeepFile *fp);
int system(const char *command);

#define SEEK_SET 0
#define SEEK_END 2

int mkdir(const char *path, unsigned int mode);

typedef struct ZeepDir ZeepDir;
typedef struct ZeepDirent {
    char d_name[260];
} ZeepDirent;
ZeepDir *opendir(const char *name);
ZeepDirent *readdir(ZeepDir *dir);
int closedir(ZeepDir *dir);

#define AF_INET 2
#define SOCK_STREAM 1
#define SOL_SOCKET 0xffff
#define SO_REUSEADDR 4

int socket(int domain, int type, int protocol);
int bind(int sockfd, const void *addr, unsigned long long addrlen);
int listen(int sockfd, int backlog);
int accept(int sockfd, void *addr, void *addrlen);
int setsockopt(int sockfd, int level, int optname, const void *optval, unsigned long long optlen);
int close(int fd);
long long read(int fd, void *buf, unsigned long long count);
long long write(int fd, const void *buf, unsigned long long count);
unsigned short htons(unsigned short value);

#endif
